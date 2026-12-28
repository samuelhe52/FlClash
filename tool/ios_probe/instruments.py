import argparse
import os
from pathlib import Path
import re
import subprocess
import sys


def main():
    parser = argparse.ArgumentParser(description='Private iPhone Instruments trace. Attach to the installed VPN extension PID, '
                                     'not Phone. Power Profiler covers the entire phone; never merge it with battery runs.')
    parser.add_argument('--device', required=True, help='physical iPhone UDID; host and simulator are not accepted')
    parser.add_argument('--template', choices=['Power Profiler', 'Time Profiler', 'Allocations'], required=True)
    parser.add_argument('--extension-pid', type=int, help='required for process-specific captures')
    parser.add_argument('--seconds', type=int, default=90)
    parser.add_argument('--out', type=Path, required=True, help='new private directory outside the checkout')
    args = parser.parse_args()
    if not re.fullmatch('[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}|[0-9A-Fa-f]{40}', args.device):
        parser.error('expected physical iPhone UDID')
    if not 1 <= args.seconds <= 1800:
        parser.error('duration must be 1 to 1800 s')
    if Path(__file__).resolve().parents[2] in args.out.resolve().parents:
        parser.error('keep trace outside the repository')
    target = ['--all-processes']
    if args.template != 'Power Profiler':
        if not args.extension_pid or args.extension_pid <= 0:
            parser.error('set --extension-pid to the running extension PID')
        target = ['--attach', str(args.extension_pid)]
    args.out.mkdir(mode=0o700)
    trace = args.out / 'device.trace'
    run = subprocess.run(['xcrun', 'xctrace', 'record', '--device', args.device, '--template', args.template,
                          '--time-limit', f'{args.seconds}s', '--output', trace, *target], capture_output=True)
    if run.returncode != 0 or not trace.exists():
        sys.exit('Trace unavailable. Check pairing, device version, template availability and attach permission.')
    print('Private trace captured; check the recorded device and process before comparing.')


if __name__ == '__main__':
    os.umask(0o077)
    main()
