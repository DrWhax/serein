"""Compare two stable Desktop tags without changing any Serein pins or fixtures."""
import argparse
import itertools
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
UP = runpy.run_path(str(ROOT / "Tools/check-upstream-desktop.py"))
DESKTOP = ROOT / "Signal-Desktop"
SYSTEM = ROOT / "Verification/System"
PIN = UP["PIN"].read_text().strip()


def git(*args):
    return subprocess.check_output(["git", "-C", DESKTOP, *args], text=True).strip()


def diff(left, right):
    if left.keys() != right.keys():
        raise ValueError("Desktop result categories changed")
    changed = {}
    for name in left:
        differences = [i for i,(a,b) in enumerate(itertools.zip_longest(left[name],right[name])) if a != b]
        if differences:
            changed[name] = {"count":len(differences), "first_index":differences[0]}
    return changed


def read(directory):
    result = {}
    for name in ("storage-merge", "desktop-decisions", "desktop-scenarios"):
        data = json.loads((directory / (name + ".json")).read_text())
        result.update({k:rows for k,rows in data.items() if k not in ("tag","commit")})
    return result


def compare(tag):
    # The baseline run also checks the checked-in fixtures byte for byte.
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        output = work/"Verification/System"
        output.mkdir(parents=True)
        for name, args in [("base", []), ("candidate", ["--candidate", tag, tmp])]:
            subprocess.run(["node", "Tools/upstream-storage-merge.mjs", *args], check=True, cwd=ROOT,
                           env=dict(os.environ, SEREIN_DESKTOP_HISTORIES=str(work/name)), timeout=180)
        a, b = read(SYSTEM), read(output)
        a["histories"], b["histories"] = [json.loads((work/name).read_text()) for name in ("base", "candidate")]
        return diff(a,b)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tag", help="Stable tag already fetched in Signal-Desktop")
    args = parser.parse_args()
    tag = args.tag or max(UP["stable_tags"](), key=UP["version"])
    if not UP["STABLE"].fullmatch(tag) or not UP["STABLE"].fullmatch(PIN):
        parser.error("expected stable release tags")
    if not args.tag:
        if UP["version"](tag) <= UP["version"](PIN):
            print(f"No newer stable tag than {PIN}")
            return 0
        if not (DESKTOP / ".git").exists():
            subprocess.run(["git","init","-q", DESKTOP], check=True)
        git("fetch", "--no-tags", "--depth=1", UP["UPSTREAM"]+".git",
            *[f"refs/tags/{x}:refs/tags/{x}" for x in (PIN, tag)])
    print(f"Desktop decision comparison {PIN} → {tag} ({git('rev-parse',tag+'^{commit}')})", flush=True)
    sources = set()
    for path in (ROOT/"Tools").glob("upstream-*.mjs"):
        sources.update("ts/"+p for p in re.findall(r"source\('([^']+\.ts)'\)",path.read_text()))
    sources.update(["ts/models/conversations.preload.ts","ts/services/storageRecordOps.preload.ts"])
    changed = git("diff", "--name-only", PIN, tag, "--", *sorted(sources)).splitlines()
    print("Changed decision sources", json.dumps(changed), flush=True)
    changes = compare(tag)
    print("Changed decisions", json.dumps(changes,sort_keys=True))
    if changes:
        print("Review the differing decisions before updating the pin.")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
