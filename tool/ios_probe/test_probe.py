import contextlib
import ctypes as c
import json
import socket
import socketserver
import struct
import threading
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import endpoint
import probe
import report


class ProtocolTests(unittest.TestCase):
    def test_pair_orientation_exclusions_and_retained_failures(self):
        order = probe.schedule(None, False)
        runs = [dict(client=name, platform='simulator', network='loopback', thermal=0, thermalEnd=0,
                     samples=[dict(kind='fresh', firstMs=i + 1, status='ok')]) for i, name in enumerate(order)]
        runs[1]['failure'] = 'timeout.process'
        runs[3]['thermalEnd'] = 1
        runs[5]['meshPath'] = 'relay'
        runs[8]['samples'].append(dict(kind='reused', status='timeout'))
        result = report.compare(runs)
        self.assertEqual([e['reason'] for e in result['excluded']],
                         ['failedTrial', 'thermalChange', 'meshPath', 'failedTrial'])
        self.assertEqual(result['clients']['concord']['failedTrials'], 1)
        self.assertEqual(result['clients']['mihomo']['timeouts'], 1)
        self.assertEqual(result['paired']['fresh.firstMs'], dict(n=4, median=0, iqr=2))

    def test_mixed_fresh_requests_disqualify_legacy_trial(self):
        run = dict(client='concord', platform='simulator', samples=[
            dict(kind='fresh', status='ok', firstMs=1),
            dict(kind='fresh', status='timeout')])
        other = dict(client='mihomo', platform='simulator', samples=[dict(kind='fresh', status='ok', firstMs=3)])
        result = report.compare([run, other])
        self.assertEqual(result['clients']['concord']['failedTrials'], 1)
        self.assertEqual(result['clients']['concord']['timeouts'], 1)
        self.assertNotIn('fresh.firstMs', result['clients']['concord']['metrics'])
        self.assertEqual(result['excluded'], [dict(pair=0, reason='failedTrial')])
        self.assertNotIn('fresh.firstMs', result['paired'])

    def test_route_timings_and_partial_outcomes_survive_aggregation(self):
        common = dict(platform='phone', network='wifi', mode='routes', tcpName='ok', systemDNS=True,
                      tcpIPv4='ok', tcpIPv6='ok', subnet='notConfigured', ipv6Exit=True)
        rows = [dict(common, client='FlClash', tcpIPv4Ms=10, tcpIPv6Ms=15, tcpNameMs=20),
                dict(common, client='Clash Mi', tcpIPv4Ms=12, tcpIPv6Ms=13, tcpNameMs=17),
                dict(common, client='Clash Mi', tcpIPv6='connect', tcpIPv6Ms=5000, failure='tcpIPv6'),
                dict(common, client='FlClash', failure='lan.echo')]
        result = report.summary(rows)['phone/wifi/routes']
        self.assertEqual(result['paired']['tcpIPv4Ms']['median'], -2)
        self.assertEqual(result['paired']['tcpIPv6Ms']['median'], 2)
        self.assertEqual(result['paired']['tcpNameMs']['median'], 3)
        mi = result['clients']['Clash Mi']
        self.assertEqual(mi['metrics']['tcpIPv6Ms']['p95'], 13)
        self.assertEqual(mi['routes']['tcpIPv6'], {'ok': 1, 'connect': 1})
        self.assertEqual(mi['routes']['systemDNS'], {'ok': 2})
        self.assertEqual(mi['routes']['subnet'], {'notConfigured': 2})
        self.assertEqual(result['clients']['FlClash']['routes']['lan'], {'echo': 1})

    def test_udp_outages_count_but_unsent_packets_and_failed_pairs_do_not(self):
        runs = [dict(client='concord', platform='simulator', failure='udp.timeout', udpMs=[-1, -1]),
                dict(client='mihomo', platform='simulator', udpMs=[3, 4]),
                dict(client='mihomo', platform='simulator', failure='udp.transport', udpMs=[1, -1]),
                dict(client='concord', platform='simulator', udpMs=[3, 4])]
        result = report.compare(runs)
        self.assertEqual(result['clients']['concord']['metrics']['lossPct'], {'p50': 50, 'p95': 95})
        self.assertEqual(result['clients']['mihomo']['metrics']['lossPct']['p95'], 0)
        self.assertEqual(result['paired'], {})
        self.assertEqual([e['reason'] for e in result['excluded']], ['failedTrial', 'failedTrial'])

    def test_cold_and_steady_mesh_windows_remain_distinct(self):
        row = dict(phase='join', loopbackLab=True, meshPath='direct', coldUdpMs=[-1, 5], udpMs=[-1, -1],
                   magicDNS=True, magicDNSv6='noData', failure='udp.timeout')
        result = next(iter(report.summary([row]).values()))
        self.assertNotIn('difference', result)
        client = result['clients']['concord']
        self.assertEqual(client['metrics']['coldLossPct']['p50'], 50)
        self.assertEqual(client['metrics']['lossPct']['p50'], 100)
        self.assertEqual(client['routes']['magicDNSv6'], {'noData': 1})
        row.pop('udpMs')
        row['coldUdpMs'] = [-1, -1]
        row['failure'] = 'udp.transport'
        client = next(iter(report.summary([row]).values()))['clients']['concord']
        self.assertEqual(client['metrics']['coldLossPct']['p50'], 100)
        self.assertNotIn('lossPct', client['metrics'])

    @unittest.skipUnless(sys.platform == 'darwin', 'Swift toolchain')
    def test_swift_route_propagation_and_locked_energy(self):
        root = Path(__file__).parent
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / 'check'
            subprocess.run(['xcrun', '--sdk', 'macosx', 'swiftc', root / 'App/PeerApproval.swift',
                            root / 'App/LockedEnergy.swift', root / 'TestApproval.swift', '-o', binary], check=True)
            subprocess.run([binary], check=True)

    def test_spawn_alarm_is_a_timeout(self):
        with tempfile.TemporaryDirectory() as home, patch.object(probe, 'simctl') as spawn:
            spawn.return_value.returncode = 142
            result = probe.launch('booted', Path(home), 'concord', dict(benchmark=True, requireRoute=probe.lab.CIDR))
            self.assertEqual(result.get('failure'), 'timeout.process')
            self.assertTrue(result.get('loopbackLab'))

    def test_rejects_distorted_windows_even_after_failed_cleanup(self):
        for count, lateness, last, burst_ms, idle_ms, reason in [
                (80, 0, 3980, 4000, 4000, 'pacing'), (160, 250, 3980, 4000, 4000, 'pacing'),
                (160, 1, 4010, 4000, 4000, 'pacing'), (160, 1, 3980, 4500, 4000, 'duration'),
                (160, 1, 3980, 4000, 4100, 'duration')]:
            resume = dict(warmupExchanges=5, engineStart={}, idle=dict(durationMs=idle_ms), stateBeforeDemand='running',
                          tsnetLoadedBeforeDemand=True, firstDemandMs=2, meshPath='direct', pathBeforeTraffic='direct',
                          paced=dict(exchanges=count, durationMs=max(4000, last), maxLatenessMs=lateness, lastReplyMs=last),
                          burst=dict(exchanges=500, durationMs=burst_ms))
            stats = {'peerEchoes': count + 505}
            with (self.subTest(reason=reason, count=count),
                  patch.object(probe, 'approved_peer', return_value=contextlib.nullcontext(stats)),
                  patch.object(probe, 'trial_home', return_value=contextlib.nullcontext()),
                  patch.object(probe, 'dns_servers', return_value=[]),
                  patch.object(probe, 'launch', side_effect=[{}, resume, {'failure': 'timeout.process'}])):
                rows = probe.enrollment('booted', dict(benchmark=True, authKey='test'), None)
                self.assertEqual(rows[1].get('failure'), 'benchmark.' + reason)
                self.assertEqual(rows[2].get('failure'), 'timeout.process')

    def test_mesh_requires_approved_peer_and_rejects_remote_http(self):
        for cfg in [dict(authKey='key'), dict(authKey='key', peerAuthKey='key', controlURL='http://example.org'),
                    dict(authKey='key', peer='peer', ip='192.0.2.1', port=22, udpPort=53)]:
            with self.assertRaises(probe.Rejected):
                probe.validate_mesh(cfg)

    def test_neutral_process_resources_are_not_proxy_measurements(self):
        metrics = report.metrics(dict(platform='phone', peakBytes=42, udpMs=[30, -1, 20, 10]))
        self.assertNotIn('peakBytes', metrics)
        self.assertEqual(metrics['jitterMs'], [10])
        self.assertEqual(metrics['lossPct'], [25])


class Timing(c.Structure):
    _fields_ = [(k, c.c_double) for k in ('dns', 'connect', 'tls', 'first', 'total')] + [('status', c.c_int)]


@unittest.skipUnless(sys.platform == 'darwin', 'Apple transport')
class TransportTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / 'client.dylib'
            subprocess.run(['xcrun', '--sdk', 'macosx', 'clang', '-dynamiclib', '-Wno-deprecated-declarations',
                            '-framework', 'Security', '-framework', 'CoreFoundation',
                            Path(__file__).parent / 'App/Native.c', '-o', binary], check=True)
            cls.client = c.CDLL(str(binary))
        cls.client.channel.restype = c.c_void_p
        cls.client.dispose.argtypes = [c.c_void_p]
        cls.client.request.argtypes = [c.c_void_p, c.c_char_p, c.c_int, c.c_int, c.c_char_p, c.c_char_p,
                                       c.c_char_p, c.c_int, c.c_int]
        cls.client.request.restype = Timing

    def test_echo_rejects_stale_reply_on_reused_stream(self):
        self.client.echo_block.argtypes = [c.c_int, c.c_uint64, c.c_uint64]
        self.client.echo_block.restype = c.c_int
        client, peer = socket.socketpair()
        with client:
            def respond():
                with peer:
                    first = peer.recv(4096, socket.MSG_WAITALL)
                    peer.sendall(first)
                    peer.recv(4096, socket.MSG_WAITALL)
                    peer.sendall(first)

            worker = threading.Thread(target=respond)
            worker.start()
            self.assertEqual(self.client.echo_block(client.fileno(), 42, 1), 0)
            self.assertEqual(self.client.echo_block(client.fileno(), 42, 2), 1)
            worker.join()

        client, peer = socket.socketpair()
        with client, peer:
            client.setsockopt(socket.SOL_SOCKET, socket.SO_RCVTIMEO, struct.pack('@ll', 0, 30000))
            self.assertEqual(self.client.echo_block(client.fileno(), 42, 3), 2)
            peer.shutdown(socket.SHUT_WR)
            self.assertEqual(self.client.echo_block(client.fileno(), 42, 4), 3)

    def test_route_outages_retain_independent_proofs(self):
        class IPv6(socketserver.TCPServer):
            address_family = socket.AF_INET6

        class Echo(socketserver.BaseRequestHandler):
            def handle(self):
                self.request.sendall(self.request.recv(24, socket.MSG_WAITALL))

        class UdpEcho(socketserver.BaseRequestHandler):
            def handle(self):
                data, sock = self.request
                sock.sendto(data, self.client_address)

        class NoEcho(socketserver.BaseRequestHandler):
            def handle(self):
                self.request.recv(24, socket.MSG_WAITALL)

        @contextlib.contextmanager
        def serve(server):
            with server:
                worker = threading.Thread(target=server.serve_forever, args=(0.05,))
                worker.start()
                try:
                    yield server.server_address[1]
                finally:
                    server.shutdown()
                    worker.join()

        root = Path(__file__).parent
        with tempfile.TemporaryDirectory() as tmp:
            obj, binary = Path(tmp) / 'native.o', Path(tmp) / 'routes'
            subprocess.run(['xcrun', '--sdk', 'macosx', 'clang', '-Wno-deprecated-declarations', '-c',
                            root / 'App/Native.c', '-o', obj], check=True)
            subprocess.run(['xcrun', '--sdk', 'macosx', 'swiftc', '-import-objc-header', root / 'App/Native.h',
                            root / 'App/Trial.swift', root / 'TestRoutes.swift', obj, '-framework', 'Security',
                            '-o', binary], check=True)
            local = ('127.0.0.1', 0)
            with (serve(socketserver.TCPServer(local, Echo)) as port, serve(IPv6(('::1', port), Echo)),
                  serve(socketserver.TCPServer(local, NoEcho)) as broken, socket.socket(type=socket.SOCK_DGRAM) as silent):
                silent.bind(local)
                result = subprocess.check_output([binary, str(port), str(silent.getsockname()[1]), str(broken),
                                                  'localhost'], timeout=8)
                with serve(socketserver.UDPServer(local, UdpEcho)) as udp:
                    mismatch = json.loads(subprocess.check_output([binary, str(port), str(udp), str(port),
                                                                   '::1'], timeout=8))
        self.assertEqual(mismatch['failure'], 'systemDNS')
        self.assertEqual([mismatch.get(k) for k in ('systemDNS', 'tcpName', 'tcpIPv4', 'tcpIPv6', 'subnet', 'lan')],
                         [False, 'dns', 'ok', 'ok', True, True])
        self.assertEqual(report.packet_metrics(mismatch)['lossPct'], [0])
        row = json.loads(result)
        self.assertEqual(row['failure'], 'udp.timeout')
        self.assertEqual(row['coldUdpMs'], [-1])
        self.assertEqual(row['udpMs'], [-1])
        self.assertEqual([row[k] for k in ('tcpIPv4', 'tcpIPv6', 'tcpName', 'subnet', 'lan')],
                         ['ok', 'ok', 'ok', 'echo', True])
        result = report.compare([dict(row, platform='phone', client='FlClash')])['clients']['FlClash']
        self.assertEqual(result['routes']['subnet'], {'echo': 1})
        self.assertEqual(result['metrics']['lossPct']['p50'], 100)
        self.assertEqual(result['metrics']['coldLossPct']['p50'], 100)

    def test_keepalive_exact_payload_and_route_guards(self):
        with endpoint.serve() as cfg:
            def call(stream, *, socks=0, pin=cfg['pin'], expected='127.0.0.1'):
                return self.client.request(stream, cfg['host'].encode(), cfg['port'], socks, pin.encode(),
                                           expected.encode(), cfg['token'].encode(), 32768, 16385)
            stream = self.client.channel()
            try:
                first = call(stream)
                self.assertEqual(first.status, 0)
                self.assertGreater(first.tls, 0)
                second = call(stream)
                self.assertEqual(second.status, 0)
                self.assertEqual(second.tls, 0)
                self.assertEqual(call(stream, expected='192.0.2.1').status, 6)
            finally:
                self.client.dispose(stream)
            for options, status in [({'socks': probe.port()}, 1), ({'pin': 'wrong'}, 3)]:
                stream = self.client.channel()
                try:
                    self.assertEqual(call(stream, **options).status, status)
                finally:
                    self.client.dispose(stream)
            times = (c.c_double * 3)()
            first = c.c_double()
            self.assertEqual(self.client.datagrams(b'127.0.0.1', cfg['port'], 0, b'127.0.0.1', 3, times, c.byref(first)), 0)
            self.assertGreater(min(times), 0)
            self.assertEqual(first.value, times[0])
            self.assertEqual(self.client.datagrams(b'127.0.0.1', cfg['port'], 0, b'192.0.2.1', 3, times, c.byref(first)), 3)


if __name__ == '__main__':
    unittest.main()
