#!/bin/sh
# Builds Serein.app (release) from App/SignalSafe: the SwiftPM executable plus the
# package resource bundles in Contents/Resources (where Bundle.module looks inside an app),
# an Info.plist, the app icon (from Logo/Serein.png), and a signature.
# Output: App/SignalSafe/.build/Serein.app. The bundle id (org.signalsafe.SignalSafe) and the
# data folder are unchanged, so the Keychain DB key and camera/mic grants carry over.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
pkg="$root/App/SignalSafe"
version=$(cat "$pkg/VERSION")

# --- Check upstream Signal dependencies for new releases ---
check_signal_dep() {
  dir=$1 name=$2
  [ -t 0 ] || return 0
  git -C "$root/$dir" fetch --tags --quiet origin 2>/dev/null || return 0
  current=$(git -C "$root/$dir" describe --tags --exact-match HEAD 2>/dev/null || echo "unknown")
  latest=$(git -C "$root/$dir" tag -l 'v[0-9]*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1)
  [ -z "$latest" ] && return 0
  [ "$current" = "$latest" ] && return 0
  printf "build-app: %s has a new release: %s -> %s. Bump? [y/N] " "$name" "$current" "$latest"
  read -r answer </dev/tty
  case "$answer" in [yY]*) ;; *) echo "build-app: keeping $name at $current"; return 0;; esac
  git -C "$root/$dir" reset --hard HEAD 2>/dev/null || true
  git -C "$root/$dir" clean -fd 2>/dev/null || true
  git -C "$root/$dir" checkout "$latest"
  # Stage the new submodule commit: otherwise the next run's `git submodule update` puts the
  # old one back (and stops on the generated FFI headers the build leaves changed).
  git -C "$root" add "$dir"
  echo "build-app: $name updated to $latest (staged; commit it with the build that uses it)"
}
# Initialise only the shipping dependencies. Native RingRTC is an interop-test fixture.
git -C "$root" submodule update --init -- vendor/libsignal vendor/GRDB.swift
check_signal_dep vendor/libsignal libsignal
"$root/Tools/apply-vendor-patches.sh" >/dev/null
# Build the messaging protocol FFI.
CARGO_BUILD_TARGET=aarch64-apple-darwin "$root/vendor/libsignal/swift/build_ffi.sh" --release
cd "$pkg"
# SEREIN_QA_CALL_PEER=1: a QA build with the local RingRTC test peer compiled in (for
# Tools/stage-call-test-peer.py). A shipping build has none of it; checked below.
qa_peer=""
if [ "${SEREIN_QA_CALL_PEER:-}" = 1 ]; then qa_peer="-Xswiftc -DSEREIN_CALL_TEST_PEER"; fi
swift build -c release --product SignalSafe $qa_peer
products="$pkg/.build/out/Products/Release"
app="$pkg/.build/Serein.app"
rm -rf "$app" "$pkg/.build/SignalSafe.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$products/SignalSafe" "$app/Contents/MacOS/Serein"
# App icon: the trusted logo, resized and packed by the system tools at build time.
iconset="$pkg/.build/Serein.iconset"
rm -rf "$iconset"; mkdir -p "$iconset"
for size in 16 32 128 256 512; do
  sips -z $size $size "$root/Logo/Serein.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  sips -z $((size * 2)) $((size * 2)) "$root/Logo/Serein.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/Serein.icns"
rm -rf "$iconset"
for b in "$products"/*.bundle; do cp -R "$b" "$app/Contents/Resources/"; done
# SQLCipher.framework (GRDB) is loaded from Contents/Frameworks.
mkdir -p "$app/Contents/Frameworks"
cp -R "$products/SQLCipher.framework" "$app/Contents/Frameworks/"
bin="$app/Contents/MacOS/Serein"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$bin"
# The XPC services (Packages/SignalMediaService), each signed with App Sandbox plus its own
# Seatbelt profile (Sandbox/<Service>.sb; Tools/sbpl-entitlements.sh puts the rules in
# com.apple.security.temporary-exception.sbpl, and `;!` lines add entitlements). Each refuses
# to run unless its profile is in force; Tools/check-sandbox-profile.sh probes them.
#   SignalMediaDecoder.xpc       every image, audio and video decode (no network, no files)
#   SignalLinkPreviewParser.xpc  link-preview HTML (no network, no files)
#   SignalLinkPreviewFetcher.xpc fetches link previews from the web (outgoing network only)
#   SignalGifSearch.xpc          Giphy through Signal's content proxy (outgoing network only)
#   SignalVoiceNoteEncoder.xpc   records voice notes (microphone) and encodes them to MP3 (no network, no files)
#   SignalCalling.xpc            Swift calling engine (outgoing network, microphone, no files)
#   SignalMessageParser.xpc      decrypted messages, contact-sync records, sticker manifests, backups (no keys,
#                                network, files), parsed by a SignalMessageParserChild process per session
#   SignalUpdateChecker.xpc      the TUF update check and release download (outgoing network only)
svcpkg="$root/Packages/SignalMediaService"
sign="${SEREIN_SIGN_IDENTITY:--}"
# Who may talk to whom (MediaXPCInterface/XPCPeer.swift): every bundle gets every component's
# signing identifier. With a signing identity a peer must also share this build's Team ID under
# an Apple-issued certificate (SereinXPCSameTeam); ad-hoc signatures have no Team ID, so only
# the identifier can be required.
team=""
if [ "$sign" != "-" ]; then
  tprobe="$pkg/.build/teamid-probe"
  cp /usr/bin/true "$tprobe"
  codesign --force --sign "$sign" --timestamp=none "$tprobe" 2>/dev/null
  team=$(codesign -dv "$tprobe" 2>&1 | sed -n 's/^TeamIdentifier=//p')
  rm -f "$tprobe"
  [ "$team" = "not set" ] && team=""
fi
sameteam=""
[ -n "$team" ] && sameteam="
  <key>SereinXPCSameTeam</key><true/>"
peers="  <key>SereinXPCPeers</key>
  <dict>
    <key>app</key><string>org.signalsafe.SignalSafe</string>
    <key>decoder</key><string>org.signalsafe.SignalMediaDecoder</string>
    <key>parser</key><string>org.signalsafe.SignalLinkPreviewParser</string>
    <key>fetcher</key><string>org.signalsafe.SignalLinkPreviewFetcher</string>
    <key>gifs</key><string>org.signalsafe.SignalGifSearch</string>
    <key>voice</key><string>org.signalsafe.SignalVoiceNoteEncoder</string>
    <key>calling</key><string>org.signalsafe.SignalCalling</string>
    <key>messages</key><string>org.signalsafe.SignalMessageParser</string>
    <key>updates</key><string>org.signalsafe.SignalUpdateChecker</string>
  </dict>$sameteam"
services="SignalMediaDecoder SignalLinkPreviewParser SignalLinkPreviewFetcher SignalGifSearch SignalVoiceNoteEncoder SignalCalling SignalMessageParser SignalUpdateChecker"
service() {   # name product [extra Info.plist lines] [package directory] [Swift build options ...]
  name=$1 product=$2 extra=${3:-} spkg=${4:-$svcpkg}
  if [ "$#" -ge 4 ]; then shift 4; else shift "$#"; fi
  (cd "$spkg" && swift build -c release --product "$product" "$@")
  dir="$app/Contents/XPCServices/$name.xpc"
  mkdir -p "$dir/Contents/MacOS"
  cp "$spkg/.build/out/Products/Release/$product" "$dir/Contents/MacOS/$name"
  cat > "$dir/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>$name</string>
  <key>CFBundleIdentifier</key><string>org.signalsafe.$name</string>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundlePackageType</key><string>XPC!</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>27.0</string>
  <key>XPCService</key>
  <dict>
    <key>ServiceType</key><string>Application</string>
  </dict>
$peers
$extra
</dict>
</plist>
PLIST
  plutil -lint -s "$dir/Contents/Info.plist"
  "$root/Tools/sbpl-entitlements.sh" "$svcpkg/Sandbox/$name.sb" > "$pkg/.build/$name.entitlements"
  plutil -lint -s "$pkg/.build/$name.entitlements"
}
service SignalMediaDecoder SignalMediaDecoderService
service SignalVoiceNoteEncoder SignalVoiceNoteEncoderService
service SignalLinkPreviewParser SignalLinkPreviewParserService
service SignalLinkPreviewFetcher SignalLinkPreviewFetcherService
# Signal's content proxy, as the app's ATS exceptions below have it.
service SignalGifSearch SignalGifSearchService '  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSExceptionDomains</key>
    <dict>
      <key>contentproxy.signal.org</key>
      <dict>
        <key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
        <key>NSExceptionMinimumTLSVersion</key><string>TLSv1.2</string>
        <key>NSExceptionRequiresForwardSecrecy</key><true/>
      </dict>
    </dict>
  </dict>'
service SignalUpdateChecker SignalUpdateCheckerService
# The keyless message parser (SignalCore's package: it reads Signal's protobufs), and the child
# it starts for each session, next to it. The child has no entitlements: the kernel gives it the
# service's sandbox as it starts, and it checks that before reading anything. (App Sandbox's
# com.apple.security.inherit makes its start-up ask secinitd, a Mach service the inherited rules
# deny, and it aborts.)
service SignalMessageParser SignalMessageParserService "" "$root/Packages/SignalCore"
parserxpc="$app/Contents/XPCServices/SignalMessageParser.xpc"
(cd "$root/Packages/SignalCore" && swift build -c release --product SignalMessageParserChild)
cp "$root/Packages/SignalCore/.build/out/Products/Release/SignalMessageParserChild" "$parserxpc/Contents/MacOS/SignalMessageParserChild"
# Keep the production calling link map beside the build products for the packaging audit.
callmap="$pkg/.build/SignalCalling-LinkMap.txt"
service SignalCalling SignalCallingService "" "$root/Packages/SignalRingRTC" -Xlinker -map -Xlinker "$callmap"
callxpc="$app/Contents/XPCServices/SignalCalling.xpc"
mkdir -p "$callxpc/Contents/Resources"
cp "$root/Packages/SignalRingRTC/LICENSE-Opus.txt" "$callxpc/Contents/Resources/"
for notice in LICENSE-libwebp.txt LICENSE-libvpx.txt PATENTS-libvpx.txt; do
  cp "$root/Packages/SignalCodecs/Sources/VideoVP8/$notice" "$callxpc/Contents/Resources/"
done
for notice in LICENSE-go-vp9.txt NOTICE-go-vp9.txt; do
  cp "$root/Packages/SignalCodecs/Sources/VideoVP9/$notice" "$callxpc/Contents/Resources/"
done
xpc="$app/Contents/XPCServices/SignalMediaDecoder.xpc"
lpxpc="$app/Contents/XPCServices/SignalLinkPreviewParser.xpc"
# Everything runs under the hardened runtime. Ad-hoc signatures (the default) carry no Team ID,
# so library validation would refuse the bundled SQLCipher: the ad-hoc app adds the
# disable-library-validation entitlement (the rest of the hardened runtime stays: no DYLD_*
# injection, no unsigned executable memory, no debugger attach). With
# SEREIN_SIGN_IDENTITY set to an "Apple Development: …" (free Personal Team from Xcode →
# Settings → Accounts) or "Developer ID Application: …" identity, all code shares one Team ID
# and the exception is left out (`security find-identity -v -p codesigning` lists them).
# The XPC services use library validation with either signature.
hardened="--options runtime"
adhoc_ent=""
timestamp="--timestamp=none"
if [ "$sign" = "-" ]; then
  adhoc_ent='  <key>com.apple.security.cs.disable-library-validation</key><true/>'
# A Developer ID identity (given by name or by SHA-1 hash): notarisation needs a secure
# timestamp on every signature, the XPC services' included.
elif security find-identity -v -p codesigning | grep -F -- "$sign" | grep -q '"Developer ID Application'; then
  timestamp="--timestamp"
fi
hardened="$hardened $timestamp"
codesign --force --sign "$sign" $hardened "$app/Contents/Frameworks/SQLCipher.framework"
# The parser's child first (no entitlements): the service's signature seals it.
codesign --force --sign "$sign" $timestamp --options runtime "$parserxpc/Contents/MacOS/SignalMessageParserChild"
for name in $services; do
  codesign --force --sign "$sign" $timestamp --options runtime --entitlements "$pkg/.build/$name.entitlements" "$app/Contents/XPCServices/$name.xpc"
done
# Each process holds only its own parsers. Swift symbols name their module ($s<length><name>).
general_decoders='8ImagePNG|9ImageJPEG|8ImageGIF|9ImageWebP|8ImageBMP|9ImageTIFF|12ContainerMP4|9VideoH264|9VideoHEVC|8VideoAV1|9ImageHEIF|8AudioAAC|8AudioMP3|18SignalMediaDecoder'
decoders="$general_decoders|8VideoVP8|8VideoVP9"
web='8WebFetch|18LinkPreviewFetcher|9GifSearch|11UpdateCheck|9TUFClient'
links() {   # binary pattern message
  if nm "$1" | grep -E "\\\$s($2)" >/dev/null; then echo "error: $3" >&2; exit 1; fi
}
links "$xpc/Contents/MacOS/SignalMediaDecoder" "8HTMLMeta|17LinkPreviewParser|$web|16VoiceNoteService" "HTML parser, web client or recorder linked into the media decoder"
links "$lpxpc/Contents/MacOS/SignalLinkPreviewParser" "$decoders|$web" "media decoders or web client linked into the link-preview parser"
links "$app/Contents/XPCServices/SignalLinkPreviewFetcher.xpc/Contents/MacOS/SignalLinkPreviewFetcher" "$decoders|8HTMLMeta|9GifSearch|11UpdateCheck|9TUFClient" \
  "decoders, HTML parser or GIF search linked into the link-preview fetcher"
links "$app/Contents/XPCServices/SignalGifSearch.xpc/Contents/MacOS/SignalGifSearch" "$decoders|8HTMLMeta|18LinkPreviewFetcher|11UpdateCheck|9TUFClient" \
  "decoders, HTML parser, link-preview fetcher or update check linked into the GIF service"
links "$app/Contents/XPCServices/SignalUpdateChecker.xpc/Contents/MacOS/SignalUpdateChecker" "$decoders|8HTMLMeta|18LinkPreviewFetcher|9GifSearch|16VoiceNoteService|10SignalCore|15LibSignalClient" \
  "decoders, HTML parser, other web clients, recorder or SignalCore linked into the update checker"
# The voice-note encoder links the MP3 module (its encoder) and nothing else that reads media.
links "$app/Contents/XPCServices/SignalVoiceNoteEncoder.xpc/Contents/MacOS/SignalVoiceNoteEncoder" \
  "8VideoVP9|8VideoVP8|8ImagePNG|9ImageJPEG|8ImageGIF|9ImageWebP|8ImageBMP|9ImageTIFF|12ContainerMP4|9VideoH264|9VideoHEVC|8VideoAV1|9ImageHEIF|8AudioAAC|18SignalMediaDecoder|8HTMLMeta|$web" \
  "decoders, HTML parser or web client linked into the voice-note encoder"
# The calling service owns the Swift calling backend and its codecs. General media decoding,
# the web client, voice notes and SignalCore live in their respective processes.
links "$callxpc/Contents/MacOS/SignalCalling" "$general_decoders|8HTMLMeta|$web|16VoiceNoteService|10SignalCore|15LibSignalClient" \
  "decoders, HTML parser, web client, recorder or SignalCore linked into the calling service"
# The message parser and its child have no keys and no database: no SignalCore, libsignal, GRDB
# or SQLCipher, and nothing else that reads data.
for pbin in SignalMessageParser SignalMessageParserChild; do
  links "$parserxpc/Contents/MacOS/$pbin" "$decoders|8HTMLMeta|$web|16VoiceNoteService|10SignalCore|15LibSignalClient|4GRDB" \
    "decoders, web client, recorder, SignalCore, libsignal or the database linked into $pbin"
  if otool -L "$parserxpc/Contents/MacOS/$pbin" | grep -qiE 'sqlcipher|signal_ffi|ringrtc'; then
    echo "error: $pbin loads a native library" >&2; exit 1
  fi
  links "$parserxpc/Contents/MacOS/$pbin" "13RingRTCNative|11CallService|12SwiftCalling|26SwiftCallingServiceAdapter" "calling backend linked into $pbin"
done
# The child carries no entitlements at all (nothing to widen the sandbox it is started in).
if codesign -d --entitlements - "$parserxpc/Contents/MacOS/SignalMessageParserChild" 2>/dev/null | grep -q "<key>"; then
  echo "error: the parser child has entitlements" >&2; exit 1
fi
# The calling backend belongs in the calling service.
for name in SignalMediaDecoder SignalLinkPreviewParser SignalLinkPreviewFetcher SignalGifSearch SignalVoiceNoteEncoder SignalMessageParser SignalUpdateChecker; do
  links "$app/Contents/XPCServices/$name.xpc/Contents/MacOS/$name" "13RingRTCNative|11CallService|12SwiftCalling|26SwiftCallingServiceAdapter" "calling backend linked into $name"
done
# The app neither decodes nor fetches or parses web content, nor runs ringrtc or the recorder:
# every untrusted parse is in a service. (ImagePNG is the one exception: SignalUI's
# BundledImage decodes our own Resources/Images.)
links "$bin" "13RingRTCNative|11CallService|12SwiftCalling|26SwiftCallingServiceAdapter|16VoiceNoteService" "calling backend or recorder linked into the app binary"
links "$app/Contents/MacOS/Serein" "8VideoVP9|8VideoVP8|9ImageJPEG|8ImageGIF|9ImageWebP|8ImageBMP|9ImageTIFF|12ContainerMP4|9VideoH264|9VideoHEVC|8VideoAV1|9ImageHEIF|8AudioAAC|8AudioMP3|8HTMLMeta|$web" \
  "decoder or web-client symbols linked into the app binary"
# The local RingRTC test peer: only in QA builds, and only in the app (never the calling service).
peer_symbols='LocalCallLinkTestPeer|LocalCallTestPeerModel|testPeerFactory|CallTestPeerVideo|receiveLocalCallLinkMediaKey'
if nm "$callxpc/Contents/MacOS/SignalCalling" | grep -qE "$peer_symbols"; then
  echo "error: the call test peer is linked into the calling service" >&2; exit 1
fi
if [ -n "$qa_peer" ]; then
  nm "$bin" | grep -qE "$peer_symbols" || { echo "error: SEREIN_QA_CALL_PEER=1 but the app lacks the test peer" >&2; exit 1; }
  echo "build-app: QA build with the local RingRTC test peer (not for distribution)"
elif nm "$bin" | grep -qE "$peer_symbols"; then
  echo "error: the call test peer is linked into a shipping build" >&2; exit 1
fi
# Notification and call sounds (generated WAVs; UNNotificationSound looks in Library/Sounds).
[ -f "$pkg/Resources/Sounds/pop.wav" ] || "$root/Tools/gen-sounds.sh" >/dev/null
mkdir -p "$app/Contents/Library/Sounds"
cp "$pkg"/Resources/Sounds/*.wav "$app/Contents/Library/Sounds/"
# The update check (docs/updates.md), only in builds for the dmg channel: SEREIN_UPDATE_REPOSITORY
# (the TUF repository's base URL: https, ending in /, with metadata/ and targets/ under it) and
# SEREIN_UPDATE_ROOT (its trusted root.json, bundled as Resources/update-root.json). Optional:
# SEREIN_UPDATE_TARGET (the release manifest's target path) and SEREIN_UPDATE_DOWNLOAD_PREFIX
# (where disk images may come from). Without them the app never checks (MacPorts, local builds).
updates_plist=""
if [ -n "${SEREIN_UPDATE_REPOSITORY:-}" ]; then
  case "$SEREIN_UPDATE_REPOSITORY" in
    https://*/) ;;
    *) echo "error: SEREIN_UPDATE_REPOSITORY must be an https URL ending in /" >&2; exit 1 ;;
  esac
  update_root=${SEREIN_UPDATE_ROOT:-}
  [ -f "$update_root" ] || { echo "error: SEREIN_UPDATE_ROOT must name the repository's trusted root.json" >&2; exit 1; }
  cp "$update_root" "$app/Contents/Resources/update-root.json"
  updates_plist="  <key>SereinUpdates</key>
  <dict>
    <key>repository</key><string>$SEREIN_UPDATE_REPOSITORY</string>
    <key>target</key><string>${SEREIN_UPDATE_TARGET:-macos-arm64/stable.json}</string>
    <key>downloadPrefix</key><string>${SEREIN_UPDATE_DOWNLOAD_PREFIX:-https://github.com/DrWhax/serein/releases/download/}</string>
  </dict>"
fi
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>Serein</string>
  <key>CFBundleIdentifier</key><string>org.signalsafe.SignalSafe</string>
  <key>CFBundleName</key><string>Serein</string>
  <key>CFBundleDisplayName</key><string>Serein</string>
  <key>CFBundleIconFile</key><string>Serein</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>27.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.social-networking</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
$peers
$updates_plist
  <key>NSSupportsAutomaticTermination</key><false/>
  <!-- Upstream's usage strings (package.json mac.extendInfo), with the app's name. -->
  <key>NSCameraUsageDescription</key><string>Serein uses your camera for video calling.</string>
  <key>NSScreenCaptureUsageDescription</key><string>Serein shares the screen or window you choose with the people in your call.</string>
  <key>NSMicrophoneUsageDescription</key><string>Serein needs access to your microphone to make and receive phone calls and record voice messages.</string>
  <!-- Signal's own-CA hosts: ATS's system-trust check would reject Signal's private root, so it is
       lifted for exactly these hosts; HTTPClient still requires the chain to end at
       the pinned Signal root, and HTTPClient refuses http:// URLs and redirects. -->
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSExceptionDomains</key>
    <dict>
      <key>storage.signal.org</key>
      <dict>
        <key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
        <key>NSExceptionMinimumTLSVersion</key><string>TLSv1.2</string>
        <key>NSExceptionRequiresForwardSecrecy</key><true/>
      </dict>
      <key>cdn.signal.org</key>
      <dict>
        <key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
        <key>NSExceptionMinimumTLSVersion</key><string>TLSv1.2</string>
        <key>NSExceptionRequiresForwardSecrecy</key><true/>
      </dict>
      <key>cdn2.signal.org</key>
      <dict>
        <key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
        <key>NSExceptionMinimumTLSVersion</key><string>TLSv1.2</string>
        <key>NSExceptionRequiresForwardSecrecy</key><true/>
      </dict>
      <key>cdn3.signal.org</key>
      <dict>
        <key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
        <key>NSExceptionMinimumTLSVersion</key><string>TLSv1.2</string>
        <key>NSExceptionRequiresForwardSecrecy</key><true/>
      </dict>
      <key>sfu.voip.signal.org</key>
      <dict>
        <key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
        <key>NSExceptionMinimumTLSVersion</key><string>TLSv1.2</string>
        <key>NSExceptionRequiresForwardSecrecy</key><true/>
      </dict>
      <key>storage-staging.signal.org</key>
      <dict>
        <key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
        <key>NSExceptionMinimumTLSVersion</key><string>TLSv1.2</string>
        <key>NSExceptionRequiresForwardSecrecy</key><true/>
      </dict>
      <key>cdn-staging.signal.org</key>
      <dict>
        <key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
        <key>NSExceptionMinimumTLSVersion</key><string>TLSv1.2</string>
        <key>NSExceptionRequiresForwardSecrecy</key><true/>
      </dict>
      <key>cdn2-staging.signal.org</key>
      <dict>
        <key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
        <key>NSExceptionMinimumTLSVersion</key><string>TLSv1.2</string>
        <key>NSExceptionRequiresForwardSecrecy</key><true/>
      </dict>
      <key>cdn3-staging.signal.org</key>
      <dict>
        <key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
        <key>NSExceptionMinimumTLSVersion</key><string>TLSv1.2</string>
        <key>NSExceptionRequiresForwardSecrecy</key><true/>
      </dict>
      <key>sfu.staging.voip.signal.org</key>
      <dict>
        <key>NSExceptionAllowsInsecureHTTPLoads</key><true/>
        <key>NSExceptionMinimumTLSVersion</key><string>TLSv1.2</string>
        <key>NSExceptionRequiresForwardSecrecy</key><true/>
      </dict>
    </dict>
  </dict>
</dict>
</plist>
PLIST
# The app's data moves into its sandbox container on the first sandboxed launch (macOS reads
# Resources/container-migration.plist when it creates the container): the databases, their
# attachments and the preferences. The Keychain item holding the database key is unaffected.
cat > "$app/Contents/Resources/container-migration.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Move</key>
  <array>
    <string>${ApplicationSupport}/signal-safe</string>
    <string>${ApplicationSupport}/signal-safe-staging</string>
    <string>${Library}/Preferences/org.signalsafe.SignalSafe.plist</string>
  </array>
</dict>
</plist>
PLIST
plutil -lint -s "$app/Contents/Resources/container-migration.plist"
# The app: App Sandbox, network client, camera, the microphone entitlement (only so macOS asks on
# the services' behalf; Serein.sb denies the app the device), user-selected files, its crash
# reports read-only, and the Seatbelt rules of Sandbox/Serein.sb; it refuses to start without them.
appent="$pkg/.build/SignalSafe.entitlements"
"$root/Tools/sbpl-entitlements.sh" "$svcpkg/Sandbox/Serein.sb" "$adhoc_ent" > "$appent"
plutil -lint -s "$appent"
codesign --force --sign "$sign" $hardened --entitlements "$appent" "$app"
for target in "$app" $(for n in $services; do echo "$app/Contents/XPCServices/$n.xpc"; done); do
  codesign -d --entitlements - "$target" 2>/dev/null | grep -q "com.apple.security.app-sandbox" || { echo "error: $target not sandboxed" >&2; exit 1; }
  codesign -d --entitlements - "$target" 2>/dev/null | grep -q "com.apple.security.temporary-exception.sbpl" || { echo "error: $target lacks its Seatbelt profile" >&2; exit 1; }
done
python3 "$root/Tools/check-shipping-calling.py" "$app" --link-map "$callmap"
echo "$app"
