#!/bin/sh
# Verifies the media-revocation model (Verification/Media) and its conformance with production
# (SignalCore's MediaAvailability, the app's applyMediaAvailability), in one go:
#   1. no `sorry`, `admit`, axioms or other escape hatches in the Lean sources;
#   2. `lake build`: the kernel checks every proof;
#   3. the audit: property definitions, a hash of every definition the theorem statements depend
#      on (transitively), and the theorem statements must equal audit-expected.txt, and every
#      theorem may depend only on propext, Classical.choice and Quot.sound;
#   4. the explorer's verdict per property (fixed seed) must equal explore-expected.txt;
#   5. Swift: MediaAvailability.permits / fetch on random states of a real database, and the
#      session's applyMediaAvailability on random viewers, against the Lean oracle
#      (SEREIN_MEDIA_CASES, default 3000 each), the export's re-check after the save panel,
#      incoming lifetimes, view-once drafts, sender cleanup and real deletion tests.
#
#   Tools/verify-media.sh                    everything
#   SKIP_SWIFT=1 Tools/verify-media.sh       only the Lean side
#   UPDATE_EXPECTED=1 Tools/verify-media.sh  rewrite the expected files (review the diff!)
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
dir="$root/Verification/Media"
cd "$dir"

if ! command -v lake >/dev/null 2>&1 && [ -f "$HOME/.elan/env" ]; then . "$HOME/.elan/env"; fi
command -v lake >/dev/null 2>&1 || { echo "error: Lean is not installed (brew install elan-init)" >&2; exit 1; }
echo "toolchain: $(cat lean-toolchain)"

echo "== 1. escape hatches"
if grep -rnE '\b(sorry|admit|native_decide|implemented_by|extern|unsafe|axiom)\b|skipKernelTC|ofReduceBool|debug\.' \
     --include='*.lean' Media Main.lean Media.lean Audit.lean; then
  echo "error: forbidden construct (above)" >&2; exit 1
fi
echo "none"

echo "== 2. lake build (the kernel checks every proof)"
if ! lake build > /dev/null 2>&1; then lake build; exit 1; fi
echo "ok"

echo "== 3. audit: definitions, statements, axioms"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'rm -rf "$tmp"; exit 130' INT TERM
if ! lake env lean Audit.lean > "$tmp/audit" 2>&1; then cat "$tmp/audit" >&2; exit 1; fi
if [ "${UPDATE_EXPECTED:-}" = 1 ]; then cp "$tmp/audit" audit-expected.txt; fi
if ! diff -u audit-expected.txt "$tmp/audit"; then
  echo "error: definitions or theorem statements changed (review, then UPDATE_EXPECTED=1)" >&2; exit 1
fi
total=$(grep -c ' depends on axioms: ' "$tmp/audit")
bad=$(grep ' depends on axioms: ' "$tmp/audit" | sed 's/.* depends on axioms: \[\(.*\)\]$/\1/' | tr ',' '\n' | tr -d ' ' \
      | grep -vxE '(propext|Classical\.choice|Quot\.sound)?' || true)
if [ -n "$bad" ] || [ "$total" -eq 0 ]; then
  echo "error: unexpected axioms:" >&2; echo "$bad" >&2; exit 1
fi
echo "$total theorems; axioms used: propext, Classical.choice, Quot.sound; $(grep -m1 ' definitions$' "$tmp/audit") in the audited closure"

echo "== 4. explorer verdicts (40000 random sessions of 50 events, seed 2026)"
./.lake/build/bin/oracle explore 2026 40000 50 > "$tmp/explore-raw"
grep -E '^(OK|FAIL)' "$tmp/explore-raw" | sed -E 's/^(OK|FAIL) ([A-Za-z0-9-]+).*/\2 \1/' > "$tmp/explore"
if [ "${UPDATE_EXPECTED:-}" = 1 ]; then cp "$tmp/explore" explore-expected.txt; fi
if ! diff -u explore-expected.txt "$tmp/explore"; then
  echo "error: a property's verdict changed (review, then UPDATE_EXPECTED=1)" >&2; exit 1
fi
echo "$(grep -c ' OK$' explore-expected.txt) hold, $(grep -c ' FAIL$' explore-expected.txt) falsified"

if [ "${SKIP_SWIFT:-}" = 1 ]; then echo "== 5. Swift: skipped"; exit 0; fi
oracle="$dir/.lake/build/bin/oracle"

# swift_tests <package dir> <filter> <output> [cases]
swift_tests() {
  (cd "$root/$1" && SEREIN_MEDIA_ORACLE="$oracle" SEREIN_MEDIA_CASES="${4:-${SEREIN_MEDIA_CASES:-3000}}" swift test --filter "$2") > "$3" 2>&1
}
echo "== 5. Swift: media decisions, lifetimes, view-once sends and viewer revocation"
status=0
swift_tests Packages/SignalCore 'MediaAvailabilityConformanceTests|MediaLifetimeConformanceTests|ViewOnceSenderConformanceTests|DisappearingMessageDeletionTests|ViewOnceSendTests|viewOnceAndDeleteForMe|disappearingMessages' "$tmp/core" || status=$?
if [ "$status" -ne 0 ]; then tail -80 "$tmp/core" >&2; exit "$status"; fi
for test in storedLifetimes competingOpens outgoingDrafts senderCopyRetention viewOnceAndDeleteForMe aViewOncePhotoIsSentAndOurCopyErased expiredMessageIsGoneFromTheDatabaseAndDisk; do
  if ! grep -Fq "$test() passed" "$tmp/core"; then
    echo "error: $test media test did not pass" >&2
    exit 1
  fi
done
grep -E 'Test run|passed after|failed after|disagree|model ' "$tmp/core" | tail -35
swift_tests App/SignalSafe 'MediaApplyConformanceTests|ComposerViewOnceTests' "$tmp/app" || status=$?
grep -E 'Test run|passed after|failed after|disagree|model ' "$tmp/app" | tail -10
[ "$status" -eq 0 ] || exit "$status"

swift_tests Packages/SignalUI 'PlaybackCancellationTests|AudioPlaybackEngineTests|VideoPlaybackEngineTests' "$tmp/playback" || { cat "$tmp/playback"; exit 1; }
