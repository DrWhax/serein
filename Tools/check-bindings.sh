#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
host=$(dirname "$(xcrun --find swiftc)")/../lib/swift/host
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -I "$host" -L "$host" -Xlinker -rpath -Xlinker "$host" Tools/PolicyBindings.swift -o "$tmp/parse"
"$tmp/parse" > "$tmp/actual"
if [ "${1:-}" = --print ]; then cat "$tmp/actual"; exit 0; fi
diff -u Verification/System/bindings.txt "$tmp/actual"
echo "Checked $(grep -c '^[^ ]' "$tmp/actual") Swift policy call sites"
