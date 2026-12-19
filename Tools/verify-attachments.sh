#!/bin/sh
# Verifies the attachment-authentication model (Verification/Attachments) and its conformance with the production
# SignalCore, in one go:
#   1. no `sorry`, `admit`, axioms or other escape hatches in the Lean sources;
#   2. `lake build`: the kernel checks every proof;
#   3. the audit: property definitions, a hash of every definition the theorem statements depend
#      on (transitively), and the theorem statements must equal audit-expected.txt, and every
#      theorem may depend only on propext, Classical.choice and Quot.sound;
#   4. the explorer's verdict per property (fixed seed) must equal explore-expected.txt;
#   5. Swift: AttachmentCipher.decrypt on blobs changed in every way, and the real download
#      pipeline (AttachmentDownloadManager over the mock server's CDN) on genuine, substituted,
#      forged and oversized responses, against the Lean oracle (SEREIN_ATTACHMENTS_CASES, default
#      3000), plus leased publication across account changes and both physical return orders.
#
#   Tools/verify-attachments.sh                    everything
#   SKIP_SWIFT=1 Tools/verify-attachments.sh       only the Lean side
#   UPDATE_EXPECTED=1 Tools/verify-attachments.sh  rewrite the expected files (review the diff!)
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
dir="$root/Verification/Attachments"
cd "$dir"

if ! command -v lake >/dev/null 2>&1 && [ -f "$HOME/.elan/env" ]; then . "$HOME/.elan/env"; fi
command -v lake >/dev/null 2>&1 || { echo "error: Lean is not installed (brew install elan-init)" >&2; exit 1; }
echo "toolchain: $(cat lean-toolchain)"

echo "== 1. escape hatches"
if grep -rnE '\b(sorry|admit|native_decide|implemented_by|extern|unsafe|axiom)\b|skipKernelTC|ofReduceBool|debug\.' \
     --include='*.lean' Attachments Main.lean Attachments.lean Audit.lean; then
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

echo "== 5. Swift: runs against the oracle"
status=0
SEREIN_ATTACHMENTS_ORACLE="$oracle" SEREIN_ATTACHMENTS_CASES="${SEREIN_ATTACHMENTS_CASES:-3000}" \
  swift test --filter 'AttachmentConformanceTests|AttachmentPublicationTests|AttachmentHandoffConformanceTests|BoundaryReviewRegressionTests|downloadShutdownDrainsStartupDatabaseWrites|DisappearingMessageDeletionTests' > "$tmp/swift" 2>&1 || status=$?
if [ "$status" -ne 0 ]; then tail -80 "$tmp/swift" >&2; exit "$status"; fi
for test in publicationHandoff everyOverlappingRunIsDrained downloadShutdownDrainsStartupDatabaseWrites failedRemovalRetriesAfterReopen cancellationAfterValidationCannotPublishFromTheWriter cumulativeReservations reservationRelease; do
  if ! grep -Eq "Test ${test}\\(.*passed after" "$tmp/swift"; then
    echo "error: $test did not pass" >&2
    exit 1
  fi
done
grep -E 'Test run|passed after|failed after|disagree|model |content:' "$tmp/swift" | tail -40
