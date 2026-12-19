#!/bin/sh
# Prints the entitlements plist for a process confined by a Seatbelt profile file: App Sandbox,
# the entitlements its `;!` lines name, and every rule of the file (one per line; blank lines
# and `;` comments skipped) in com.apple.security.temporary-exception.sbpl, XML-escaped.
#   ;! <key>               a boolean entitlement set to true (e.g. com.apple.security.network.client)
#   ;!+ <key> <value>      a string appended to an array entitlement
# Every process also gets Apple's Enhanced Security entitlements (HARDENING below), chief among
# them memory tagging (MTE, on chips that have it: M5 and later): a heap use-after-free or
# overflow, in Apple's frameworks, libsignal and SQLCipher too, kills the process instead of
# going through. A child process gets this only from its own signature, not from its parent's:
#   sbpl-entitlements.sh --hardening-only    prints just these, for one with no sandbox of its own
# Extra plist lines (e.g. the ad-hoc library-validation exception) can be given as $2.
set -eu
python3 -I - "$1" "${2:-}" <<'PY'
import sys
from xml.sax.saxutils import escape
sb, extra = sys.argv[1], sys.argv[2]
P = "com.apple.security.hardened-process"
HARDENING = [f"  <key>{P}{k}</key>{v}" for k, v in [
    ("", "<true/>"),
    # Memory tagging; pure-data: also buffers that hold only bytes (what others send).
    (".checked-allocations", "<true/>"),
    (".checked-allocations.enable-pure-data", "<true/>"),
    # Allocations of different types never reuse each other's memory.
    (".hardened-heap", "<true/>"),
    # The dynamic linker's state is read-only.
    (".dyld-ro", "<true/>"),
    (".enhanced-security-version-string", "<string>2</string>"),
    (".platform-restrictions-string", "<string>2</string>")]]
hardening_only = sb == "--hardening-only"
flags, arrays, rules = [], {}, []
for raw in [] if hardening_only else open(sb, encoding="utf-8"):
    line = raw.strip()
    if line.startswith(";!+"):
        _, key, value = line.split(None, 2)
        arrays.setdefault(key, []).append(value)
    elif line.startswith(";!"):
        flags.append(line[2:].strip())
    elif line and not line.startswith(";"):
        rules.append(line)
out = ['<?xml version="1.0" encoding="UTF-8"?>',
       '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
       '<plist version="1.0">', '<dict>'] + HARDENING
if hardening_only:
    print("\n".join(out + ["</dict>", "</plist>"]))
    sys.exit()
out.append('  <key>com.apple.security.app-sandbox</key><true/>')
for f in flags:
    out.append(f"  <key>{escape(f)}</key><true/>")
for k, vs in arrays.items():
    out.append(f"  <key>{escape(k)}</key>")
    out.append("  <array>" + "".join(f"<string>{escape(v)}</string>" for v in vs) + "</array>")
out.append("  <key>com.apple.security.temporary-exception.sbpl</key>")
out.append("  <array>")
out += [f"    <string>{escape(r)}</string>" for r in rules]
out.append("  </array>")
if extra:
    out.append(extra)
out += ["</dict>", "</plist>"]
print("\n".join(out))
PY
