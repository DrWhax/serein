#!/bin/sh
# A loopback-only upstream admission fixture. The patch enables endorsement
# delivery on the pinned backend's development HTTP path. No production keys.
set -eu
cd "$(dirname "$0")/.."
root=$PWD
pin=8718215e64a7259e88d9731a24491664ed0e0532
qa="$root/.build/qa"
mkdir -p "$qa"
if [ -z "${SEREIN_TEST_SFU_ENDORSEMENT_BINARY:-}" ]; then
  src="$qa/upstream-sfu-$pin"
  patch="$root/Tools/calling-sfu/deliver-test-endorsements.patch"
  if [ ! -e "$src" ]; then git init -q "$src"; fi
  if ! git -C "$src" rev-parse --verify HEAD >/dev/null 2>&1; then
    git -C "$src" fetch --no-tags --depth=1 https://github.com/signalapp/Signal-Calling-Service.git "$pin"
    git -C "$src" checkout --detach "$pin"
  fi
  test "$(git -C "$src" rev-parse HEAD)" = "$pin" || { echo "unexpected SFU revision" >&2; exit 1; }
  if git -C "$src" diff --quiet HEAD; then git -C "$src" apply "$patch"; fi
  # Compare the exact patched tree with a temporary index, without modifying
  # the fixture's real index or discarding local edits.
  index=$(mktemp -d)
  trap 'rm -rf "$index"' EXIT
  (
    export GIT_INDEX_FILE="$index/expected"
    cd "$src"
    git read-tree "$pin"
    git apply --cached "$patch"
    git diff --quiet || { echo "unexpected SFU source changes" >&2; exit 1; }
    test -z "$(git ls-files -o --exclude-standard)" || { echo "untracked SFU input" >&2; exit 1; }
    unset GIT_INDEX_FILE
    CARGO_PROFILE_DEV_DEBUG=0 CARGO_INCREMENTAL=0 cargo build --locked --bin calling_backend -j 5
  )
  export SEREIN_TEST_SFU_ENDORSEMENT_BINARY="$src/target/debug/calling_backend"
  echo "SFU $pin with the repository's test delivery patch"
fi
Tools/with-calling-sfu.py --endorsements sh -ec '
  run_test() {
    package=$1 name=$2
    log=".build/qa/$name.log"
    swift test --package-path "$package" -c release --enable-testable-imports --filter "$name" >"$log" 2>&1 ||
      { tail -50 "$log"; exit 1; }
    grep -F "$name() passed" "$log" || { echo "Missing or skipped: $name" >&2; exit 1; }
  }
  run_test Packages/SignalRingRTC approveRemoveDenyAndBlockInTheSFU
  test -s "$SEREIN_TEST_SFU_ENDORSEMENTS"
  run_test Packages/SignalCore verifiesUpstreamSFUAdmissionEndorsements
  cp "$SEREIN_TEST_SFU_ENDORSEMENTS" .build/qa/sfu-admission-verified.json
'
