import argparse
import contextlib
import hashlib
import hmac
import http.server
import ipaddress
import json
from pathlib import Path
import secrets
import socket
import ssl
import subprocess
import tempfile
import threading


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    chunk = bytes(65536)

    def log_message(self, *args):
        pass

    def do_POST(self):
        if not hmac.compare_digest(self.headers.get('X-Trial', ''), self.server.token):
            self.send_error(403)
            return
        try:
            down = int(self.path.removeprefix('/'))
            up = int(self.headers['Content-Length'])
        except (ValueError, TypeError):
            self.send_error(400)
            return
        if not (0 <= down <= 8 << 20 and 0 <= up <= 2 << 20):
            self.send_error(413)
            return
        while up:
            part = self.rfile.read(min(up, len(self.chunk)))
            if not part:
                self.close_connection = True
                return
            up -= len(part)
        self.send_response(200)
        self.send_header('Content-Length', str(down))
        self.send_header('X-Exit', self.client_address[0])
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        while down > 0:
            self.wfile.write(self.chunk[:down])
            down -= len(self.chunk)


class Server(http.server.ThreadingHTTPServer):
    def get_request(self):
        sock, addr = super().get_request()
        sock.settimeout(12)
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        return self.tls.wrap_socket(sock, server_side=True, do_handshake_on_connect=False), addr

    def handle_error(self, *args):
        pass


def udp_loop(sock, stopped):
    sock.settimeout(0.25)
    while not stopped.is_set():
        try:
            packet, addr = sock.recvfrom(64)
        except TimeoutError:
            continue
        if len(packet) == 32 and packet.startswith(b'FCP1'):
            sock.sendto(packet + addr[0].encode('ascii'), addr)


@contextlib.contextmanager
def serve(bind='127.0.0.1', port=0):
    with tempfile.TemporaryDirectory() as tmp:
        cert = Path(tmp) / 'cert.pem'
        key = Path(tmp) / 'key.pem'
        subprocess.run(['openssl', 'req', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256',
                        '-x509', '-sha256', '-days', '2', '-nodes', '-subj', '/CN=probe',
                        '-keyout', key, '-out', cert], check=True, capture_output=True)
        pin = hashlib.sha256(ssl.PEM_cert_to_DER_cert(cert.read_text())).hexdigest()
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(cert, key)
    family = socket.AF_INET6 if ipaddress.ip_address(bind).version == 6 else socket.AF_INET
    class BoundServer(Server):
        address_family = family
    with BoundServer((bind, port), Handler) as server, socket.socket(family, socket.SOCK_DGRAM) as udp:
        server.tls = tls
        server.token = secrets.token_hex(24)
        udp.bind((bind, server.server_port))
        stop = threading.Event()
        tcp_thread = threading.Thread(target=server.serve_forever, daemon=True)
        echo = threading.Thread(target=udp_loop, args=(udp, stop), daemon=True)
        tcp_thread.start()
        echo.start()
        try:
            yield dict(host=bind, port=server.server_port, token=server.token, pin=pin)
        finally:
            stop.set()
            server.shutdown()
            echo.join()
            tcp_thread.join()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description='Dedicated test host only. Restrict TCP and UDP to approved source IPs.')
    parser.add_argument('--bind', required=True, type=ipaddress.ip_address)
    parser.add_argument('--port', type=int, default=8443)
    parser.add_argument('--private', type=Path, required=True, help='new private settings file; never log or publish')
    args = parser.parse_args()
    with serve(str(args.bind), args.port) as settings:
        args.private.touch(mode=0o600, exist_ok=False)
        try:
            args.private.write_text(json.dumps(settings))
            threading.Event().wait()
        except KeyboardInterrupt:
            pass
        finally:
            args.private.unlink(missing_ok=True)
