#!/bin/sh
# Verifies the calling boundary (Verification/CallBoundary): what SignalCalling.xpc, the process
# that runs the Swift calling engine and reads what remote peers send, can make the app do, and how the app's
# endpoint in it is lost and replaced; and their conformance with production RingRTC and
# RemoteCallEndpoint (Packages/SignalRingRTC), in one go:
#   1. no `sorry`, `admit`, axioms or other escape hatches in the Lean sources;
#   2. `lake build`: the kernel checks every proof;
#   3. the audit: the definitions, a hash of every definition the theorem statements depend on
#      (transitively), and the theorem statements must equal audit-expected.txt, and every
#      theorem may depend only on propext, Classical.choice and Quot.sound;
#   4. the explorer's verdict per property (fixed seed) must equal explore-expected.txt;
#   5. Swift: production RingRTC over production RemoteCallEndpoint against a hostile in-process
#      calling service (made-up events of every kind, the ids it chooses, lost endpoints), every
#      event against the Lean oracle (SEREIN_CALLBOUNDARY_CASES runs of 25 events, default 200).
#   6. Call-link admission schedules using real SignalCore and libsignal endorsements.
#
#   Tools/verify-callboundary.sh                    everything
#   SKIP_SWIFT=1 Tools/verify-callboundary.sh       only the Lean side
#   UPDATE_EXPECTED=1 Tools/verify-callboundary.sh  rewrite the expected files (review the diff!)
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
dir="$root/Verification/CallBoundary"
cd "$dir"

if ! command -v lake >/dev/null 2>&1 && [ -f "$HOME/.elan/env" ]; then . "$HOME/.elan/env"; fi
command -v lake >/dev/null 2>&1 || { echo "error: Lean is not installed (brew install elan-init)" >&2; exit 1; }
echo "toolchain: $(cat lean-toolchain)"

echo "== 1. escape hatches"
if grep -rnE '\b(sorry|admit|native_decide|implemented_by|extern|unsafe|axiom)\b|skipKernelTC|ofReduceBool|debug\.' \
     --include='*.lean' CallBoundary Main.lean CallBoundary.lean Audit.lean; then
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

echo "== 4. explorer verdicts (40000 random runs of 60 events, seed 2026)"
./.lake/build/bin/oracle explore 2026 40000 60 > "$tmp/explore-raw"
grep -E ' (OK|FAIL)$' "$tmp/explore-raw" > "$tmp/explore"
if [ "${UPDATE_EXPECTED:-}" = 1 ]; then cp "$tmp/explore" explore-expected.txt; fi
if ! diff -u explore-expected.txt "$tmp/explore"; then
  echo "error: a property's verdict changed (review, then UPDATE_EXPECTED=1)" >&2; exit 1
fi
echo "$(grep -c ' OK$' explore-expected.txt) hold, $(grep -c ' FAIL$' explore-expected.txt) falsified"

if [ "${SKIP_SWIFT:-}" = 1 ]; then echo "== 5. Swift: skipped"; exit 0; fi
oracle="$dir/.lake/build/bin/oracle"
cd "$root/Packages/SignalRingRTC"

echo "== 5. Swift: runs against the oracle"
status=0
SEREIN_CALLBOUNDARY_ORACLE="$oracle" SEREIN_CALLBOUNDARY_CASES="${SEREIN_CALLBOUNDARY_CASES:-200}" \
  swift test --filter 'GroupHTTPConformanceTests|CallBoundaryConformanceTests|CallSessionConformanceTests|CallLinkSignalingTests/roomAndCurrentAudienceBindGroupedMessagesAndFallback' > "$tmp/swift" 2>&1 || status=$?
grep -E 'Test run|passed after|failed after|disagree|production |model |outputs seen' "$tmp/swift" | tail -40
[ "$status" -eq 0 ] || exit "$status"
for test in callbackOrigins pollIDExhaustion roomPollLifecycle pollCapacity randomRuns roomAndCurrentAudienceBindGroupedMessagesAndFallback captureConsent rotationSchedules replacementRevokesReceiver; do
  grep -Fq "$test() passed" "$tmp/swift" || { echo "missing boundary test: $test" >&2; exit 1; }
done

echo "== 6. Swift: SFU admission, live roster and verified audiences"
SEREIN_CALLBOUNDARY_ORACLE="$oracle" swift test --package-path "$root/Packages/SignalCore" \
  --filter 'SFUAdmissionConformanceTests|CallLinkEndorsementTests/serverVerifiesOnlyExactAudienceAcrossIncrementalIssuance' \
  > "$tmp/admission" 2>&1 || { tail -60 "$tmp/admission" >&2; exit 1; }
for test in joinedDeviceConfirmation admissionSchedules serverVerifiesOnlyExactAudienceAcrossIncrementalIssuance rosterAgreement rosterRetirement rosterInputValidation profileWithdrawalWhileChecking independentRosterHTTPS conflictingSnapshots authenticatedParticipation; do
  grep -Fq "$test() passed" "$tmp/admission" || { echo "missing admission test: $test" >&2; exit 1; }
done
grep -E 'SFU admission:|Test run|passed after' "$tmp/admission"
