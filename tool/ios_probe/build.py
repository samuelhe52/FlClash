import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
OUT = ROOT / 'build/ios_probe'
LIB = ROOT / 'build/concord/iphonesimulator'
SIM = ['xcrun', '--sdk', 'iphonesimulator']
TARGET = ['-target', 'arm64-apple-ios17.0-simulator']
MIHOMO = ('github.com/metacubex/mihomo', 'v1.19.36', 'h1:5HTrhw5wjyQJP2QHD/e2lM1KfPJjlOnXpr3sbbjLDxU=')
PEER = ('tailscale.com', 'v1.106.3', 'h1:Ydzx8TPZvA/par1YoVDXDYYvmjb+zHCwDgYcX4Dt0M8=')


def go_adapter(name, pin, *flags, **env):
    mod, version, digest = pin
    work = OUT / name
    work.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, GOWORK='off', GOTOOLCHAIN='local', **env)
    info = json.loads(subprocess.check_output(['go', 'mod', 'download', '-json', f'{mod}@{version}'],
                                              cwd=work, env=env))
    if info['Sum'] != digest:
        raise RuntimeError('module checksum mismatch')
    source = Path(info['Dir'])
    manifest = (source / 'go.mod').read_text().replace(f'module {mod}', 'module flclash/probe', 1)
    (work / 'go.mod').write_text(f'{manifest}\nrequire {mod} {version}\n')
    (work / 'go.sum').write_text((source / 'go.sum').read_text() + f'\n{mod} {version} {digest}\n'
                                 f'{mod} {version}/go.mod {info["GoModSum"]}\n')
    subprocess.run(['go', 'build', '-trimpath', '-mod=mod', '-buildvcs=false', '-ldflags=-s -w -buildid=',
                    *flags, HERE / f'{name}.go'], env=env, cwd=work, check=True)


def peer_binary():
    path = OUT / 'echo'
    go_adapter('Peer', PEER, '-tags=ts_omit_logtail,ts_omit_webbrowser', '-o', path)
    return path


def identifier(kind):
    return 'org.flclash.isolatedprobe.' + kind


def build(kind):
    app = OUT / f'{kind}.app'
    if app.exists():
        shutil.rmtree(app)
    app.mkdir(parents=True)
    with (app / 'Info.plist').open('wb') as f:
        plistlib.dump(dict(CFBundleExecutable='Probe', CFBundleIdentifier=identifier(kind),
                           CFBundleName='Probe', CFBundlePackageType='APPL', CFBundleVersion='1',
                           CFBundleShortVersionString='1', MinimumOSVersion='17.0',
                           CFBundleSupportedPlatforms=['iPhoneSimulator'], LSRequiresIPhoneOS=True,
                           UIDeviceFamily=[1, 2], UILaunchScreen={},
                           NSLocalNetworkUsageDescription='Reach the approved test server.'), f)
    app_src = HERE / 'App'
    obj = OUT / 'Native.o'
    subprocess.run([*SIM, 'clang', *TARGET, '-O2', '-Wno-deprecated-declarations', '-c', app_src / 'Native.c',
                    '-o', obj], check=True)
    flags = []
    if kind == 'concord':
        for name in ('ConcordCore.framework', 'ConcordTsnet.framework'):
            dest = app / 'Frameworks' / name
            shutil.copytree(LIB / name, dest)
            subprocess.run(['codesign', '-fs', '-', dest], check=True)
        for name in ('GEOIP.metadb', 'GEOSITE.dat'):
            shutil.copyfile(ROOT / 'assets/data' / name, app / name)
        flags = ['-I', ROOT / 'ios/Shared', '-F', LIB, '-framework', 'ConcordCore',
                 '-Xlinker', '-rpath', '-Xlinker', '@executable_path/Frameworks']
    elif kind == 'mihomo':
        archive = OUT / 'Mihomo.a'
        go_adapter('Mihomo', MIHOMO, '-buildmode=c-archive', '-tags=with_gvisor', '-o', archive,
                   GOOS='ios', GOARCH='arm64', CGO_ENABLED='1', CC=' '.join([*SIM, 'clang', *TARGET]))
        flags = [archive, '-lresolv', '-framework', 'SystemConfiguration']
    define = '-DPROBE_' + kind.upper()
    subprocess.run([*SIM, 'swiftc', *TARGET, '-sdk', subprocess.check_output([*SIM, '--show-sdk-path'], text=True).strip(),
                    '-O', '-swift-version', '5', '-parse-as-library', define, '-Xcc', define,
                    '-import-objc-header', app_src / 'Native.h', *app_src.glob('*.swift'), obj,
                    *flags, '-framework', 'Security', '-o', app / 'Probe'], check=True)
    subprocess.run(['codesign', '-fs', '-', app], check=True)
