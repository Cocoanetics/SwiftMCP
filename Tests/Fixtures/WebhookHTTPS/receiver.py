"""Loopback TLS fixture; deliberately ignores Connection: close to retain TLS.

Loads a fresh job-local certificate/key; no signing material lives in the repo.
"""
import http.server
import json
import os
import pathlib
import ssl
import sys
import threading
import uuid

# Independent of stdin inheritance and server/handler progress.
lifetime = min(120, max(1, int(sys.argv[3]))) if len(sys.argv) > 3 else 120
watchdog = threading.Timer(lifetime, lambda: os._exit(124))
watchdog.daemon = True
watchdog.start()
root = pathlib.Path(sys.argv[2])
events = pathlib.Path(sys.argv[1] + ".events")
event_lock = threading.Lock()


def record(event, connection, token=""):
    with event_lock, events.open("a", encoding="utf-8", newline="\n") as output:
        output.write(json.dumps(dict(event=event, connection=connection, token=token)) + "\n")

context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(root / "cert.pem", root / "key.pem")


class Receiver(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def setup(self):
        super().setup()
        self.connection_id = str(uuid.uuid4())

    def finish(self):
        try:
            super().finish()
        finally:
            record("closed", self.connection_id)

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        record("arrived", self.connection_id, body.decode("utf-8"))
        if self.path == "/held":
            while not (root / "pressure.release").exists():
                threading.Event().wait(0.01)
        if self.path == "/silent":
            threading.Event().wait(10)
            self.close_connection = True
            return
        self.send_response(302 if self.path == "/redirect" else 200)
        self.send_header("Content-Length", str(len(body)))
        if self.path == "/redirect":
            self.send_header("Location", "/must-not-follow")
        self.end_headers()
        self.wfile.write(body)
        self.wfile.flush()
        self.close_connection = False
        record("response", self.connection_id, body.decode("utf-8"))

    def log_message(self, *_):
        pass


servers = []
for _ in range(72):
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Receiver)
    server.daemon_threads = True
    server.socket = context.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    servers.append(server)
ready = pathlib.Path(sys.argv[1])
ready.with_suffix(".tmp").write_text(json.dumps([s.server_port for s in servers]))
ready.with_suffix(".tmp").replace(ready)
# The owner writes this signal even on test failure. A watchdog also bounds
# lifetime if the owner dies without cleanup or a handler becomes stuck.
stop = pathlib.Path(sys.argv[1] + ".stop")
while not stop.exists():
    threading.Event().wait(0.05)
watchdog.cancel()
