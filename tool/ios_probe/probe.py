import argparse
import contextlib
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import select
import signal
import socket
import subprocess
import sys
import tempfile

import build
import endpoint
import lab
import report


class Rejected(Exception):
    pass


def require(ok, reason):
    if not ok:
        raise Rejected(reason)


def simctl(*args, check=True, timeout=45, env=None):
    return subprocess.run(['xcrun', 'simctl', *args], capture_output=True, text=True, check=check,
                          stdin=subprocess.DEVNULL, timeout=timeout, env=env)


def device(choice):
    groups = json.loads(simctl('list', 'devices', 'booted', '-j').stdout)['devices']
    matches = [d['udid'] for runtime, devices in groups.items() if '.iOS-' in runtime
               for d in devices if d['state'] == 'Booted' and choice in ('booted', d['udid'])]
    require(len(matches) == 1, 'Select exactly one booted iOS Simulator with --device UDID.')
    return matches[0]


def port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


@contextlib.contextmanager
def installed(target, client):
    bundle = build.identifier(client)
    app = build.OUT / (client + '.app')
    require(app.is_dir(), f'Build {client} first.')
    require(simctl('get_app_container', target, bundle, 'data', check=False).returncode != 0,
            f'Remove the previous {client} test bundle first.')
    simctl('install', target, app)
    try:
        home = Path(simctl('get_app_container', target, bundle, 'data').stdout.strip()) / 'Documents'
        home.mkdir(exist_ok=True)
        yield home
    finally:
        simctl('uninstall', target, bundle)


def launch(target, home, client, settings):
    bundle = build.identifier(client)
    pipe = home / 'input'
    result = home / 'result.json'
    result.unlink(missing_ok=True)
    os.mkfifo(pipe, 0o600)
    try:
        with socket.socket() as closed, open(pipe, 'r+b', buffering=0) as writer:
            closed.bind(('127.0.0.1', 0))
            data = json.dumps(dict(settings, closed=closed.getsockname()[1],
                                   socks=0 if client == 'direct' else port())).encode()
            closed.close()
            require(len(data) < 4096, 'Input exceeds 4095 bytes.')
            writer.write(len(data).to_bytes(4, 'big') + data)
            # Go takes its environment at process launch, before Swift loads the library.
            lab_relay = client == 'concord' and settings.get('requireRoute') == lab.CIDR
            env = dict(os.environ, SIMCTL_CHILD_TS_DEBUG_USE_DERP_HTTP='true' if lab_relay else 'false')
            env['SIMCTL_CHILD_PROBE_ECHO'] = '1' if settings.get('benchmark') else '0'
            try:
                if settings.get('benchmark'):
                    env['SIMCTL_CHILD_PROBE_HOME'] = str(home)
                    child = simctl('spawn', target, build.OUT / 'concord.app/Probe', timeout=240, check=False, env=env)
                    if child.returncode == 128 + signal.SIGALRM:
                        return {'failure': 'timeout.process', 'loopbackLab': lab_relay}
                else:
                    simctl('launch', '--console', target, bundle, timeout=240, check=False, env=env)
            except subprocess.TimeoutExpired:
                if not settings.get('benchmark'):
                    simctl('terminate', target, bundle, check=False)
                return {'failure': 'timeout.process', 'loopbackLab': lab_relay}
        if not result.exists():
            return {'failure': 'launchOrCrash', 'loopbackLab': lab_relay}
        row = json.loads(result.read_text())
        if row.get('stopped') is False:
            row.setdefault('failure', 'engine.stop')
        return row
    finally:
        pipe.unlink(missing_ok=True)


def dns_servers():
    text = subprocess.check_output(['scutil', '--dns'], text=True)
    found = re.findall(r'nameserver\[\d+\] : ([\da-fA-F.:]+)$', text, re.M)
    ips = [ipaddress.ip_address(value) for value in dict.fromkeys(found)]
    return [f'[{ip}]:53' if ip.version == 6 else f'{ip}:53' for ip in ips if not ip.is_link_local]


def validate_mesh(cfg):
    require(isinstance(cfg, dict), 'Provide the trial as a JSON object via stdin.')
    url = cfg.get('controlURL', '')
    if url:
        match = re.fullmatch(r'http://127\.0\.0\.1:(\d{1,5})', url)
        require(match and 0 < int(match[1]) < 65536, 'Only loopback Headscale or default control is supported.')
    for key in ('authKey', 'peerAuthKey'):
        if key == 'authKey' or key in cfg:
            require(isinstance(cfg.get(key), str) and re.fullmatch('[!-~]+', cfg[key]), 'Missing or invalid auth key.')
    if 'peerAuthKey' not in cfg:
        require(all(cfg.get(k) for k in ('ip', 'peer', 'port', 'udpPort')), 'Explicitly approve a peer and both services.')
        require(ipaddress.ip_address(cfg['ip']) in ipaddress.ip_network('100.64.0.0/10'), 'Not a tailnet peer.')
    if 'subnet' in cfg:
        ipaddress.ip_address(cfg['subnet'])
        require(cfg.get('subnetPort'), 'Specify the approved subnet service port.')


@contextlib.contextmanager
def approved_peer(cfg, authority):
    if 'peerAuthKey' not in cfg:
        yield
        return
    binary = build.peer_binary()
    relay_env = {'TS_DEBUG_USE_DERP_HTTP': 'true'} if authority else {}
    with tempfile.TemporaryDirectory() as tmp, subprocess.Popen(
            [binary], cwd=tmp, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            env={'HOME': tmp, 'TS_NO_LOGS_NO_SUPPORT': 'true', **relay_env}) as process:
        try:
            peer = dict(peerAuthKey=cfg.pop('peerAuthKey'), controlURL=cfg.get('controlURL', ''))
            if authority:
                peer['labSubnet'] = lab.CIDR
                peer['labService'] = lab.SERVICE
                peer['benchmark'] = cfg.get('benchmark', False)
            process.stdin.write(json.dumps(peer).encode() + b'\n')
            process.stdin.flush()
            require(select.select([process.stdout], [], [], 95)[0], 'Peer join timeout.')
            data = process.stdout.readline()
            require(data, 'Peer join failed.')
            cfg.update(json.loads(data))
            if authority:
                authority.approve()
                cfg.update(subnet=lab.SERVICE, subnetPort=34567, requireRoute=lab.CIDR)
            stats = {}
            yield stats
        finally:
            process.stdin.close()
            try:
                process.wait(timeout=20)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
            require(process.returncode == 0, 'Temporary peer failed; verify removal on the control server.')
        stats.update(json.loads(process.stdout.readline()))


def mesh(args, target):
    require(not args.benchmark or (args.lab and not args.traffic_first),
            '--benchmark requires --lab and discovery pings.')
    if args.smoke:
        with installed(target, 'concord') as home:
            return [dict(launch(target, home, 'concord', {'phase': 'smoke'}), phase='smoke')]
    source = lab.authority(args.headscale) if args.lab else contextlib.nullcontext()
    with source as authority:
        cfg = authority.clients() if authority else json.load(sys.stdin)
        validate_mesh(cfg)
        cfg['discoveryFirst'] = not args.traffic_first
        cfg['benchmark'] = args.benchmark
        return enrollment(target, cfg, authority)


@contextlib.contextmanager
def trial_home(target, benchmark):
    if benchmark:
        with tempfile.TemporaryDirectory() as home:
            yield Path(home)
    else:
        with installed(target, 'concord') as home:
            yield home


def enrollment(target, raw, authority):
    keys = ('authKey', 'peerAuthKey', 'controlURL', 'peer', 'ip', 'ipv6', 'port', 'udpPort', 'banner',
            'subnet', 'subnetPort', 'subnetBanner', 'discoveryFirst', 'benchmark')
    cfg = {key: raw[key] for key in keys if key in raw}
    cfg.update(hostname='probe-' + secrets.token_hex(6), dns=dns_servers())
    rows = []
    with approved_peer(cfg, authority) as stats, trial_home(target, cfg.get('benchmark')) as home:
        auth = cfg.pop('authKey')
        try:
            for phase in ('join', 'resume'):
                trial = dict(cfg, phase=phase)
                if phase == 'join':
                    trial['authKey'] = auth
                row = launch(target, home, 'concord', trial)
                row['phase'] = phase
                rows.append(row)
                if 'failure' in row:
                    break
        finally:
            if not rows or rows[-1].get('logout') is not True:
                cleanup = launch(target, home, 'concord', dict(cfg, phase='cleanup'))
                rows.append(dict(cleanup, phase='cleanup'))
                if not cleanup.get('logout'):
                    rows[-1].setdefault('failure', 'unconfirmedLogout')
    if stats:
        rows[-1]['peerTotals'] = stats
    resume = next((row for row in rows if row['phase'] == 'resume'), None)
    if cfg.get('benchmark') and resume and 'failure' not in resume:
        windows = [resume.get(mode, {}).get('exchanges', 0) for mode in ('paced', 'burst')]
        required = {'engineStart', 'warmupExchanges', 'firstDemandMs', 'idle', 'tsnetLoadedBeforeDemand', 'stateBeforeDemand',
                    'meshPath', 'pathBeforeTraffic'}
        if not all(windows) or not required.issubset(resume) or 'peakBytes' in resume:
            resume['failure'] = 'benchmark.incomplete'
        elif any(abs(resume[mode].get('durationMs', 0) - 4000) >= 25 for mode in ('idle', 'paced', 'burst')):
            resume['failure'] = 'benchmark.duration'
        elif (windows[0] != 160 or resume['paced'].get('maxLatenessMs', 25) >= 25
              or resume['paced'].get('lastReplyMs', 4001) > 4000):
            resume['failure'] = 'benchmark.pacing'
        elif stats.get('peerEchoes') != sum(windows) + resume['warmupExchanges']:
            resume['failure'] = 'benchmark.peerCount'
    return rows


def schedule(only, quick):
    sequence = ['direct']
    if only:
        return sequence + [only] * (1 if quick else 8)
    return sequence + ['concord' if letter == 'A' else 'mihomo' for letter in ('ABBA' if quick else 'ABBABAAB' * 2)]


def fixed_server(raw):
    node = raw['node']
    require(node.get('type') == 'ss' and set(node) == {'type', 'server', 'port', 'cipher', 'password'},
            'Use one fixed Shadowsocks node without plugins.')
    for key in ('host', 'directExit', 'proxyExit'):
        raw[key] = str(ipaddress.ip_address(raw[key]))
    ipaddress.ip_address(node['server'])
    require(raw['directExit'] != raw['proxyExit'], 'The server must distinguish the two exits.')
    return {k: raw[k] for k in ('host', 'port', 'pin', 'token', 'node', 'directExit', 'proxyExit')}


def sim(args, target):
    rows = []
    order = schedule(args.only, args.quick)
    with contextlib.ExitStack() as stack:
        homes = {k: stack.enter_context(installed(target, k)) for k in dict.fromkeys(order)}
        server = fixed_server(json.load(sys.stdin)) if args.remote else stack.enter_context(endpoint.serve())
        for index, client in enumerate(order):
            direct = client == 'direct'
            cfg = {k: v for k, v in server.items() if not direct or k != 'node'}
            cfg.update(expected=server.get('directExit' if direct else 'proxyExit', '127.0.0.1'), quick=args.quick)
            row = launch(target, homes[client], client, cfg)
            row.update(client=client, platform='simulator', network='remote' if args.remote else 'loopback',
                       index=index, transport='ss' if args.remote else 'local', quick=args.quick)
            rows.append(row)
            if direct and 'failure' in row:
                break
    return rows


def main():
    cli = argparse.ArgumentParser(description='Isolated arm64 iOS trials. No VPN or system settings are changed.')
    commands = cli.add_subparsers(dest='command', required=True)
    compile_app = commands.add_parser('build', help='Build dedicated release hosts. Requires stock simulator frameworks.')
    run = commands.add_parser('sim', help='Run a direct baseline and ABBA; loopback unless --remote.')
    tail = commands.add_parser('mesh', help='JSON stdin: authKey and peerAuthKey, or peer/ip/port/udpPort; TCP + UDP echo. '
                                'Optional ipv6, banner, subnet/subnetPort, controlURL (loopback only).')
    commands.add_parser('report', help='Summarize simulator or device result JSON from stdin.')
    for cmd in (compile_app, run):
        cmd.add_argument('--only', choices=('concord', 'mihomo'))
    for cmd in (run, tail):
        cmd.add_argument('--device', default='booted')
    mode = tail.add_mutually_exclusive_group()
    mode.add_argument('--smoke', action='store_true', help='ABI and engine bootstrap only. No keys, no join.')
    mode.add_argument('--lab', action='store_true', help='Start disposable loopback Headscale, user-mode peer and test subnet.')
    tail.add_argument('--headscale', default='headscale', help='Headscale v0.29.9 executable for --lab.')
    tail.add_argument('--benchmark', action='store_true', help='Measure idle, first MagicDNS lookup and 4 KiB echo windows in --lab.')
    tail.add_argument('--traffic-first', action='store_true', help='Measure 300 cold packets over 15 seconds without a prior mesh ping.')
    run.add_argument('--quick', action='store_true', help='One ABBA block, two probes, five datagrams, 320 KiB/trial.')
    run.add_argument('--remote', action='store_true', help='Private JSON stdin: endpoint settings plus directExit, proxyExit and node.')
    args = cli.parse_args()
    if args.command == 'build':
        for kind in ['direct', *([args.only] if args.only else ['concord', 'mihomo'])]:
            build.build(kind)
        return 0
    if args.command == 'report':
        payload = json.load(sys.stdin)
        print(json.dumps(report.summary(payload['rows']), indent=2))
        return 0
    target = device(args.device)
    rows = mesh(args, target) if args.command == 'mesh' else sim(args, target)
    payload = {'rows': rows, 'summary': report.summary(rows)}
    if args.command == 'sim':
        payload['versions'] = {'mihomo': build.MIHOMO[1], 'concord': subprocess.check_output(
            ['git', '-C', build.ROOT / 'concord', 'rev-parse', 'HEAD'], text=True).strip()}
    print(json.dumps(payload, indent=2))
    return int(any('failure' in row for row in rows))


if __name__ == '__main__':
    os.umask(0o077)
    try:
        sys.exit(main())
    except Rejected as error:
        sys.exit(str(error))
    except (KeyError, TypeError, ValueError, OSError, subprocess.SubprocessError):
        sys.exit('Probe input, toolchain or isolated host failed. No private details printed.')
