#!/bin/sh
# Writes the release manifest for a disk image into a checkout of the TUF repository
# (docs/updates.md, "Release process"), as the target the app checks:
#
#   SEREIN_TUF_REPO=../serein-tuf Tools/update-manifest.sh v0.3.0
#
# writes $SEREIN_TUF_REPO/targets/macos-arm64/stable.json for dist/Serein-0.3.0.dmg, which
# Tools/release-binary.sh has built and uploaded to the GitHub release. Then, in the TUF
# repository: commit on a signing-event branch (sign/<name>), push, and sign with
# `tuf-on-ci-sign sign/<name>` (YubiKey); merging publishes it.
#   SEREIN_UPDATE_TARGET          target path (default macos-arm64/stable.json)
#   SEREIN_UPDATE_DOWNLOAD_PREFIX where the image is downloaded from
#                                 (default https://github.com/DrWhax/serein/releases/download/)
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tag=${1:?usage: SEREIN_TUF_REPO=<tuf repository checkout> Tools/update-manifest.sh <tag>}
repo=${SEREIN_TUF_REPO:?set SEREIN_TUF_REPO to the TUF repository checkout}
version=${tag#v}
target=${SEREIN_UPDATE_TARGET:-macos-arm64/stable.json}
prefix=${SEREIN_UPDATE_DOWNLOAD_PREFIX:-https://github.com/DrWhax/serein/releases/download/}
dmg="$root/dist/Serein-$version.dmg"
[ -f "$dmg" ] || { echo "error: $dmg not found (Tools/release-binary.sh $tag first)" >&2; exit 1; }
[ "$(cat "$root/App/SignalSafe/VERSION")" = "$version" ] || { echo "error: App/SignalSafe/VERSION is not $version" >&2; exit 1; }
[ -d "$repo/targets" ] || { echo "error: $repo has no targets/ (not a tuf-on-ci repository?)" >&2; exit 1; }
mkdir -p "$(dirname "$repo/targets/$target")"
python3 -I - "$dmg" "$version" "$prefix$tag/Serein-$version.dmg" "https://github.com/DrWhax/serein/releases/tag/$tag" "$repo/targets/$target" <<'PY'
import hashlib, json, os, sys
dmg, version, url, notes, out = sys.argv[1:]
data = open(dmg, "rb").read()
manifest = {"version": version, "minimumSystemVersion": "27.0", "url": url, "length": len(data),
            "sha256": hashlib.sha256(data).hexdigest(), "releaseNotes": notes}
with open(out, "w") as f:
    json.dump(manifest, f, indent=2, sort_keys=True)
    f.write("\n")
print(json.dumps(manifest, indent=2, sort_keys=True))
PY
echo "update-manifest: wrote $repo/targets/$target"
