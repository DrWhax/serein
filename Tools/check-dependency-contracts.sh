#!/bin/sh
# Run after building both pinned FFIs. The native RingRTC reference is test-only.
set -eu
cd "$(dirname "$0")/.."
pins() {
    for dep in libsignal ringrtc; do
        pin=$(git rev-parse ":vendor/$dep") || return 1
        [ -e "vendor/$dep/.git" ] && [ "$(git -C "vendor/$dep" rev-parse HEAD)" = "$pin" ] ||
            { echo "$dep checkout differs from the staged gitlink" >&2; return 1; }
        printf '%s %s\n' "$dep" "$pin"
    done
}
before=$(pins)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
check() {
    names=$1
    shift
    "$@" > "$tmp/log" 2>&1 || { tail -40 "$tmp/log" >&2; exit 1; }
    for name in $names; do
        grep -F "$name() passed" "$tmp/log" || { echo "$name did not pass" >&2; exit 1; }
    done
    grep 'Test run with' "$tmp/log"
}
check 'safetyNumbers hashesAndKDF attachmentsV2 provisioningEnvelopes' \
    swift test --package-path Packages/SignalCore --filter UpstreamVectorTests
check 'endpointLifecycle agreesWithNativeEntropyCoderAndDecoder nativeRecoversMissingSwiftVideoFragmentWithULPFEC' \
    swift test --package-path Packages/SignalRingRTC -c release --enable-testable-imports \
    --filter 'NativeTests/endpointLifecycle|DREDWireTests/agreesWithNativeEntropyCoderAndDecoder|NativeICEInteropTests/nativeRecoversMissingSwiftVideoFragmentWithULPFEC'
after=$(pins)
[ "$before" = "$after" ] || { echo "Dependency pins changed during testing" >&2; exit 1; }
printf '%s\n' "$after"
