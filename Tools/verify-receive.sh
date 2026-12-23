#!/bin/sh
# Verifies the model of incoming messages under changing permissions (Verification/Receive) and its
# conformance with SignalCore and the app notification formatter, in one go:
#   1. no `sorry`, `admit`, axioms or other escape hatches in the Lean sources;
#   2. `lake build`: the kernel checks every proof;
#   3. the audit: property definitions, a hash of every definition the theorem statements depend
#      on (transitively), and the theorem statements must equal audit-expected.txt, and every
#      theorem may depend only on propext, Classical.choice and Quot.sound;
#   4. the explorer's verdict per property (fixed seed) must equal explore-expected.txt;
#   5. Swift: MessageReceiver.dispatch's decisions (on a real database), and whole runs of the receive
#      pipeline with envelopes encrypted by libsignal while permissions change, against the Lean
#      oracle (SEREIN_RECEIVE_CASES decisions, default 3000, and a fifteenth as many runs), and the
#      permission changes the app makes (ReceivePermissionTests). Compare committed
#      effects in 1,536 dispatch cases and 224 delayed encrypted-envelope cases.
#   6. Swift app: compare the visible notification title and body with the oracle
#      across 9,216 cases in every bundled locale, plus paired privacy checks.
#
#   Tools/verify-receive.sh                    everything
#   SKIP_SWIFT=1 Tools/verify-receive.sh       only the Lean side
#   UPDATE_EXPECTED=1 Tools/verify-receive.sh  rewrite the expected files (review the diff!)
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
dir="$root/Verification/Receive"
cd "$dir"

if ! command -v lake >/dev/null 2>&1 && [ -f "$HOME/.elan/env" ]; then . "$HOME/.elan/env"; fi
command -v lake >/dev/null 2>&1 || { echo "error: Lean is not installed (brew install elan-init)" >&2; exit 1; }
echo "toolchain: $(cat lean-toolchain)"

echo "== 1. escape hatches"
if grep -rnE '\b(sorry|admit|native_decide|implemented_by|extern|unsafe|axiom)\b|skipKernelTC|ofReduceBool|debug\.' \
     --include='*.lean' Receive Main.lean Receive.lean Audit.lean; then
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
grep -E '^(OK|FAIL)' "$tmp/explore-raw" | sed -E 's/^(OK|FAIL) ([A-Za-z0-9-]+).*/\2 \1/' > "$tmp/explore"
if [ "${UPDATE_EXPECTED:-}" = 1 ]; then cp "$tmp/explore" explore-expected.txt; fi
if ! diff -u explore-expected.txt "$tmp/explore"; then
  echo "error: a property's verdict changed (review, then UPDATE_EXPECTED=1)" >&2; exit 1
fi
echo "$(grep -c ' OK$' explore-expected.txt) hold, $(grep -c ' FAIL$' explore-expected.txt) falsified"

if [ "${SKIP_SWIFT:-}" = 1 ]; then echo "== 5. Swift: skipped"; exit 0; fi
oracle="$dir/.lake/build/bin/oracle"
cd "$root/Packages/SignalCore"

echo "== 5. Swift: decisions and runs against the oracle"
status=0
SEREIN_RECEIVE_ORACLE="$oracle" SEREIN_RECEIVE_CASES="${SEREIN_RECEIVE_CASES:-3000}" \
  swift test --filter 'ReceiveConformanceTests|ReceivePermissionTests|NotificationProfileTests|NotificationPolicyTests' > "$tmp/swift" 2>&1 || status=$?
if [ "$status" -ne 0 ]; then tail -80 "$tmp/swift" >&2; exit "$status"; fi
for test in committedEffects delayedEffects incomingMessageNotifiesUnlessMutedOrProfiled authorizationRetirement; do
  if ! grep -Fq "$test() passed" "$tmp/swift"; then
    echo "error: $test conformance test did not pass" >&2
    exit 1
  fi
done
grep -E 'Test run|passed after|failed after|disagree|model |no run had' "$tmp/swift" | tail -40

echo "== 6. Swift app: notification preview privacy"
cd "$root/App/SignalSafe"
SEREIN_RECEIVE_ORACLE="$oracle" swift test --filter 'NotificationContentTests|NotificationPrivacyTests' > "$tmp/app" 2>&1 || status=$?
if [ "$status" -ne 0 ]; then tail -80 "$tmp/app" >&2; exit "$status"; fi
for test in notificationRequestRoundTrip previewRecipes hiddenTextAcrossLocales expiringPreviewDefault notificationRetirement; do
  if ! grep -Fq "$test() passed" "$tmp/app"; then
    echo "error: $test notification test did not pass" >&2
    exit 1
  fi
done
grep -E 'Test run|passed after|notification (privacy|recipes) checked' "$tmp/app"
