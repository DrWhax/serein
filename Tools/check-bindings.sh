#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
host=$(dirname "$(xcrun --find swiftc)")/../lib/swift/host
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -I "$host" -L "$host" -Xlinker -rpath -Xlinker "$host" Tools/PolicyBindings.swift -o "$tmp/parse"
if [ "${1:-}" = --handoffs ]; then "$tmp/parse" --handoffs; exit 0; fi
"$tmp/parse" > "$tmp/actual"
if [ "${1:-}" = --print ]; then cat "$tmp/actual"; exit 0; fi
diff -u Verification/System/bindings.txt "$tmp/actual"
"$tmp/parse" --handoffs > "$tmp/handoffs"
diff -u Verification/System/handoffs.txt "$tmp/handoffs"
echo "Checked $(grep -c '^[^ ]' "$tmp/handoffs") Swift handoff call sites"
echo "Checked $(grep -c '^[^ ]' "$tmp/actual") Swift policy call sites"
