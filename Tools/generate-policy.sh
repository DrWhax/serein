#!/bin/sh
# Generate ordinary Swift from the checked finite decisions, or compare it
# byte for byte. The app and Swift package build need no Lean installation.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/Packages/SignalCore/Sources/PolicyCore/VerifiedPolicy.generated.swift"
cd "$root/Verification/System"
if ! command -v lake >/dev/null 2>&1 && [ -f "$HOME/.elan/env" ]; then . "$HOME/.elan/env"; fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
case "${1:-}" in
  --check|--write) lake build oracle > "$tmp/build" 2>&1 || { tail -60 "$tmp/build" >&2; exit 1; } ;;
  --check-built) ;;
  *) echo 'usage: Tools/generate-policy.sh --check | --write' >&2; exit 2 ;;
esac
./.lake/build/bin/oracle swift-policy > "$tmp/source"
grep -q '^public enum VerifiedPolicy {' "$tmp/source"
states="$root/Packages/SignalCore/Sources/SignalCore/Messaging/Transitions.generated.swift"
./.lake/build/bin/oracle swift-transitions > "$tmp/states"
grep -q '^public enum Transitions {' "$tmp/states"
if [ "$1" = --write ]; then
    mkdir -p "$(dirname "$out")"
    cp "$tmp/source" "$out"
    cp "$tmp/states" "$states"
else
    diff -u "$states" "$tmp/states" || { echo "Regenerate and review Swift transitions." >&2; exit 1; }
    diff -u "$out" "$tmp/source" || { echo "Run Tools/generate-policy.sh --write and review the Swift diff." >&2; exit 1; }
fi
