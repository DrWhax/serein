#!/bin/sh
# Run after building the patched FFI and mock server. Use the same release
# steps on a local bump and in CI. Never change the pin or the test vectors.
set -eu
cd "$(dirname "$0")/.."
pin=$(git rev-parse :vendor/libsignal)
actual=$(git -C vendor/libsignal rev-parse HEAD)
desktop=$(python3 -I -c 'import json; print(json.load(open("Packages/SignalCore/Tests/SignalCoreTests/Resources/Crypto/upstream-vectors.json"))["desktopCommit"])')
[ "$actual" = "$pin" ] || { echo "libsignal checkout differs from the staged gitlink" >&2; exit 1; }
[ "$(git -C Signal-Desktop rev-parse HEAD)" = "$desktop" ] || { echo "Desktop checkout differs from the vector revision" >&2; exit 1; }
echo "libsignal $pin, Desktop $desktop"
unset SKIP_SWIFT UPDATE_EXPECTED
Tools/qa.sh lean:identity lean:group lean:resend lean:send lean:crypto vectors
log=.build/qa/upstream-vector-tests.log
swift test --package-path Packages/SignalCore --filter UpstreamVectorTests > "$log" 2>&1 ||
    { tail -30 "$log" >&2; exit 1; }
for name in safetyNumbers hashesAndKDF attachmentsV2 provisioningEnvelopes; do
    grep -Fq "$name() passed" "$log" || { echo "$name did not pass" >&2; exit 1; }
done
grep 'Test run with' "$log"
