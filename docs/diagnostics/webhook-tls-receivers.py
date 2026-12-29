"""Temporary HTTPS receivers for the #465 webhook measurement. Test use only.

authority DIR          make a throwaway CA, its revocation list and a certificate for
                       127.0.0.1 in DIR, serve the list, and on a GitHub-hosted Windows
                       runner trust the CA until "quit"
receivers COUNT [DIR]  COUNT receivers on 127.0.0.1; plain HTTP without DIR

Both print one line when ready and read commands ("stats", "quit") from stdin. The end of
stdin ends them too, so a crashed measurement process leaves no receiver behind.
"""
import http.server
import os
import shutil
import socket
import ssl
import subprocess
import sys
import threading

CONFIG = """[req]
distinguished_name = dn
prompt = no
[dn]
CN = {name}
[ca_ext]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
[leaf_ext]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
authorityKeyIdentifier = keyid
subjectAltName = IP:127.0.0.1, DNS:127.0.0.1, DNS:localhost
crlDistributionPoints = URI:http://127.0.0.1:{port}/ca.crl
[ca]
default_ca = own
[own]
database = index.txt
crlnumber = crlnumber
default_md = sha256
default_crl_days = 2
"""


def reply(line):
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


def find_openssl():
    found = shutil.which("openssl")
    paths = [found] if found else []
    root = os.environ.get("ProgramFiles", "C:\\Program Files")
    paths += [os.path.join(root, "OpenSSL", "bin", "openssl.exe"),
              os.path.join(root, "Git", "mingw64", "bin", "openssl.exe"),
              os.path.join(root, "Git", "usr", "bin", "openssl.exe")]
    for path in paths:
        if os.path.exists(path):
            return path
    raise SystemExit("openssl not found")


def run(directory, *arguments):
    result = subprocess.run(arguments, cwd=directory, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if result.returncode != 0:
        raise SystemExit("%r failed:\n%s" % (arguments, result.stdout.decode(errors="replace")))


def authority(directory):
    class RevocationList(http.server.BaseHTTPRequestHandler):
        fetched = 0

        def do_GET(self):
            RevocationList.fetched += 1
            with open(os.path.join(directory, "ca.crl"), "rb") as file:
                data = file.read()
            self.send_response(200)
            self.send_header("Content-Type", "application/pkix-crl")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *_):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), RevocationList)
    openssl = find_openssl()
    # Relative names only: OpenSSL reads a backslash in its configuration as an escape.
    for file, name in (("ca.cnf", "SwiftMCP 465 throwaway test CA"), ("leaf.cnf", "127.0.0.1")):
        with open(os.path.join(directory, file), "w") as output:
            output.write(CONFIG.format(name=name, port=server.server_address[1]))
    open(os.path.join(directory, "index.txt"), "w").close()
    with open(os.path.join(directory, "crlnumber"), "w") as output:
        output.write("01\n")
    run(directory, openssl, "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "2",
        "-config", "ca.cnf", "-extensions", "ca_ext", "-keyout", "ca.key", "-out", "ca.crt")
    run(directory, openssl, "req", "-new", "-newkey", "rsa:2048", "-nodes", "-sha256",
        "-config", "leaf.cnf", "-keyout", "leaf.key", "-out", "leaf.csr")
    run(directory, openssl, "x509", "-req", "-sha256", "-days", "2", "-in", "leaf.csr", "-CA", "ca.crt",
        "-CAkey", "ca.key", "-set_serial", "4650", "-extfile", "leaf.cnf", "-extensions", "leaf_ext",
        "-out", "leaf.crt")
    run(directory, openssl, "ca", "-gencrl", "-config", "ca.cnf", "-keyfile", "ca.key", "-cert", "ca.crt",
        "-out", "crl.pem")
    run(directory, openssl, "crl", "-in", "crl.pem", "-outform", "DER", "-out", "ca.crl")
    threading.Thread(target=server.serve_forever, daemon=True).start()

    # A user's own machine must never trust this CA.
    trusts = sys.platform == "win32" and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted"
    certutil = os.path.join(os.environ.get("SystemRoot", "C:\\Windows"), "System32", "certutil.exe")
    if trusts:
        run(directory, certutil, "-addstore", "-f", "Root", "ca.crt")
    reply("READY trusted=%s openssl=%s" % (trusts, openssl))
    try:
        for line in sys.stdin:
            if line.strip() == "stats":
                reply("STATS revocationListFetches=%d" % RevocationList.fetched)
            else:
                break
    finally:
        if trusts:
            run(directory, certutil, "-delstore", "Root", "SwiftMCP 465 throwaway test CA")
    reply("BYE")


class Receivers:
    def __init__(self, count, context):
        self.context = context
        self.lock = threading.Lock()
        self.counts = dict.fromkeys(
            ("requests", "opened", "active", "handshakes", "handshakeErrors", "resumed", "tls12", "tls13"), 0)
        self.listeners = []
        for _ in range(count):
            listener = socket.socket()
            listener.bind(("127.0.0.1", 0))
            listener.listen(64)
            self.listeners.append(listener)
        for listener in self.listeners:
            threading.Thread(target=self.accept, args=(listener,), daemon=True).start()

    def add(self, **changes):
        with self.lock:
            for key, value in changes.items():
                self.counts[key] += value

    def accept(self, listener):
        number = 0
        while True:
            client, _ = listener.accept()
            number += 1
            self.add(opened=1, active=1)
            threading.Thread(target=self.serve, args=(client, number), daemon=True).start()

    def serve(self, client, number):
        try:
            if self.context:
                try:
                    client = self.context.wrap_socket(client, server_side=True)
                except OSError:
                    self.add(handshakeErrors=1)
                    return
                self.add(handshakes=1, resumed=int(client.session_reused),
                         tls12=int(client.version() == "TLSv1.2"), tls13=int(client.version() == "TLSv1.3"))
            self.answer(client, number)
        except OSError:
            pass  # The client left.
        finally:
            client.close()
            self.add(active=-1)

    def answer(self, client, number):
        """Keeps the connection open even when asked to close it. Surplus bytes are kept."""
        pending = b""
        while True:
            while b"\r\n\r\n" not in pending:
                data = client.recv(4096)
                if not data:
                    return
                pending += data
            head, pending = pending.split(b"\r\n\r\n", 1)
            length = 0
            for line in head.split(b"\r\n")[1:]:
                name, _, value = line.partition(b":")
                if name.strip().lower() == b"content-length":
                    length = int(value)
            while len(pending) < length:
                data = client.recv(4096)
                if not data:
                    return
                pending += data
            body, pending = pending[:length], pending[length:]
            self.add(requests=1)
            text = b"conn=%d:%s" % (number, body)
            client.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %d\r\n"
                           b"Connection: keep-alive\r\n\r\n%s" % (len(text), text))


def receivers(count, directory):
    context = None
    if directory:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(os.path.join(directory, "leaf.crt"), os.path.join(directory, "leaf.key"))
    group = Receivers(count, context)
    reply("READY " + " ".join(str(listener.getsockname()[1]) for listener in group.listeners))
    for line in sys.stdin:
        if line.strip() != "stats":
            break
        with group.lock:
            reply("STATS " + " ".join("%s=%d" % item for item in group.counts.items()))
    os._exit(0)


if __name__ == "__main__":
    if sys.argv[1] == "authority":
        authority(sys.argv[2])
    else:
        receivers(int(sys.argv[2]), sys.argv[3] if len(sys.argv) > 3 else None)
