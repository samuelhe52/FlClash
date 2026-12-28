#!/usr/bin/env bash
set -euo pipefail
cd -P "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
python3 ios/Core/tsnet_overlay.py "$work"
cd concord/crates/tsnet/go
export GOTOOLCHAIN GOWORK=off
GOTOOLCHAIN=$(sed -n 's/^toolchain //p' go.mod)
"${GO:-go}" test -mod=readonly -overlay "$work/overlay.json" -tags "ctstest $(tr '\n' ' ' < omit-tags.txt)" \
  -run '^TestFlClash' -count=1 "$@" .
