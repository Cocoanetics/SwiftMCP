"""Loopback TLS fixture; deliberately ignores Connection: close to retain TLS.

The private key is public test data. Never use this certificate outside tests.
"""
import http.server
import json
import pathlib
import ssl
import sys
import threading

root = pathlib.Path(__file__).parent
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(root / "cert.pem", root / "key.pem")


class Receiver(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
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
# stdin EOF terminates the fixture, including its daemon threads.
sys.stdin.buffer.read()
