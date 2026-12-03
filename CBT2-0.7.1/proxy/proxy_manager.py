#!/usr/bin/env python3
"""CBT2 0.7.1 proxy lifecycle manager.

The manager owns three things:

1. the local HTTPS router (router_070.py, listens on 127.0.0.1:8081);
2. the anti-cheat agent stub (agentr_server.py, listens on 127.0.0.1:29101);
3. the Windows system proxy (HKCU Internet Settings).

It can optionally launch Genshin.exe and wait for it.  When the game exits,
or when this console is closed / Ctrl+C is pressed, the previous proxy
settings are restored and both helper processes are stopped.

Usage:
    python proxy_manager.py --game "..\\client\\Genshin.exe" --workdir "..\\client"
    python proxy_manager.py --no-game
    python proxy_manager.py --restore
    python proxy_manager.py --status
"""
from __future__ import annotations

import argparse
import atexit
import ctypes
import json
import os
import signal
import socket
import subprocess
import sys
import time
from datetime import datetime

HERE = os.path.dirname(os.path.abspath(__file__))
BUILD_DIR = os.path.dirname(HERE)
LOG_DIR = os.path.join(BUILD_DIR, "logs")
STATE_FILE = os.path.join(LOG_DIR, "proxy-state.json")
MANAGER_LOG = os.path.join(LOG_DIR, "proxy-manager.log")

ROUTER = os.path.join(HERE, "router_070.py")
AGENTR = os.path.join(HERE, "agentr_server.py")

REG_PATH = r"Software\Microsoft\Windows\CurrentVersion\Internet Settings"
PROXY_SERVER = "127.0.0.1:8081"
PROXY_OVERRIDE = "localhost;127.*;<local>"

_original = None
_game = None
_helpers = []
_helper_logs = []
_cleaned = False
_console_handler = None


def log(message: str) -> None:
    line = "[%s] %s" % (datetime.now().strftime("%Y-%m-%d %H:%M:%S"), message)
    print(line, flush=True)
    try:
        os.makedirs(LOG_DIR, exist_ok=True)
        with open(MANAGER_LOG, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError:
        pass


# ---------------------------------------------------------------- registry

def read_proxy() -> dict:
    import winreg

    values = {}
    with winreg.OpenKey(winreg.HKEY_CURRENT_USER, REG_PATH) as key:
        for name in ("ProxyEnable", "ProxyServer", "ProxyOverride", "AutoConfigURL"):
            try:
                value, _kind = winreg.QueryValueEx(key, name)
                if name == "ProxyEnable":
                    value = int(value or 0)
                values[name] = value
            except FileNotFoundError:
                values[name] = None
    return values


def refresh_wininet() -> None:
    try:
        fn = ctypes.windll.wininet.InternetSetOptionW
        fn.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_void_p, ctypes.c_ulong]
        fn.restype = ctypes.c_bool
        fn(None, 39, None, 0)  # INTERNET_OPTION_SETTINGS_CHANGED
        fn(None, 37, None, 0)  # INTERNET_OPTION_REFRESH
    except Exception as exc:  # noqa: BLE001
        log("wininet refresh failed: %r" % (exc,))


def write_proxy(values: dict) -> None:
    import winreg

    with winreg.OpenKey(winreg.HKEY_CURRENT_USER, REG_PATH, 0, winreg.KEY_SET_VALUE) as key:
        enable = int(values.get("ProxyEnable") or 0)
        winreg.SetValueEx(key, "ProxyEnable", 0, winreg.REG_DWORD, enable)
        for name in ("ProxyServer", "ProxyOverride", "AutoConfigURL"):
            value = values.get(name)
            if value is None:
                try:
                    winreg.DeleteValue(key, name)
                except FileNotFoundError:
                    pass
            else:
                winreg.SetValueEx(key, name, 0, winreg.REG_SZ, str(value))
    refresh_wininet()


# ------------------------------------------------------------------- state

def load_state() -> dict | None:
    try:
        with open(STATE_FILE, "r", encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def save_state(state: dict) -> None:
    os.makedirs(LOG_DIR, exist_ok=True)
    tmp = STATE_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(state, f, ensure_ascii=False, indent=2)
    os.replace(tmp, STATE_FILE)


def update_state(**values) -> None:
    state = load_state() or {"active": True, "original": _original}
    state.update(values)
    save_state(state)


# ------------------------------------------------------------------- ports

def port_open(port: int, host: str = "127.0.0.1") -> bool:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.settimeout(0.35)
        try:
            s.connect((host, port))
            return True
        except OSError:
            return False


def wait_port(port: int, timeout: float = 20.0) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if port_open(port):
            return True
        time.sleep(0.2)
    return False


# ---------------------------------------------------------------- helpers

def start_helper(name: str, script: str) -> subprocess.Popen:
    os.makedirs(LOG_DIR, exist_ok=True)
    log_path = os.path.join(LOG_DIR, name + ".out.log")
    handle = open(log_path, "ab", buffering=0)
    _helper_logs.append(handle)
    flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    process = subprocess.Popen(
        [sys.executable, "-u", script],
        cwd=HERE,
        stdout=handle,
        stderr=subprocess.STDOUT,
        creationflags=flags,
    )
    _helpers.append(process)
    log("started %s pid=%d log=%s" % (name, process.pid, log_path))
    return process


def stop_helpers() -> None:
    for process in list(_helpers):
        if process.poll() is None:
            log("stopping helper pid=%d" % process.pid)
            try:
                process.terminate()
            except OSError:
                pass
    for process in list(_helpers):
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            try:
                process.kill()
                process.wait(timeout=2)
            except (OSError, subprocess.TimeoutExpired):
                pass
    _helpers.clear()
    for handle in _helper_logs:
        try:
            handle.close()
        except OSError:
            pass
    _helper_logs.clear()


# ----------------------------------------------------------------- cleanup

def cleanup() -> None:
    global _cleaned
    if _cleaned:
        return
    _cleaned = True
    log("cleanup: stopping helpers and restoring system proxy")

    if _game is not None and _game.poll() is None:
        log("terminating game pid=%d" % _game.pid)
        try:
            _game.terminate()
        except OSError:
            pass

    stop_helpers()

    restored = False
    if _original is not None:
        try:
            write_proxy(_original)
            restored = True
            log("system proxy restored: %s" % json.dumps(_original, ensure_ascii=False))
        except Exception as exc:  # noqa: BLE001
            log("proxy restore failed: %r" % (exc,))

    state = load_state() or {}
    state["active"] = not restored
    state["restore_ok"] = restored
    state["stopped"] = datetime.now().isoformat(timespec="seconds")
    save_state(state)


def install_console_handler() -> None:
    if os.name != "nt":
        return

    handler_type = ctypes.WINFUNCTYPE(ctypes.c_bool, ctypes.c_uint)

    def handler(event: int) -> bool:
        log("console event %d; restoring proxy" % event)
        cleanup()
        return False

    global _console_handler
    _console_handler = handler_type(handler)
    ctypes.windll.kernel32.SetConsoleCtrlHandler(_console_handler, True)


# -------------------------------------------------------------------- game

def launch_game(args) -> subprocess.Popen:
    if not args.game:
        raise RuntimeError("--game is required unless --no-game is used")

    exe = os.path.abspath(args.game)
    workdir = os.path.abspath(args.workdir or os.path.dirname(exe))
    game_log = os.path.abspath(
        args.game_log or os.path.join(workdir, "run-launcher.log")
    )

    env = os.environ.copy()
    env.update(
        {
            "MHY_FAKE": "1",
            "MHY_SYNC": "1",       # synchronous hook install: required by this client
            "MHY_WBDENY": "1",
            "__COMPAT_LAYER": "RunAsInvoker",
        }
    )

    command = [
        exe,
        "-logFile",
        game_log,
        "-screen-width",
        str(args.width),
        "-screen-height",
        str(args.height),
        "-screen-fullscreen",
        "0",
        "-popupwindow",
    ]
    log("launching: %s" % " ".join(command))
    return subprocess.Popen(command, cwd=workdir, env=env)


# ------------------------------------------------------------------ modes

def run(args) -> int:
    global _original, _game
    os.makedirs(LOG_DIR, exist_ok=True)

    previous = load_state()
    if previous and previous.get("active") and previous.get("original"):
        log("previous run left the proxy active; restoring its original settings")
        try:
            write_proxy(previous["original"])
        except Exception as exc:  # noqa: BLE001
            log("pre-restore failed: %r" % (exc,))

    _original = read_proxy()
    log("original proxy: %s" % json.dumps(_original, ensure_ascii=False))
    save_state(
        {
            "active": True,
            "original": _original,
            "manager_pid": os.getpid(),
            "started": datetime.now().isoformat(timespec="seconds"),
            "helper_pids": [],
        }
    )

    try:
        if port_open(8081) or port_open(29101):
            raise RuntimeError(
                "127.0.0.1:8081 or :29101 is already in use; run stop-proxy.bat first"
            )

        router = start_helper("router", ROUTER)
        agentr = start_helper("agentr", AGENTR)
        update_state(helper_pids=[router.pid, agentr.pid])

        if not wait_port(8081):
            raise RuntimeError("router_070.py did not start on 127.0.0.1:8081")
        if not wait_port(29101):
            raise RuntimeError("agentr_server.py did not start on 127.0.0.1:29101")

        write_proxy(
            {
                "ProxyEnable": 1,
                "ProxyServer": PROXY_SERVER,
                "ProxyOverride": PROXY_OVERRIDE,
                "AutoConfigURL": None,
            }
        )
        log("system proxy ON -> %s" % PROXY_SERVER)

        if args.no_game:
            if args.seconds:
                log("standalone proxy mode for %.1f seconds" % args.seconds)
                time.sleep(args.seconds)
            else:
                log("standalone proxy mode; press Ctrl+C or close this window to stop")
                while True:
                    time.sleep(1)
        else:
            _game = launch_game(args)
            update_state(game_pid=_game.pid)
            log("game started pid=%d; waiting for exit" % _game.pid)
            code = _game.wait()
            log("game exited with code=%s" % code)
        return 0
    except KeyboardInterrupt:
        log("interrupted")
        return 130
    except Exception as exc:  # noqa: BLE001
        log("ERROR: %r" % (exc,))
        return 1
    finally:
        cleanup()


def restore() -> int:
    os.makedirs(LOG_DIR, exist_ok=True)
    state = load_state()
    if not state:
        log("no saved proxy state; nothing to restore")
        return 0

    for pid in state.get("helper_pids", []):
        try:
            log("stopping saved helper pid=%d" % int(pid))
            os.kill(int(pid), signal.SIGTERM)
        except (OSError, ValueError):
            pass

    original = state.get("original")
    if original:
        write_proxy(original)
        log("system proxy restored: %s" % json.dumps(original, ensure_ascii=False))
        state["active"] = False
        state["restore_ok"] = True
    else:
        log("saved state has no original proxy values")
        state["active"] = False
    state["stopped"] = datetime.now().isoformat(timespec="seconds")
    save_state(state)
    return 0


def status() -> int:
    print(
        json.dumps(
            {
                "proxy": read_proxy(),
                "router_8081": port_open(8081),
                "agentr_29101": port_open(29101),
                "state": load_state(),
            },
            ensure_ascii=False,
            indent=2,
        )
    )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="CBT2 0.7.1 proxy manager")
    parser.add_argument("--game", help="path to Genshin.exe")
    parser.add_argument("--workdir", help="game working directory")
    parser.add_argument("--game-log", help="game -logFile path")
    parser.add_argument("--width", type=int, default=1280)
    parser.add_argument("--height", type=int, default=720)
    parser.add_argument("--no-game", action="store_true", help="run proxy only")
    parser.add_argument("--seconds", type=float, default=0, help="stop after N seconds (test)")
    parser.add_argument("--restore", action="store_true", help="restore proxy and stop helpers")
    parser.add_argument("--status", action="store_true", help="print current state")
    args = parser.parse_args()

    os.makedirs(LOG_DIR, exist_ok=True)

    if args.status:
        return status()
    if args.restore:
        return restore()

    install_console_handler()
    atexit.register(cleanup)
    return run(args)


if __name__ == "__main__":
    sys.exit(main())
