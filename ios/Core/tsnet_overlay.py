import json
import sys
from pathlib import Path


# tsnet has no OS resolver to read or reconfigure. Refusing its MagicDNS config
# also prevents the signed-in node from publishing accepted subnet routes
# (docs-ai 004).
work = Path(sys.argv[1]).resolve()
manager = Path('concord/vendor/tailscale/net/dns/manager.go').resolve()
source = manager.read_text()
condition = 'canScopeWithoutBase := !isSandboxedApple && (isNoopManager(m.os) || supportsSplitDNS) ||'
if source.count(condition) != 1:
    sys.exit(f'{manager}: review iOS userspace DNS handling against this version of Tailscale')
patched = work / 'manager.go'
patched.write_text(source.replace(condition, condition + '\n\t\t\tisIOS && isNoopManager(m.os) ||'))
module = Path('concord/crates/tsnet/go').resolve()
inputs = Path(__file__).resolve().parent
replace = {str(manager): str(patched)}
for name in ('tailnet_login.go', 'tailnet_test.go'):
    if (module / name).exists():
        sys.exit(f'{module / name} conflicts with the iOS overlay')
    replace[str(module / name)] = str(inputs / name)
(work / 'overlay.json').write_text(json.dumps({'Replace': replace}))
