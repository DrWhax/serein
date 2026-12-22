#!/bin/sh
# Builds the disk image for a release tag and attaches it, with its SHA-256, to the GitHub
# release. Run by hand, or by .github/workflows/release-binary.yml when started manually:
#
#   Tools/release-binary.sh v0.2.2              build dist/Serein-0.2.2.dmg and upload it
#   Tools/release-binary.sh v0.2.2 --no-upload  build only
#
# Nothing is built before the security QA has passed on exactly this commit (Tools/release-qa.py gate;
# run Tools/qa.sh --for-release). There is no way around it here: a build for trying something
# out is Tools/make-installer.sh.
#
# Signing follows Tools/make-installer.sh: ad-hoc unless SIGNALSAFE_SIGN_IDENTITY is set (an
# ad-hoc build opens on other Macs only after `xattr -dr com.apple.quarantine Serein.app`);
# NOTARY_PROFILE also notarises. Uploading needs gh authenticated (GH_TOKEN in Actions).
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tag=${1:?usage: Tools/release-binary.sh <tag> [--no-upload]}
upload=1
[ "${2:-}" = "--no-upload" ] && upload=0
version=${tag#v}

built=$(cat "$root/App/SignalSafe/VERSION")
if [ "$built" != "$version" ]; then
  echo "error: tag $tag, but Tools/build-app.sh builds version $built; update App/SignalSafe/VERSION first" >&2
  exit 1
fi
# Build what the tag points at, not uncommitted work (vendor/ patches are build-app's own).
if git -C "$root" rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
  if [ "$(git -C "$root" rev-parse HEAD)" != "$(git -C "$root" rev-parse "$tag^{commit}")" ]; then
    echo "error: HEAD is not $tag; check it out first" >&2
    exit 1
  fi
fi
if [ -n "$(git -C "$root" status --porcelain --untracked-files=no -- . ':!vendor')" ]; then
  echo "error: the working tree has uncommitted changes" >&2
  exit 1
fi

python3 "$root/Tools/release-qa.py" gate

SEREIN_LINKED_REPORT="$root/dist/Serein-$version.linked.json" "$root/Tools/make-installer.sh"
# The build itself must not have changed what was checked.
python3 "$root/Tools/release-qa.py" gate >/dev/null
dmg="$root/dist/Serein-$version.dmg"
[ -f "$dmg" ] || { echo "error: $dmg was not built" >&2; exit 1; }
(cd "$root/dist" && shasum -a 256 "Serein-$version.dmg" > "Serein-$version.dmg.sha256")
cat "$dmg.sha256"

# Local release evidence only. The published assets remain the DMG and checksum.
python3 "$root/Tools/verification-dashboard.py" --release --output "$root/dist/Serein-$version.verification" \
  --linked "$root/dist/Serein-$version.linked.json" --app "$root/App/SignalSafe/.build/Serein.app" --installer "$dmg"

if [ "$upload" = 1 ]; then
  gh release upload "$tag" "$dmg" "$dmg.sha256" --clobber
  echo "release-binary: attached Serein-$version.dmg to $tag"
fi
