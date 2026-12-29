from collections import Counter, defaultdict
from statistics import mean, median


def percentile(values, p):
    ordered = sorted(values)
    position = p * (len(ordered) - 1)
    lower = int(position)
    fraction = position - lower
    return ordered[lower] + (ordered[min(lower + 1, len(ordered) - 1)] - ordered[lower]) * fraction


def packet_metrics(row):
    data = {}
    invalid = row.get('failure') in ('udp.transport', 'udp.exit')
    for field, loss in (('coldUdpMs', 'coldLossPct'), ('udpMs', 'lossPct')):
        times = row.get(field)
        if not times:
            continue
        if invalid and field == 'udpMs':
            continue
        arrived = [n for n in times if n >= 0]
        data[loss] = [100 * (len(times) - len(arrived)) / len(times)]
        if arrived:
            data[field] = arrived
        if len(arrived) > 1:
            jitter = 'coldJitterMs' if field == 'coldUdpMs' else 'jitterMs'
            data[jitter] = [mean(abs(a - b) for a, b in zip(arrived, arrived[1:]))]
    return data


def route_outcomes(row):
    failed, _, detail = row.get('failure', '').partition('.')
    if failed == 'peer':
        failed = {'dns': 'magicDNS', 'aaaa': 'magicDNSv6'}.get(detail)
    for key in ('exit', 'ipv6Exit', 'lanExit', 'systemDNS', 'magicDNS', 'magicDNSv6', 'routeClaimed',
                'tcpIPv4', 'tcpIPv6', 'tcpName', 'subnet', 'lan', 'pathBeforeTraffic', 'meshPath'):
        if key in row:
            value = row[key]
            yield key, ('ok' if value else 'failed') if isinstance(value, bool) else value
        elif key == failed:
            yield key, detail or 'failed'


def metrics(row):
    fields = ['download1Mbps', 'download4Mbps', 'upload1Mbps', 'upload4Mbps', 'readyMs',
              'startMs', 'recoveryMs', 'batteryPctPerHour', 'udpReadyMs', 'coldLost', 'udpFirstMs',
              'tcpIPv4Ms', 'tcpIPv6Ms', 'tcpNameMs', 'initialPingUs', 'pingUs', 'joinMs', 'firstDemandMs']
    if row['platform'] == 'simulator':
        fields += ['peakBytes', 'finalBytes', 'cpuMs', 'wakeups', 'memoryPressureEvents']
    data = {key: [row[key]] for key in fields if key in row}
    if row.get('phase') == 'resume':
        for mode in ('engineStart', 'idle', 'paced', 'burst'):
            for field, value in row.get(mode, {}).items():
                data[f'{mode}.{field}'] = [value]
    for s in row.get('samples', []):
        if s['status'] == 'ok' and s['kind'].startswith(('download', 'upload')):
            transfer = s['totalMs'] - s.get('resolveMs', 0) - s.get('connectMs', 0) - s.get('tlsMs', 0)
            data.setdefault(s['kind'] + '.transferMs', []).append(transfer)
        if s['status'] == 'ok' and s['kind'] in ('fresh', 'reused', 'loaded'):
            for field in ('resolveMs', 'connectMs', 'tlsMs', 'firstMs', 'totalMs'):
                if field in s:
                    data.setdefault(f'{s["kind"]}.{field}', []).append(s[field])
    data.update(packet_metrics(row))
    return data


def mismatched(a, b):
    if 'failure' in a or 'failure' in b:
        return 'failedTrial'
    if a.get('thermal') != a.get('thermalEnd') or b.get('thermal') != b.get('thermalEnd'):
        return 'thermalChange'
    for key in ('platform', 'network', 'os', 'arch', 'transport', 'quick', 'thermal', 'lowPower',
                'conditions', 'meshPath', 'radio', 'signal', 'brightness', 'protocol', 'dnsPolicy'):
        if a.get(key) != b.get(key):
            return key
    return None


def compare(rows):
    groups = defaultdict(list)
    candidates = []
    simulator = rows[0]['platform'] == 'simulator'
    first, second = ('concord', 'mihomo') if simulator else ('FlClash', 'Clash Mi')
    for row in rows:
        if 'failure' not in row:
            failed = next((s for s in row.get('samples', []) if s['status'] != 'ok'), None)
            if failed:
                row = dict(row, failure=failed['kind'] + '.' + failed['status'])
        groups[row['client']].append(row)
        if row['client'] in (first, second):
            candidates.append(row)
    aggregate = {}
    for client, runs in groups.items():
        data, failures = defaultdict(list), Counter()
        routes = defaultdict(Counter)
        attempts = timeouts = 0
        for run in runs:
            if 'failure' in run:
                failures[run['failure']] += 1
            request_timeouts = 0
            for s in run.get('samples', []):
                attempts += 1
                if s['status'] != 'ok':
                    failures['request.' + s['status']] += 1
                request_timeouts += s['status'] == 'timeout'
            timeouts += request_timeouts or int('timeout' in run.get('failure', ''))
            for key, outcome in route_outcomes(run):
                routes[key][outcome] += 1
            observed = packet_metrics(run) if 'failure' in run else metrics(run)
            for key, values in observed.items():
                data[key].extend(values)
        aggregate[client] = dict(trials=len(runs), failedTrials=sum('failure' in r for r in runs),
                                 requests=attempts, failures=dict(failures),
                                 timeouts=timeouts, routes=dict(routes),
                                 metrics={k: dict(p50=median(v), p95=percentile(v, .95)) for k, v in data.items()})
    if 'phase' in rows[0]:
        return dict(clients=aggregate)
    paired, excluded = defaultdict(list), []
    for start in range(0, len(candidates), 2):
        pair = candidates[start:start + 2]
        if len(pair) != 2 or pair[0]['client'] == pair[1]['client']:
            excluded.append(dict(pair=start // 2, reason='incomplete'))
            continue
        a, b = pair if pair[0]['client'] == first else pair[::-1]
        reason = mismatched(a, b)
        if reason:
            excluded.append(dict(pair=start // 2, reason=reason))
            continue
        left, right = metrics(a), metrics(b)
        for key in sorted(left.keys() & right.keys()):
            paired[key].append(median(left[key]) - median(right[key]))
    return dict(clients=aggregate, difference=f'{first} minus {second}', excluded=excluded,
                paired={k: dict(n=len(v), median=median(v), iqr=percentile(v, .75) - percentile(v, .25))
                        for k, v in paired.items()})


def summary(rows):
    groups = defaultdict(list)
    for row in rows:
        if 'phase' in row:
            row = dict(row, platform='simulator', network='lab' if row.get('loopbackLab') else 'mesh',
                       client='concord', mode=row['phase'])
        key = '/'.join([row['platform'], row['network'], row.get('mode', 'throughput')])
        groups[key].append(row)
    return {key: compare(group) for key, group in groups.items()}
