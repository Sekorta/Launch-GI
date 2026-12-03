"""Stand-in for the CBT2 anti-cheat agent server (agentr.yuanshen.com:29100).

Logs every request (method, path, headers, body) and answers 200 so we can
see what the client wants.
"""
import http.server
import os
import socketserver
import time

HERE = os.path.dirname(os.path.abspath(__file__))
BUILD_DIR = os.path.dirname(HERE)
LOG_DIR = os.path.join(BUILD_DIR, "logs")
os.makedirs(LOG_DIR, exist_ok=True)
LOG = os.path.join(LOG_DIR, "agentr.log")


def log(msg):
    with open(LOG, "a", encoding="utf-8") as f:
        f.write("[%s] %s\n" % (time.strftime("%H:%M:%S"), msg))


class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def _handle(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n else b""
        log("%s %s" % (self.command, self.path))
        for k, v in self.headers.items():
            log("  %s: %s" % (k, v))
        if body:
            log("  body(%d) ascii=%s" % (len(body), "".join(
                chr(c) if 32 <= c < 127 else "." for c in body[:400])))
            log("  body(%d) hex=%s" % (len(body), body[:400].hex()))
            # full body, one file per request, for deep inspection
            try:
                d = os.path.join(LOG_DIR, "agentr_bodies")
                os.makedirs(d, exist_ok=True)
                fn = os.path.join(d, "%s_%s_%s.txt" % (
                    time.strftime("%H%M%S"), self.command,
                    self.path.strip("/").replace("/", "_") or "root"))
                with open(fn, "wb") as f:
                    f.write(body)
                log("  full body -> %s" % fn)
            except Exception as e:  # noqa: BLE001
                log("  body dump failed: %r" % (e,))
        payload = b'{"retcode":0,"message":"OK","data":{}}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    do_GET = do_POST = do_PUT = _handle

    def log_message(self, *a):
        pass


class TS(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


def serve(host, port):
    with TS((host, port), H) as s:
        log("agentr stub on %s:%d" % (host, port))
        s.serve_forever()


if __name__ == "__main__":
    open(LOG, "w", encoding="utf-8").close()
    # 29101 = upstream for https://agentr.yuanshen.com:29100 (via TLS terminator)
    # 8888   = the hardcoded dev agent URL http://127.100.100.1:8888 (patched metadata)
    import threading
    for host, port in (("127.0.0.1", 29101), ("127.100.100.1", 8888)):
        threading.Thread(target=serve, args=(host, port), daemon=True).start()
    import time as _t
    while True:
        _t.sleep(3600)
