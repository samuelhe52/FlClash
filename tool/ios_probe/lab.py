import contextlib
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import threading

CIDR = '192.0.2.0/24'
SERVICE = '192.0.2.7'


class Authority:
    def __init__(self, executable, home, port):
        self.home = home
        self.url = f'http://127.0.0.1:{port}'
        config = home / 'config.yaml'
        self.cli = [executable, '-c', config]
        self.env = {'HOME': str(home), 'PATH': os.defpath}
        config.write_text(f'''server_url: {self.url}
listen_addr: 127.0.0.1:{port}
metrics_listen_addr: 127.0.0.1:0
grpc_listen_addr: 127.0.0.1:0
noise:
  private_key_path: {home}/noise.key
prefixes:
  v4: 100.64.0.0/10
  v6: fd7a:115c:a1e0::/48
derp:
  server:
    enabled: true
    region_id: 999
    region_code: loop
    region_name: Loopback
    verify_clients: true
    private_key_path: {home}/derp.key
    stun_listen_addr: 127.0.0.1:0
    automatically_add_embedded_derp_region: true
    ipv4: 127.0.0.1
  urls: []
  paths: []
  auto_update_enabled: false
disable_check_updates: true
database:
  type: sqlite
  sqlite:
    path: {home}/lab.sqlite
policy:
  mode: file
  path: ''
dns:
  magic_dns: true
  base_domain: lab.ts.net
  override_local_dns: false
  nameservers:
    global: []
unix_socket: {home}/control.sock
logtail:
  enabled: false
''')

    def rpc(self, *args):
        reply = subprocess.run([*self.cli, *args, '-o', 'json'], env=self.env, cwd=self.home,
                               capture_output=True, timeout=10, check=True)
        return json.loads(reply.stdout)

    def clients(self):
        user = self.rpc('users', 'create', 'lab')['id']
        def issue():
            return self.rpc('preauthkeys', 'create', '-u', str(user), '--expiration', '10m')['key']
        return dict(controlURL=self.url, authKey=issue(), peerAuthKey=issue())

    def approve(self):
        peer, = self.rpc('nodes', 'list')
        self.rpc('nodes', 'approve-routes', '--identifier', str(peer['id']), '--routes', CIDR, '--force')


def drain(pipe, ready):
    for line in pipe:
        if b'listening' in line.lower():
            ready.set()


@contextlib.contextmanager
def authority(command):
    executable = shutil.which(command)
    if not executable:
        raise FileNotFoundError('headscale')
    with tempfile.TemporaryDirectory(dir='/tmp', prefix='probe-') as tmp:
        with socket.socket() as reservation:
            reservation.bind(('127.0.0.1', 0))
            authority = Authority(Path(executable).resolve(), Path(tmp), reservation.getsockname()[1])
        with subprocess.Popen([*authority.cli, 'serve'], cwd=tmp, env=authority.env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as process:
            ready = threading.Event()
            output = threading.Thread(target=drain, args=(process.stdout, ready), daemon=True)
            output.start()
            try:
                if not ready.wait(10):
                    raise TimeoutError('Headscale startup')
                yield authority
            finally:
                process.terminate()
                try:
                    process.wait(6)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
                output.join()
