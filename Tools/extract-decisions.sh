#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
host=$(dirname "$(xcrun --find swiftc)")/../lib/swift/host
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp Tools/ExtractDecisions.swift "$tmp/main.swift"
swiftc -I "$host" -L "$host" -Xlinker -rpath -Xlinker "$host" "$tmp/main.swift" Tools/ExtractAdapters.swift Tools/ExtractBoundaries.swift Tools/ExtractCollections.swift -o "$tmp/extract"
delivery=Packages/SignalCore/Sources/SignalCore/Messaging/DeliveryPlan.swift
collections=Verification/System/System/CollectionSyntax.lean
profiles=Packages/SignalCore/Sources/SignalCore/Notifications/NotificationProfiles.swift
resources=Packages/SignalCore/Sources/SignalCore/Database/ResourceAccounting.swift
"$tmp/extract" --collections "$profiles" "$resources" "$delivery" > "$tmp/collections"
src=Packages/SignalCore/Sources/SignalCore/Messaging/Transitions.generated.swift
schema=Packages/SignalCore/Sources/SignalProtos/SignalService.pb.swift
out=Verification/System/System/Extracted.lean
adapters=Verification/System/System/Adapters.lean
boundaries=Verification/System/System/BoundarySyntax.lean
storage=Packages/SignalCore/Sources/SignalCore/StorageService/StorageLocal.swift
ranges=Packages/SignalCore/Sources/SignalCore/Messaging/BodyRanges.swift
"$tmp/extract" --boundaries "$storage" "$ranges" > "$tmp/boundaries"
policy=Packages/SignalCore/Sources/SignalCore/Messaging/PolicyAdapter.swift
notices=App/SignalSafe/Sources/SignalSafeSystem/SystemNotifications.swift
"$tmp/extract" --adapters "$policy" "$notices" > "$tmp/adapters"
"$tmp/extract" "$src" "$schema" > "$tmp/current"
case "${1:---check}" in
  --write) cp "$tmp/current" "$out"; cp "$tmp/adapters" "$adapters"; cp "$tmp/boundaries" "$boundaries"; cp "$tmp/collections" "$collections" ;;
  --check)
    diff -u "$collections" "$tmp/collections"
    sed 's/update == exists/update || exists/' "$delivery" > "$tmp/insert.swift"
    "$tmp/extract" --collections "$profiles" "$resources" "$tmp/insert.swift" > "$tmp/insert"
    grep -q 'update || present' "$tmp/insert"
    sed 's/!deleted && !expired/!deleted \&\& expired/' "$delivery" > "$tmp/show.swift"
    "$tmp/extract" --collections "$profiles" "$resources" "$tmp/show.swift" > "$tmp/show"
    grep -q '(!deleted)) && expired' "$tmp/show"
    sed 's/revision && peer/revision || peer/' "$delivery" > "$tmp/ack.swift"
    "$tmp/extract" --collections "$profiles" "$resources" "$tmp/ack.swift" > "$tmp/ack"
    grep -q 'revision) || peer' "$tmp/ack"
    sed 's/compactMap { $0 }/compactMap { _ in nil }/' "$delivery" > "$tmp/drop.swift"
    if "$tmp/extract" --collections "$profiles" "$resources" "$tmp/drop.swift" > /dev/null 2>"$tmp/err"; then exit 1; fi
    grep -q 'unsupported collection term' "$tmp/err"
    sed 's/return stored == wire/return wire == wire/' "$delivery" > "$tmp/wrong.swift"
    "$tmp/extract" --collections "$profiles" "$resources" "$tmp/wrong.swift" > "$tmp/wrong"
    grep -q 'wire == wire' "$tmp/wrong"
    sed 's/left -= cost/left += cost/' "$resources" > "$tmp/bad-cost.swift"
    if "$tmp/extract" --collections "$profiles" "$tmp/bad-cost.swift" "$delivery" >/dev/null 2>"$tmp/err"; then exit 1; fi
    grep -q 'guarded subtraction' "$tmp/err"
    sed 's/isCall \&\& p.allowAllCalls/isCall \&\& p.allowAllMentions/' "$profiles" > "$tmp/bad-field.swift"
    "$tmp/extract" --collections "$tmp/bad-field.swift" "$resources" "$delivery" > "$tmp/bad-field"
    grep -q 'call && p.mentions' "$tmp/bad-field"
    diff -u "$out" "$tmp/current"
    diff -u "$adapters" "$tmp/adapters"
    diff -u "$boundaries" "$tmp/boundaries"
    sed 's/case true?: return .enabled/case true?: return .disabled/' "$storage" > "$tmp/case.swift"
    "$tmp/extract" --boundaries "$tmp/case.swift" "$ranges" > "$tmp/case"
    grep -q 'some true => .disabled' "$tmp/case"
    sed 's/bodyLength - start/bodyLength + start/' "$ranges" > "$tmp/add.swift"
    if "$tmp/extract" --boundaries "$storage" "$tmp/add.swift" > /dev/null 2>"$tmp/err"; then exit 1; fi
    grep -q 'arithmetic expression' "$tmp/err"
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
echo "Checked 4 Swift switch, optional and range adapters"
echo "Checked profile fields and the resource array loop"
