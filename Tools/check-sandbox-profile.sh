#!/bin/sh
# Checks the Seatbelt profiles where it matters, in launchd-started XPC services:
#   * a probe service signed with exactly each profile's entitlements (App Sandbox plus
#     Packages/SignalMediaService/Sandbox/<Profile>.sb) must be able to do what that process
#     needs and nothing else: the decoder and the parser nothing at all (no files, writes,
#     processes, preferences or network), the link-preview fetcher and the GIF service HTTPS to
#     the web but no user files, writes, processes, other programs' Mach services (the
#     pasteboard) or connections to this machine, the
#     calling service UDP and the audio input but no user files, writes, processes, other
#     programs' Mach services (the pasteboard), HTTPS of its own or connections to this machine,
#     the voice-note service the audio input and nothing else,
#     and the app (Serein.sb) its container and the network but no programs, no home directory
#     and no microphone (the audio probes open the microphone for half a second and keep
#     nothing; the check that only the two services hear it needs this terminal to have the
#     microphone);
#   * the real services from the built app must start under their profiles (they exit
#     otherwise) and do their work for a host signed as the app: the decoder decodes images,
#     audio and video, shows an AVIF and converts a HEIC, the voice-note encoder encodes a
#     voice note (and the decoder refuses to); the fetcher
#     fetches a page (live network; SANDBOX_CHECK_SITE, default https://signal.org/) that the
#     parser parses, the parser refuses HTML from the host, and the GIF service lists Giphy's
#     trending GIFs through Signal's content proxy; the calling service lists the audio
#     devices and places a video call between two of its endpoints (ICE over this machine's
#     own addresses), and exits when its host's session ends;
#     the message parser parses a message into a tree (in a child of the session's own), serves
#     ten new sessions without waiting, its children end with their sessions, and it is gone
#     within 45 s of its host exiting;
#   * the same services refuse a host signed with any other identifier (their peer
#     requirements, MediaXPCInterface/XPCPeer.swift), and with a signing identity also an ad-hoc
#     host carrying the app's identifier (no Team ID); the probe services check theirs the same
#     way, so a profile that breaks the check leaves its probes missing.
# The host is compiled with MediaXPCInterface's sources, so it calls them as the app does.
# Usage: Tools/check-sandbox-profile.sh   (after Tools/build-app.sh; same SIGNALSAFE_SIGN_IDENTITY)
set -eu
case "${1:-}" in ""|--peers-only) ;; *) echo "usage: $0 [--peers-only [Serein.app]]" >&2; exit 2 ;; esac
root=$(cd "$(dirname "$0")/.." && pwd)
app="$root/App/SignalSafe/.build/Serein.app"
if [ "${1:-}" = --peers-only ] && [ -n "${2:-}" ]; then
  app=$(cd "$2" && pwd)
fi
python3 "$root/Tools/check-xpc-bundles.py" "$app"
services="SignalMediaDecoder SignalLinkPreviewParser SignalLinkPreviewFetcher SignalGifSearch SignalVoiceNoteEncoder SignalCalling SignalMessageParser"
for s in $services; do
  [ -d "$app/Contents/XPCServices/$s.xpc" ] || { echo "error: build the app first (Tools/build-app.sh)" >&2; exit 1; }
done
sign="${SIGNALSAFE_SIGN_IDENTITY:--}"
# A new directory for every run: launchd remembers which XPC services a host bundle path holds,
# so hosts rebuilt at a path used before get the earlier run's services (or none). Only the
# previous run is kept.
runs="$root/App/SignalSafe/.build/sandbox-probe"
if [ "${1:-}" = --peers-only ] && [ -n "${2:-}" ]; then
  runs=$(mktemp -d)
  trap 'rm -rf "$runs"' EXIT
fi
mkdir -p "$runs"
last=$(ls -t "$runs" | head -1)
for old in "$runs"/*; do [ -e "$old" ] && [ "$(basename "$old")" != "$last" ] && rm -rf "$old"; done
work=$(mktemp -d "$runs/run.XXXXXX")
src="$root/Tools/sandbox-probe"
iface="$root/Packages/SignalMediaService/Sources/MediaXPCInterface"
sandbox="$root/Packages/SignalMediaService/Sandbox"
swiftc -swift-version 5 -O -target arm64-apple-macos27.0 -module-name ProbeService "$iface"/*.swift "$src/service/main.swift" -o "$work/probe"
swiftc -swift-version 6 -O -target arm64-apple-macos27.0 -module-name ProbeHost "$iface"/*.swift "$src/host/main.swift" -o "$work/host"
# The calling service's host uses the app's default Swift endpoint over XPC.
ringpkg="$root/Packages/SignalRingRTC"
(cd "$ringpkg" && swift build -c release --product CallServiceCheck >/dev/null)
callcheck="$ringpkg/.build/out/Products/Release/CallServiceCheck"

# Require the same named peers as the app. A deliberately ad-hoc negative
# host has no team, so it only pins the service identifier on its side.
configure_peers() {
  python3 -I - "$app/Contents/Info.plist" "$1/Contents/Info.plist" "$2" <<'PY'
import pathlib, plistlib, sys
source, target = map(pathlib.Path, sys.argv[1:3])
app = plistlib.loads(source.read_bytes())
host = plistlib.loads(target.read_bytes())
host["SereinXPCPeers"] = app["SereinXPCPeers"]
if sys.argv[3] != "-" and app.get("SereinXPCSameTeam"):
    host["SereinXPCSameTeam"] = True
target.write_bytes(plistlib.dumps(host))
PY
}

# makehost <bundle> <signing identifier>: a host app with the probe services and copies of the
# real services.
makehost() {
  mh_bundle=$1 mh_ident=$2 mh_exe=$(basename "$1" .app)
  mkdir -p "$mh_bundle/Contents/MacOS" "$mh_bundle/Contents/XPCServices"
  cp "$work/host" "$mh_bundle/Contents/MacOS/$mh_exe"
  cat > "$mh_bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$mh_ident</string>
  <key>CFBundleExecutable</key><string>$mh_exe</string>
  <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
  configure_peers "$mh_bundle" "${3:-$sign}"
  for s in $services; do cp -R "$app/Contents/XPCServices/$s.xpc" "$mh_bundle/Contents/XPCServices/"; done
}
host="$work/ProbeHost.app"
makehost "$host" org.signalsafe.SignalSafe
probes=""
for profile in SignalMediaDecoder SignalLinkPreviewParser SignalLinkPreviewFetcher SignalGifSearch SignalVoiceNoteEncoder SignalCalling SignalMessageParser Serein; do
  id="org.signalsafe.sandbox-probe.$profile"
  xpc="$host/Contents/XPCServices/Probe$profile.xpc"
  mkdir -p "$xpc/Contents/MacOS"
  cp "$work/probe" "$xpc/Contents/MacOS/Probe$profile"
  cat > "$xpc/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$id</string>
  <key>CFBundleExecutable</key><string>Probe$profile</string>
  <key>CFBundleName</key><string>Probe$profile</string>
  <key>CFBundlePackageType</key><string>XPC!</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>XPCService</key><dict><key>ServiceType</key><string>Application</string></dict>
</dict></plist>
PLIST
  "$root/Tools/sbpl-entitlements.sh" "$sandbox/$profile.sb" > "$work/$profile.entitlements"
  codesign --force --sign "$sign" --timestamp=none --options runtime --entitlements "$work/$profile.entitlements" "$xpc" 2>/dev/null
  probes="$probes $id"
done
# Signed as the app (the identifier the services require; with an identity, also its Team ID).
codesign --force --sign "$sign" --timestamp=none -i org.signalsafe.SignalSafe "$host" 2>/dev/null
refused="$work/RefusedHost.app"
makehost "$refused" org.signalsafe.not-the-app
codesign --force --sign "$sign" --timestamp=none -i org.signalsafe.not-the-app "$refused" 2>/dev/null
# With an identity the services also require its Team ID: the app's identifier alone is not enough.
adhoc=""
if [ "$sign" != "-" ]; then
  adhoc="$work/AdhocHost.app"
  makehost "$adhoc" org.signalsafe.SignalSafe -
  codesign --force --sign - --timestamp=none -i org.signalsafe.SignalSafe "$adhoc" 2>/dev/null
fi

# Run a local, non-interactive positive and negative handshake before the
# wider profiles. The narrow mode never starts audio, calls or web services.
"$host/Contents/MacOS/ProbeHost" --parser-only
"$refused/Contents/MacOS/RefusedHost" --parser-refused
if [ -n "$adhoc" ]; then "$adhoc/Contents/MacOS/AdhocHost" --parser-refused; fi
if [ "${1:-}" = --peers-only ]; then exit 0; fi

# The calling service's hosts: one signed as the app (with an identity also an ad-hoc one,
# which must be refused like any other), one signed otherwise.
makecallhost() {   # bundle identifier signing-identity
  mkdir -p "$1/Contents/MacOS" "$1/Contents/XPCServices"
  cp "$callcheck" "$1/Contents/MacOS/$(basename "$1" .app)"
  cat > "$1/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$2</string>
  <key>CFBundleExecutable</key><string>$(basename "$1" .app)</string>
  <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
  configure_peers "$1" "$3"
  cp -R "$app/Contents/XPCServices/SignalCalling.xpc" "$1/Contents/XPCServices/"
  codesign --force --sign "$3" --timestamp=none -i "$2" "$1" 2>/dev/null
}
callhost="$work/CallHost.app" refusedcall="$work/RefusedCallHost.app"
makecallhost "$callhost" org.signalsafe.SignalSafe "$sign"
makecallhost "$refusedcall" org.signalsafe.not-the-app "$sign"
# The call itself: the profile forbids packets to this machine's own addresses, so two
# endpoints here cannot reach each other; this copy of the service is re-signed with the profile
# less that one rule (the probes show the rule in force), everything else as built.
loopcall="$work/LoopCallHost.app"
makecallhost "$loopcall" org.signalsafe.SignalSafe "$sign"
grep -v '(deny network-outbound (remote ip "localhost:\*"))' "$sandbox/SignalCalling.sb" > "$work/SignalCallingLoop.sb"
"$root/Tools/sbpl-entitlements.sh" "$work/SignalCallingLoop.sb" > "$work/SignalCallingLoop.entitlements"
codesign --force --sign "$sign" --timestamp=none --options runtime --entitlements "$work/SignalCallingLoop.entitlements" \
  "$loopcall/Contents/XPCServices/SignalCalling.xpc" 2>/dev/null
codesign --force --sign "$sign" --timestamp=none -i org.signalsafe.SignalSafe "$loopcall" 2>/dev/null
adhoccall=""
if [ "$sign" != "-" ]; then
  adhoccall="$work/AdhocCallHost.app"
  makecallhost "$adhoccall" org.signalsafe.SignalSafe -
fi

# Launch Services learns the new bundles first (their XPC services are found through it).
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
# shellcheck disable=SC2086
"$lsregister" -f "$host" "$refused" $adhoc "$callhost" "$refusedcall" "$loopcall" $adhoccall 2>/dev/null || true

codecs="$root/Packages/SignalCodecs/Tests"
res="$root/Packages/SignalMediaService/Tests/SignalMediaDecoderTests/Resources"
set +e
# shellcheck disable=SC2086
out=$("$host/Contents/MacOS/ProbeHost" $probes -- \
  "$codecs/MetadataStripTests/Resources/image.png" "$codecs/MetadataStripTests/Resources/photo.jpg" \
  "$codecs/MetadataStripTests/Resources/anim.gif" "$codecs/MetadataStripTests/Resources/image.webp" \
  "$res/Audio/stereo_44100_vbr_q7.mp3" "$res/Audio/stereo_48000_96k.m4a" "$res/Audio/mono_8000_16k.aac" \
  "$res/Video/high_bframes_aac_faststart.mp4" "$res/Video/main_rotated_90.mp4" "$res/Video/hlg10.mp4" "$res/Video/av1_svt_gop6.mp4" \
  "$codecs/VideoHEVCTests/Resources/ipb8.mp4" \
  "$res/Image/avifrot.avif" "$res/Image/heicgrid.heic")
status=$?
refusal=$("$refused/Contents/MacOS/RefusedHost" --refused)
refusedStatus=$?
adhocStatus=0
[ -n "$adhoc" ] && { adhocRefusal=$("$adhoc/Contents/MacOS/AdhocHost" --refused); adhocStatus=$?; }
calls=$("$callhost/Contents/MacOS/CallHost" --devices 2>&1)
callStatus=$?
loop=$("$loopcall/Contents/MacOS/LoopCallHost" 2>&1) || callStatus=1
calls="$calls
$loop"
# The service ends with its host's session: none of this run's services may be left running.
sleep 3
callLeft=$(pgrep -f "$work/[A-Za-z]*CallHost.app/Contents/XPCServices/SignalCalling.xpc" || true)
childLeft=$(pgrep -f "$work/ProbeHost.app/Contents/XPCServices/SignalMessageParser.xpc/Contents/MacOS/SignalMessageParserChild" || true)
# The service itself stays 30 s after its last session (so launchd never delays its next start).
parserLeft=yes
for _ in $(seq 45); do
  parserLeft=$(pgrep -f "$work/ProbeHost.app/Contents/XPCServices/SignalMessageParser.xpc" || true)
  [ -z "$parserLeft" ] && break
  sleep 1
done
callRefusal=$("$refusedcall/Contents/MacOS/RefusedCallHost" --refused)
callRefusedStatus=$?
callAdhocStatus=0
[ -n "$adhoccall" ] && { callAdhocRefusal=$("$adhoccall/Contents/MacOS/AdhocCallHost" --refused); callAdhocStatus=$?; }
set -e
echo "$out"
echo "$calls" | grep -E '^(ok|FAILED):' || true
echo "other identifier: $refusal; $callRefusal"
[ -n "$adhoc" ] && echo "app identifier, no Team ID: $adhocRefusal; ${callAdhocRefusal:-}"
fail=0
[ $status -eq 0 ] || { echo "check-sandbox-profile: a service call failed" >&2; fail=1; }
[ $refusedStatus -eq 0 ] || { echo "check-sandbox-profile: a service served a host not signed as the app" >&2; fail=1; }
[ $adhocStatus -eq 0 ] || { echo "check-sandbox-profile: a service served a host without the app's Team ID" >&2; fail=1; }
[ $callStatus -eq 0 ] || { echo "check-sandbox-profile: the calling service failed a check" >&2; echo "$calls" | grep -v '^ok:' | tail -20 >&2; fail=1; }
[ -z "$callLeft" ] || { echo "check-sandbox-profile: the calling service outlived its host's session" >&2; fail=1; }
[ -z "$childLeft" ] || { echo "check-sandbox-profile: a message parser child outlived its session" >&2; fail=1; }
[ -z "$parserLeft" ] || { echo "check-sandbox-profile: the message parser was still running 45 s after its host" >&2; fail=1; }
[ $callRefusedStatus -eq 0 ] || { echo "check-sandbox-profile: the calling service served a host not signed as the app" >&2; fail=1; }
[ $callAdhocStatus -eq 0 ] || { echo "check-sandbox-profile: the calling service served a host without the app's Team ID" >&2; fail=1; }
# What each profile must allow and may allow; everything else must be denied.
HAS_MTE=$(sysctl -n hw.optional.arm.FEAT_MTE4 2>/dev/null || echo 0)
export HAS_MTE
[ "$HAS_MTE" = 1 ] || echo "check-sandbox-profile: note: this Mac has no memory tagging, so it was not checked" >&2
echo "$out" | python3 -I -c '
import os, sys
offline = "pass the start-up check without system files"
online = "pass the start-up check with system files"
audio, hear = "start the audio input", "hear the microphone"
udp = {"send udp", "bind a udp port"}
must = {"SignalMediaDecoder": {offline}, "SignalLinkPreviewParser": {offline}, "SignalMessageParser": {offline}, "SignalVoiceNoteEncoder": {online, audio},
        "SignalLinkPreviewFetcher": {"https to the web", online}, "SignalGifSearch": {"https to the web", online},
        "SignalCalling": {"https to the web", online, audio} | udp,
        "Serein": {"https to the web", "write its container"}}
system = {"read a system file", "read /etc/hosts"}
mach = "look up a Mach service"
# Only the two services with the microphone may hear it (when this terminal may); the web
# services and the app run the audio input but hear silence.
# No service may look up the Mach services of other programs (the pasteboard stands for them):
# the web services, the voice-note encoder and the calling service name the few theirs need. The
# calling service uses trustd to authenticate TURN over TLS.
may = {"SignalMediaDecoder": {online}, "SignalLinkPreviewParser": {online}, "SignalMessageParser": {online}, "SignalVoiceNoteEncoder": system | {hear},
       "SignalLinkPreviewFetcher": system | {"send udp", audio}, "SignalGifSearch": system | {"send udp", audio},
       "SignalCalling": system | {hear},
       "Serein": system | udp | {mach, audio, "open an IOKit device", "tcp to 127.0.0.1", "send udp to 127.0.0.1", "list /Users", "write preferences"}}

# Memory tagging (sbpl-entitlements.sh) must be on in every process of a Mac that has it.
tagged = "get tagged heap memory"
for p in must: (must if os.environ["HAS_MTE"] == "1" else may)[p].add(tagged)
seen, bad = {p: {} for p in must}, []
for line in sys.stdin:
    if not line.startswith("org.signalsafe.sandbox-probe."): continue
    name, rest = line.strip().split(" ", 1)
    profile = name.rsplit(".", 1)[1]
    verdict, what = rest.split(": ", 1)
    seen[profile][what] = verdict
for p, results in seen.items():
    if len(results) < 10: bad.append(f"{p}: probes missing ({len(results)})")
    for what, verdict in results.items():
        if verdict == "allowed" and what not in must[p] | may[p]: bad.append(f"{p} allows {what}")
        if verdict == "denied" and what in must[p]: bad.append(f"{p} cannot {what}")
if seen["SignalVoiceNoteEncoder"].get(hear) != "allowed":
    print("check-sandbox-profile: note: the voice-note service heard silence (does this terminal have the microphone?), so the microphone deny of the app was not checked", file=sys.stderr)
for b in bad: print("check-sandbox-profile: " + b, file=sys.stderr)
sys.exit(1 if bad else 0)
' || fail=1
for line in "calling audio devices" "calling call connects" "calling video frames" "calling hang-up"; do
  echo "$calls" | grep -q "^ok: $line" || { echo "check-sandbox-profile: '$line' did not run under its profile" >&2; fail=1; }
done
for line in "message parser" "message parser fresh session" "voice note" "voice note from the microphone" "decoder refuses voice notes: refused" "link preview fetch" "parser refuses html from the app: refused" "gif search" "hlg10.mp4 play" "av1_svt_gop6.mp4 play" "avifrot.avif displayImage" "heicgrid.heic convertHEIC"; do
  echo "$out" | grep -q "^ok: $line" || { echo "check-sandbox-profile: '$line' did not run under its profile" >&2; fail=1; }
done
[ $fail -eq 0 ] && echo "check-sandbox-profile: ok"
exit $fail
