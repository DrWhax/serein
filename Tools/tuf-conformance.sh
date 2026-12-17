#!/bin/sh
# Runs the TUF conformance suite (theupdateframework/tuf-conformance, pinned below) against
# TUFClient through its CLI, serein-tuf. Expected failures (key types Serein does not use) are in
# Packages/SignalMediaService/Sources/serein-tuf/serein-tuf.xfails.
#
#   Tools/tuf-conformance.sh [pytest arguments]
#
# Needs python3 >= 3.11 (or uv) and network access the first time (the suite and its Python
# packages go to App/SignalSafe/.build/tuf-conformance). Without libfaketime, a stand-in passes
# the suite's fake time to serein-tuf as SEREIN_TUF_TIME.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
suite_rev=aaf31821bdf5f2e42f82c995275ebd31240bcf51
work="$root/App/SignalSafe/.build/tuf-conformance"
pkg="$root/Packages/SignalMediaService"
(cd "$pkg" && swift build --product serein-tuf)
bin="$(cd "$pkg" && swift build --show-bin-path)/serein-tuf"
cp "$pkg/Sources/serein-tuf/serein-tuf.xfails" "$bin.xfails"

mkdir -p "$work"
if [ ! -d "$work/suite/.git" ]; then
  git clone -q https://github.com/theupdateframework/tuf-conformance "$work/suite"
fi
git -C "$work/suite" fetch -q origin "$suite_rev" 2>/dev/null || true
git -C "$work/suite" checkout -q "$suite_rev"
if [ ! -x "$work/env/bin/python" ]; then
  if command -v uv >/dev/null; then
    uv venv -q --python 3.12 "$work/env"
    uv pip install -q --python "$work/env/bin/python" -e "$work/suite"
  else
    python3 -m venv "$work/env"
    "$work/env/bin/pip" install -q -e "$work/suite"
  fi
fi
if ! command -v faketime >/dev/null; then
  mkdir -p "$work/bin"
  cat > "$work/bin/faketime" <<'SH'
#!/bin/sh
t=$(python3 -I -c 'import sys,datetime; print(int(datetime.datetime.fromisoformat(sys.argv[1]).timestamp()))' "$1") || exit 1
shift
SEREIN_TUF_TIME=$t exec "$@"
SH
  chmod +x "$work/bin/faketime"
  PATH="$work/bin:$PATH"
fi
cd "$work/suite"
exec "$work/env/bin/python" -m pytest -q -p no:cacheprovider tuf_conformance --entrypoint "$bin" "$@"
