#!/bin/sh
# Verifies the call/capture lifecycle model (Verification/CallCapture) and its conformance with
# the production Swift, in one go:
#   1. no `sorry`, `admit`, axioms or other escape hatches in the Lean sources;
#   2. `lake build`: the kernel checks every proof and counterexample;
#   3. the audit: the property definitions, a hash of every definition the theorem statements
#      depend on (transitively), and the theorem statements must equal audit-expected.txt, and
#      every theorem may depend only on propext, Classical.choice and Quot.sound;
#   4. the explorer's verdict per property and schedule (fixed seed) must equal explore-expected.txt;
#   5. Swift: production SignalSession, CaptureReconciler, ScreenShareCapture and their callbacks
#      against the Lean oracle, step by step, on the regression traces and random traces
#      (SEREIN_CALL_TRACES per generator, default 2000), plus regression tests for D1–D5.
#
#   Tools/verify-calls.sh                    everything
#   SKIP_SWIFT=1 Tools/verify-calls.sh       only the Lean side
#   UPDATE_EXPECTED=1 Tools/verify-calls.sh  rewrite the expected files (review the diff!)
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
dir="$root/Verification/CallCapture"
cd "$dir"

if ! command -v lake >/dev/null 2>&1 && [ -f "$HOME/.elan/env" ]; then . "$HOME/.elan/env"; fi
command -v lake >/dev/null 2>&1 || { echo "error: Lean is not installed (brew install elan-init)" >&2; exit 1; }
echo "toolchain: $(cat lean-toolchain)"

echo "== 1. escape hatches"
if grep -rnE '\b(sorry|admit|native_decide|implemented_by|extern|unsafe|axiom)\b|skipKernelTC|ofReduceBool|debug\.' \
     --include='*.lean' CallCapture Main.lean CallCapture.lean Audit.lean; then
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
lake env lean Audit.lean > "$tmp/audit" 2>&1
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

echo "== 4. explorer verdicts (40000 random traces of 80 events per schedule, seed 2026)"
for m in any ui drained drained-fifo; do
  ./.lake/build/bin/oracle explore 2026 40000 80 "$m" > "$tmp/explore-raw"
  grep -E '^(OK|FAIL)' "$tmp/explore-raw" | sed -E "s/^(OK|FAIL) ([A-Za-z0-9-]+).*/$m \2 \1/"
done > "$tmp/explore"
if [ "${UPDATE_EXPECTED:-}" = 1 ]; then cp "$tmp/explore" explore-expected.txt; fi
if ! diff -u explore-expected.txt "$tmp/explore"; then
  echo "error: a property's verdict changed (review, then UPDATE_EXPECTED=1)" >&2; exit 1
fi
echo "$(grep -c ' OK$' explore-expected.txt) hold, $(grep -c ' FAIL$' explore-expected.txt) falsified (over any / ui / drained / drained-fifo)"

if [ "${SKIP_SWIFT:-}" = 1 ]; then echo "== 5. Swift: skipped"; exit 0; fi
oracle="$dir/.lake/build/bin/oracle"
cd "$root/App/SignalSafe"

echo "== 5. Swift: conformance with the oracle, D1–D5 regressions"
status=0
SEREIN_CALL_ORACLE="$oracle" SEREIN_CALL_TRACES="${SEREIN_CALL_TRACES:-2000}" \
  swift test --filter 'CallCaptureConformanceTests|CallCaptureDefectRegressions' > "$tmp/swift" 2>&1 || status=$?
grep -E 'Test run|passed after|failed after|disagree|minimised|cfg ' "$tmp/swift" | grep -vE 'recorded a known issue' | tail -40
[ "$status" -eq 0 ] || exit "$status"
