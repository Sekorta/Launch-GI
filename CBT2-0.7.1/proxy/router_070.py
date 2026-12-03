"""System proxy for the Genshin 0.7.1 (CBT2) client.

Routes only what the 0.7.1 client needs:

  * *.mihoyo.com, *.hoyoverse.com  -> local cb2plus_live SDK (127.0.0.1:21000)
  * agentr.yuanshen.com            -> local agentr stub (127.0.0.1:29101)
  * NCSI / connectivity probes     -> canned "Microsoft Connect Test"
  * anything else                   -> tunnelled untouched (never to a dead
                                       local port; unknown hosts are logged)

Dispatch (/query_region*) is served by the official server itself on
127.0.0.1:21000 (ProxyOverride keeps 127.* off the proxy).

The MITM certificate/key live next to this file in certs/.
"""
import os
import socket
import ssl
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
BUILD_DIR = os.path.dirname(HERE)
LOG_PATH = os.path.join(BUILD_DIR, "logs", "router_070.log")

LISTEN = ("127.0.0.1", 8081)
SDK_UPSTREAM = ("127.0.0.1", 21000)
AGENTR_UPSTREAM = ("127.0.0.1", 29101)

MITM_CERT = os.path.join(HERE, "certs", "mitm_cert.pem")
MITM_KEY = os.path.join(HERE, "certs", "mitm_key.pem")

# Hosts that the 0.7.0 client is known to talk to over HTTPS.
SDK_HOSTS = {
    "api-os-takumi.mihoyo.com",
    "api-takumi.mihoyo.com",
    "account.mihoyo.com",
    "webstatic-sea.mihoyo.com",
    "webstatic.mihoyo.com",
    "sdk-static.mihoyo.com",
    "hk4e-sdk.mihoyo.com",
    "api-sdk.mihoyo.com",
    "hk4e-sdk-os.hoyoverse.com",
    "sdk-os-static.hoyoverse.com",
    "abtest-api-data-sg.hoyoverse.com",
    "sg-public-data-api.hoyoverse.com",
}

PROBE_HOSTS = (b"www.msftconnecttest.com", b"ipv6.msftconnecttest.com",
               b"dns.msftncsi.com", b"msftconnecttest.com", b"msftncsi.com")

# Only these suffixes are terminated by us; everything else is tunnelled.
TARGET_SUFFIXES = (
    ".yuanshen.com", "yuanshen.com",
    ".mihoyo.com", "mihoyo.com",
    ".hoyoverse.com", "hoyoverse.com",
)

_lock = threading.Lock()


def log(msg):
    line = "[%s] %s\n" % (time.strftime("%H:%M:%S"), msg)
    with _lock:
        with open(LOG_PATH, "a", encoding="utf-8") as f:
            f.write(line)
    try:
        sys.stderr.write(line)
    except Exception:
        pass


def read_head(sock_file):
    first = sock_file.readline()
    if not first:
        return None, None
    headers = []
    while True:
        line = sock_file.readline()
        if not line or line in (b"\r\n", b"\n"):
            break
        if b":" in line:
            k, v = line.split(b":", 1)
            headers.append((k.strip(), v.strip()))
    return first.rstrip(b"\r\n"), headers


def read_body(sock_file, headers):
    length = 0
    chunked = False
    for k, v in headers:
        kl = k.lower()
        if kl == b"content-length":
            try:
                length = int(v)
            except ValueError:
                length = 0
        elif kl == b"transfer-encoding" and b"chunked" in v.lower():
            chunked = True
    if chunked:
        body = b""
        while True:
            size_line = sock_file.readline()
            if not size_line:
                break
            try:
                size = int(size_line.strip().split(b";")[0], 16)
            except ValueError:
                break
            body += size_line
            if size == 0:
                body += sock_file.readline()
                break
            body += sock_file.read(size)
            body += sock_file.readline()
        return body
    if length:
        return sock_file.read(length)
    return b""


def forward(method, path, headers, body, upstream):
    sock = socket.create_connection(upstream, timeout=25)
    lines = [method + b" " + path + b" HTTP/1.1"]
    for k, v in headers:
        kl = k.lower()
        if kl in (b"connection", b"proxy-connection", b"keep-alive", b"te", b"upgrade",
                  b"proxy-authorization", b"content-length"):
            continue
        lines.append(k + b": " + v)
    lines.append(b"Content-Length: " + str(len(body)).encode())
    lines.append(b"Connection: close")
    sock.sendall(b"\r\n".join(lines) + b"\r\n\r\n" + body)
    data = b""
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            break
        data += chunk
    sock.close()
    return data


def host_of(hostport):
    return hostport.split(b":")[0].decode("latin1", "ignore").lower()


def upstream_for(hostport):
    """Local upstream for this host, or None to tunnel it to the real internet."""
    host = host_of(hostport)
    if host == "agentr.yuanshen.com":
        return AGENTR_UPSTREAM
    if (host in SDK_HOSTS or host == "mihoyo.com" or host.endswith(".mihoyo.com")
            or host == "hoyoverse.com" or host.endswith(".hoyoverse.com")):
        return SDK_UPSTREAM
    return None


def is_target(hostport):
    host = host_of(hostport)
    return any(host == s.lstrip(".") or host.endswith(s) for s in TARGET_SUFFIXES)


def is_probe_host(hostport):
    """Windows NCSI / Unity connectivity probes must always look healthy."""
    return host_of(hostport).encode() in PROBE_HOSTS


def send_probe_ok(client, path=b""):
    # Mirror the real files byte for byte: connecttest.txt is 22 bytes and ends
    # with a newline; ncsi.txt is plain "Microsoft NCSI". Clients that compare
    # the body exactly reject a 21-byte answer.
    if path.rstrip(b"/").endswith(b"ncsi.txt"):
        body = b"Microsoft NCSI"
    else:
        # The real connecttest.txt is exactly 22 bytes, no trailing newline.
        body = b"Microsoft Connect Test"
    client.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n"
                   b"Content-Length: %d\r\nConnection: close\r\n\r\n" % len(body) + body)
    log("probe stub -> 200 %r (%d bytes)" % (body, len(body)))
    client.close()


def handle_inner(tls, hostport):
    f = tls.makefile("rb")
    while True:
        first, headers = read_head(f)
        if not first:
            break
        try:
            parts = first.split(b" ")
            method = parts[0]
            target = parts[1]
        except IndexError:
            break
        if target.startswith(b"http://") or target.startswith(b"https://"):
            idx = target.find(b"://")
            rest = target[idx + 3:]
            slash = rest.find(b"/")
            path = rest[slash:] if slash >= 0 else b"/"
        else:
            path = target
        body = read_body(f, headers)
        up = upstream_for(hostport)
        if up is None:
            log("UNROUTED %s%s host=%s -> refused" % (host_of(hostport),
                                                      path.decode("latin1", "ignore"),
                                                      hostport.decode("latin1", "ignore")))
            try:
                tls.sendall(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n"
                            b"Connection: close\r\n\r\n")
            except Exception:
                pass
            break
        log("%s %s%s host=%s len=%d up=%s:%d" % (
            method.decode("latin1", "ignore"), host_of(hostport),
            path.decode("latin1", "ignore"),
            dict((k.lower(), v) for k, v in headers).get(b"host", b"?"),
            len(body), up[0], up[1]))
        if body and up == SDK_UPSTREAM:
            log("   >>> body(%d): %s" % (len(body), body[:900].decode("utf-8", "replace").replace("\n", " ")))
        try:
            resp = forward(method, path, headers, body, up)
            log("  <- %d bytes: %s" % (len(resp), resp[:120].decode("latin1", "ignore").replace("\r", " ")))
            if up == SDK_UPSTREAM:
                head, _, rbody = resp.partition(b"\r\n\r\n")
                log("   <<< body(%d): %s" % (len(rbody), rbody[:900].decode("utf-8", "replace").replace("\n", " ")))
        except Exception as exc:  # noqa: BLE001
            log("upstream error: %r" % (exc,))
            try:
                tls.sendall(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            except Exception:
                pass
            break
        try:
            tls.sendall(resp)
        except Exception:
            break
        break


def tunnel(client, hostport):
    host, _, port = hostport.rpartition(b":")
    try:
        port = int(port)
    except ValueError:
        host, port = hostport, 443
    try:
        up = socket.create_connection((host.decode("latin1"), port), timeout=20)
    except Exception as exc:  # noqa: BLE001
        log("tunnel connect failed %s: %r" % (hostport, exc))
        try:
            client.sendall(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
        except Exception:
            pass
        client.close()
        return
    client.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")

    def pump(src, dst):
        try:
            while True:
                chunk = src.recv(65536)
                if not chunk:
                    break
                dst.sendall(chunk)
        except Exception:
            pass
        finally:
            try:
                dst.shutdown(socket.SHUT_WR)
            except Exception:
                pass

    threading.Thread(target=pump, args=(up, client), daemon=True).start()
    pump(client, up)
    for s in (up, client):
        try:
            s.close()
        except Exception:
            pass


def handle(client):
    try:
        client.settimeout(60)
        f = client.makefile("rb")
        first, headers = read_head(f)
        if not first:
            client.close()
            return
        if first.split(b" ")[0].upper() != b"CONNECT":
            body = read_body(f, headers)
            parts = first.split(b" ")
            target = parts[1]
            hostport = b""
            if target.startswith(b"http://"):
                rest = target[7:]
                slash = rest.find(b"/")
                hostport = rest[:slash] if slash >= 0 else rest
                path = rest[slash:] if slash >= 0 else b"/"
            elif target.startswith(b"https://"):
                rest = target[8:]
                slash = rest.find(b"/")
                hostport = rest[:slash] if slash >= 0 else rest
                path = rest[slash:] if slash >= 0 else b"/"
            else:
                path = target
            log("plain %s %s hostport=%s" % (parts[0].decode("latin1", "ignore"),
                                             path.decode("latin1", "ignore")[:120],
                                             hostport.decode("latin1", "ignore")))
            if hostport and is_probe_host(hostport):
                send_probe_ok(client, path)
                return
            up = upstream_for(hostport) if hostport else None
            if up is not None:
                try:
                    client.sendall(forward(parts[0], path, headers, body, up))
                except Exception as exc:  # noqa: BLE001
                    log("plain error: %r" % (exc,))
                client.close()
                return
            if hostport and is_target(hostport):
                log("UNROUTED plain %s%s host=%s -> refused" % (host_of(hostport),
                                                                path.decode("latin1", "ignore")[:120],
                                                                hostport.decode("latin1", "ignore")))
                try:
                    client.sendall(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n"
                                   b"Connection: close\r\n\r\n")
                except Exception:
                    pass
                client.close()
                return
            try:
                host, _, port = hostport.partition(b":")
                up_sock = socket.create_connection((host.decode("latin1"), int(port or b"80")), timeout=20)
                lines = [parts[0] + b" " + path + b" HTTP/1.1"]
                for k, v in headers:
                    if k.lower() in (b"connection", b"proxy-connection", b"keep-alive"):
                        continue
                    lines.append(k + b": " + v)
                lines.append(b"Connection: close")
                up_sock.sendall(b"\r\n".join(lines) + b"\r\n\r\n" + body)
                while True:
                    chunk = up_sock.recv(65536)
                    if not chunk:
                        break
                    client.sendall(chunk)
                up_sock.close()
            except Exception as exc:  # noqa: BLE001
                log("plain passthrough error: %r" % (exc,))
            client.close()
            return
        host = first.split(b" ")[1]
        if upstream_for(host) is None:
            log("CONNECT %s -> tunnel (not local)" % host.decode("latin1", "ignore"))
            tunnel(client, host)
            return
        client.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        try:
            tls = ctx.wrap_socket(client, server_side=True)
        except Exception as exc:  # noqa: BLE001
            log("TLS handshake failed %s: %r" % (host, exc))
            client.close()
            return
        log("TLS %s %s" % (host.decode("latin1", "ignore"), tls.version()))
        handle_inner(tls, host)
        try:
            tls.shutdown(socket.SHUT_RDWR)
        except Exception:
            pass
        tls.close()
    except Exception as exc:  # noqa: BLE001
        log("conn error: %r" % (exc,))
        try:
            client.close()
        except Exception:
            pass


ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(MITM_CERT, MITM_KEY)
for attr, val in (("minimum_version", ssl.TLSVersion.TLSv1),):
    try:
        setattr(ctx, attr, val)
    except Exception:
        pass
try:
    ctx.set_alpn_protocols(["http/1.1"])
except Exception:
    pass
try:
    ctx.set_ciphers("DEFAULT:@SECLEVEL=0")
except Exception:
    pass


def main():
    open(LOG_PATH, "w", encoding="utf-8").close()
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(LISTEN)
    srv.listen(128)
    log("router_070 listening on %s (sdk %s, agentr %s)" % (LISTEN, SDK_UPSTREAM, AGENTR_UPSTREAM))
    while True:
        c, _ = srv.accept()
        threading.Thread(target=handle, args=(c,), daemon=True).start()


if __name__ == "__main__":
    main()
