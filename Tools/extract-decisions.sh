#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
host=$(dirname "$(xcrun --find swiftc)")/../lib/swift/host
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -I "$host" -L "$host" -Xlinker -rpath -Xlinker "$host" Tools/ExtractDecisions.swift -o "$tmp/extract"
src=Packages/SignalCore/Sources/SignalCore/Messaging/Transitions.generated.swift
schema=Packages/SignalCore/Sources/SignalProtos/SignalService.pb.swift
out=Verification/System/System/Extracted.lean
"$tmp/extract" "$src" "$schema" > "$tmp/current"
case "${1:---check}" in
  --write) cp "$tmp/current" "$out" ;;
  --check)
    diff -u "$out" "$tmp/current"
    # Check failures at three distinct layers. An unsupported expression
    # must fail parsing, a new carrier must fail the inventory, and a valid
    # expression with the wrong meaning must fail its own Lean theorem.
    sed 's/!needsApproval/needsApproval == false/' "$src" > "$tmp/syntax.swift"
    if "$tmp/extract" "$tmp/syntax.swift" "$schema" > /dev/null 2>"$tmp/err"; then exit 1; fi
    grep -q 'unsupported expression' "$tmp/err"
    sed '/struct Signalservice_Content: /a\
  public var another: Signalservice_DataMessage
' "$schema" > "$tmp/schema.swift"
    if "$tmp/extract" "$src" "$tmp/schema.swift" > /dev/null 2>"$tmp/err"; then exit 1; fi
    grep -q 'another.profileKey' "$tmp/err"
    sed 's/!needsApproval/needsApproval/' "$src" > "$tmp/changed.swift"
    "$tmp/extract" "$tmp/changed.swift" "$schema" > "$tmp/Changed.lean"
    if (cd Verification/System && lake env lean "$tmp/Changed.lean") > "$tmp/err" 2>&1; then exit 1; fi
    grep -q 'error: Tactic .*decide.*proved' "$tmp/err" &&
      grep -q 'submitIdentity .* = Decisions.submitIdentity' "$tmp/err" &&
      grep -q '^is false' "$tmp/err" || { cat "$tmp/err"; exit 1; }
    ;;
  *) exit 2 ;;
esac
echo "Checked 13 SwiftSyntax decisions and 6 profile-key paths"
