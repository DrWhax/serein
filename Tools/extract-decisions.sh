#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
host=$(dirname "$(xcrun --find swiftc)")/../lib/swift/host
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp Tools/ExtractDecisions.swift "$tmp/main.swift"
swiftc -I "$host" -L "$host" -Xlinker -rpath -Xlinker "$host" "$tmp/main.swift" Tools/ExtractAdapters.swift -o "$tmp/extract"
src=Packages/SignalCore/Sources/SignalCore/Messaging/Transitions.generated.swift
schema=Packages/SignalCore/Sources/SignalProtos/SignalService.pb.swift
out=Verification/System/System/Extracted.lean
adapters=Verification/System/System/Adapters.lean
policy=Packages/SignalCore/Sources/SignalCore/Messaging/PolicyAdapter.swift
notices=App/SignalSafe/Sources/SignalSafeSystem/SystemNotifications.swift
"$tmp/extract" --adapters "$policy" "$notices" > "$tmp/adapters"
"$tmp/extract" "$src" "$schema" > "$tmp/current"
case "${1:---check}" in
  --write) cp "$tmp/current" "$out"; cp "$tmp/adapters" "$adapters" ;;
  --check)
    diff -u "$out" "$tmp/current"
    diff -u "$adapters" "$tmp/adapters"
    sed 's/incoming > current/incoming >= current/' "$policy" > "$tmp/later.swift"
    "$tmp/extract" --adapters "$tmp/later.swift" "$notices" > "$tmp/later"
    grep -q 'decide (x2 >= x1)' "$tmp/later"
    sed 's/guard setting == .message/guard setting == .name/' "$notices" > "$tmp/name.swift"
    "$tmp/extract" --adapters "$policy" "$tmp/name.swift" > "$tmp/name"
    grep -q 'x0 == Privacy.name' "$tmp/name"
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
echo "Checked 5 handwritten Swift adapters"
