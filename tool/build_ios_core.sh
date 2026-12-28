#!/usr/bin/env bash
set -euo pipefail
cd -P "$(dirname "$0")/.."
export PATH="$PATH:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin"
export IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET:-16.0}
platform=${1:-${PLATFORM_NAME:-iphoneos}}
triple=arm64-apple-ios$IPHONEOS_DEPLOYMENT_TARGET
case $platform in
  iphoneos) target=aarch64-apple-ios ;;
  iphonesimulator) target=aarch64-apple-ios-sim; triple+=-simulator ;;
  *) echo "usage: $0 [iphoneos|iphonesimulator]" >&2; exit 64 ;;
esac
sdk=$(xcrun --sdk "$platform" --show-sdk-path)
out=$PWD/build/concord/$platform
mkdir -p "$out"
work=$(mktemp -d "$out/.build.XXXXXX")
trap 'rm -rf "$work"' EXIT

# Cargo embeds this file and Flutter packages the same roots for Dart.
pin() { sed -n "s/^ *$1: *//p" .github/workflows/build.yaml | head -n 1; }
bundle=concord/assets/ca-certificates.crt
sha=$(pin CA_BUNDLE_SHA256)
if [[ -s $bundle ]]; then
  echo "$sha  $bundle" | shasum -a 256 -c -
else
  curl -fsSL --retry 3 -o "$work/roots" "https://curl.se/ca/$(pin CA_BUNDLE)"
  echo "$sha  $work/roots" | shasum -a 256 -c -
  mv "$work/roots" "$bundle"
fi

export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-$PWD/concord/target}
[[ $CARGO_TARGET_DIR = /* ]] || CARGO_TARGET_DIR=$PWD/concord/$CARGO_TARGET_DIR
(
  export CONCORD_PRODUCT_NAME=FlClash
  export CARGO_PROFILE_RELEASE_DEBUG=line-tables-only CARGO_PROFILE_RELEASE_STRIP=none
  rust_flags=()
  c_flags=()
  for map in "$HOME=~" "$PWD=." "$CARGO_TARGET_DIR=/target" "${CARGO_HOME:-$HOME/.cargo}=/cargo"; do
    rust_flags+=("--remap-path-prefix=$map")
    c_flags+=("-ffile-prefix-map=$map")
  done
  export CARGO_ENCODED_RUSTFLAGS
  CARGO_ENCODED_RUSTFLAGS=$(IFS=$'\x1f'; echo "${rust_flags[*]}")
  export "CFLAGS_${target//-/_}=${c_flags[*]}" "CXXFLAGS_${target//-/_}=${c_flags[*]}"
  cd concord
  cargo build --locked --release --target "$target" -p concord-ios
)

framework() {
  local name=$1 archive=$2 symbols=$3
  shift 3
  local dir=$work/$name.framework
  mkdir "$dir"
  xcrun --sdk "$platform" clang -target "$triple" -isysroot "$sdk" -dynamiclib -fapplication-extension \
    -install_name "@rpath/$name.framework/$name" -Xlinker -force_load -Xlinker "$archive" \
    -Wl,-exported_symbol,"$symbols" -Wl,-dead_strip "$@" -o "$dir/$name"
  xcrun dsymutil "$dir/$name" -o "$dir.dSYM"
  xcrun strip -x "$dir/$name"
  sed -e "s/@NAME@/$name/g" -e "s/@MIN_OS@/$IPHONEOS_DEPLOYMENT_TARGET/g" ios/Core/Info.plist.in > "$dir/Info.plist"
}
framework ConcordCore "$CARGO_TARGET_DIR/$target/release/libconcord_ios.a" '_concord_*' \
  -Wl,-u,_concord_start,-u,_concord_open_callback,-u,_concord_adopt_fd \
  -framework Security -framework SystemConfiguration -lresolv -lc++

# Go has no iOS c-shared mode. Keep the archive's DWARF until the framework has its dSYM.
python3 ios/Core/tsnet_overlay.py "$work"
(
  cd concord/crates/tsnet/go
  go=${GO:-go}
  export GOTOOLCHAIN GOWORK=off
  GOTOOLCHAIN=$(sed -n 's/^toolchain //p' go.mod)
  [[ -n $GOTOOLCHAIN && $("$go" env GOVERSION) = "$GOTOOLCHAIN" ]] || {
    echo "ConcordTsnet requires the toolchain pinned in go.mod: $GOTOOLCHAIN" >&2; exit 1
  }
  export GOOS=ios GOARCH=arm64 CGO_ENABLED=1 SDKROOT="$sdk"
  export CC="xcrun --sdk $platform clang -target $triple"
  "$go" build -mod=readonly -buildmode=c-archive -trimpath -buildvcs=false -overlay "$work/overlay.json" \
    -tags "$(tr '\n' ' ' < omit-tags.txt)" -ldflags '-buildid=' -o "$work/tsnet.a" .
)
framework ConcordTsnet "$work/tsnet.a" '_cts_*' -Wl,-exported_symbol,_flc_login_tailnet \
  -Wl,-u,_cts_abi_version,-u,_flc_login_tailnet -framework CoreFoundation -framework Security -lresolv

for artifact in "$work"/*.framework{,.dSYM}; do
  rm -rf "$out/${artifact##*/}"
  mv "$artifact" "$out/"
done
echo "$out"
