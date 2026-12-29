#!/usr/bin/env bash
set -euo pipefail
cd -P "$(dirname "$0")/.."

mode=${1:-development}
platform=iphoneos
case "$mode" in
  simulator | simulator-test) platform=iphonesimulator ;;
  unsigned) ;;
  development)
    for setting in APP_BUNDLE_ID APP_TEAM; do
      if ! grep -Eq "^$setting[[:space:]]*=[[:space:]]*[[:alnum:]]" ios/Config/Local.xcconfig 2>/dev/null; then
        echo "Set $setting in ios/Config/Local.xcconfig before signing." >&2
        exit 1
      fi
    done ;;
  *) echo "usage: $0 [development|unsigned|simulator|simulator-test DEVICE]" >&2; exit 64 ;;
esac
if [[ $mode == simulator-test ]]; then
  device=${2:?Pass the UDID of a booted iOS simulator.}
  xcrun simctl list devices booted -j | python3 -c '
import json, sys
if not any(d["udid"] == sys.argv[1] for runtime, devices in json.load(sys.stdin)["devices"].items()
           if ".iOS-" in runtime for d in devices):
    sys.exit("No booted iOS simulator with that UDID")' "$device"
fi

flutter pub get
bundle=concord/assets/ca-certificates.crt
restore() {
  if [[ -n ${stage:-} ]]; then rm -rf "$stage"; fi
  if [[ $release_roots == 1 ]]; then : > "$bundle"; fi
}
stage=
release_roots=0
if [[ -f $bundle && ! -s $bundle ]]; then release_roots=1; fi
trap restore EXIT
tool/build_ios_core.sh "$platform"
case "$mode" in
  simulator)
    flutter build ios --debug --simulator --no-pub --dart-define=DEVELOPER=true
    exit ;;
  simulator-test)
    frameworks=$PWD/build/concord/iphonesimulator
    sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
    target=arm64-apple-ios16.0-simulator
    swift=(xcrun --sdk iphonesimulator swiftc -parse-as-library -swift-version 5 -warnings-as-errors
      -target "$target" -sdk "$sdk" -import-objc-header ios/Shared/Concord.h ios/Shared/{TunnelPlan,Routes}.swift)
    xcrun --sdk iphonesimulator clang -target "$target" -isysroot "$sdk" -c ios/Shared/System.c -o "$frameworks/System.o"
    "${swift[@]}" ios/Shared/{Shared,TunnelController}.swift ios/PacketTunnel/{Uplink,Tailnet,IPCProtocol}.swift \
      ios/Host/HostNetwork.swift test/ios/TunnelTests.swift "$frameworks/System.o" -lresolv -o "$frameworks/TunnelTests"
    xcrun simctl spawn "$device" "$frameworks/TunnelTests"
    "${swift[@]}" -F "$frameworks" -framework ConcordCore -Xlinker -rpath -Xlinker "$frameworks" \
      ios/PacketTunnel/{CoreListener,CoreSession,IPCProtocol}.swift test/ios/SimulatorTunnel.swift \
      -o "$frameworks/SimulatorTunnel"
    dart test/ios/run_tunnel.dart "$device" "$frameworks/SimulatorTunnel"
    flutter test --no-pub -d "$device" --dart-define=DEVELOPER=true integration_test/ios_profile_test.dart
    exit ;;
esac

version=$(sed -n 's/^version: *\([^+]*\).*/\1/p' pubspec.yaml)
mkdir -p dist
flags=(--release --no-pub --split-debug-info=build/ios/symbols "--dart-define=APP_ENV=${APP_ENV:-pre}")
if [[ $mode == unsigned ]]; then
  flutter build ios --no-codesign "${flags[@]}"
  stage=$(mktemp -d "$PWD/build/ios/payload.XXXXXX")
  mkdir "$stage/Payload"
  ditto build/ios/iphoneos/Runner.app "$stage/Payload/Runner.app"
  out=dist/FlClash-$version-ios-arm64-unsigned.ipa
  (cd "$stage" && ditto -c -k --keepParent Payload unsigned.ipa)
  mv "$stage/unsigned.ipa" "$out"
else
  flutter build ipa --export-method development "${flags[@]}"
  packages=(build/ios/ipa/*.ipa)
  if [[ ${#packages[@]} != 1 || ! -s ${packages[0]} ]]; then
    echo 'Expected one development IPA under build/ios/ipa.' >&2
    exit 1
  fi
  out=dist/FlClash-$version-ios-arm64.ipa
  cp "${packages[0]}" "$out"
fi
echo "$out"
