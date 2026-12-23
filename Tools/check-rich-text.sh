#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
swiftc -parse-as-library Packages/SignalUI/Sources/SignalUI/Components/Conversation/BodyRanges.swift \
  Tools/RichTextProbe.swift -o "$tmp/probe"
awk 'BEGIN { for (i=0; i<256; i++) print "rich", i }' > "$tmp/cases"
Verification/System/.lake/build/bin/oracle boundaries < "$tmp/cases" > "$tmp/results"
"$tmp/probe" Verification/System/desktop-ranges.json "$tmp/results"
