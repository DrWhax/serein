"""Compare stable Desktop releases without changing any Serein pins or fixtures."""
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


def diff(left, right, *, examples=False):
    if left.keys() != right.keys():
        raise ValueError("Desktop result categories changed")
    changed = {}
    for name in left:
        missing = object()
        differences = [i for i,(a,b) in enumerate(itertools.zip_longest(left[name],right[name],fillvalue=missing)) if a != b]
        if differences:
            changed[name] = {"count":len(differences), "first_index":differences[0]}
            if examples:
                i = differences[0]
                for key, rows in (("pinned",left[name]), ("candidate",right[name])):
                    changed[name][key] = rows[i] if i < len(rows) else {"missing":True}
    return changed


def read(directory):
    result = {}
    for name in ("storage-merge", "desktop-decisions", "desktop-scenarios", "desktop-authority", "desktop-ranges",
                 "desktop-profiles", "desktop-delivery", "desktop-acknowledgements", "desktop-linked-sync"):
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
        return diff(a,b,examples=True)


def pending(tags, pin):
    return sorted({t for t in tags if UP["STABLE"].fullmatch(t) and UP["version"](t) > UP["version"](pin)},
                  key=UP["version"])


def inspect_tag(tag):
    commit = git("rev-parse",tag+"^{commit}")
    print(f"Desktop decision comparison {PIN} → {tag} ({commit})", flush=True)
    sources = set()
    for path in (ROOT/"Tools").glob("upstream-*.mjs"):
        sources.update("ts/"+p for p in re.findall(r"source\('([^']+\.ts)'\)",path.read_text()))
    sources.update(["ts/models/conversations.preload.ts","ts/services/storageRecordOps.preload.ts"])
    changed = git("diff", "--name-only", PIN, tag, "--", *sorted(sources)).splitlines()
    changed += git("diff", "--name-only", PIN, tag, "--", "ts/types/BodyRange.std.ts", "protos/SignalService.proto",
                   "ts/types/NotificationProfile.std.ts").splitlines()
    changes = compare(tag)
    print("Changed decision sources", json.dumps(changed))
    print("Changed decisions", json.dumps(changes,sort_keys=True))
    return dict(tag=tag,commit=commit,sources=changed,changes=changes,
                status="different" if changes else "matched")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tag",action="append",help="Compare a locally fetched stable tag (repeatable)")
    parser.add_argument("--report",type=Path,help="Write structured results for all releases checked")
    args = parser.parse_args()
    if not UP["STABLE"].fullmatch(PIN) or any(not UP["STABLE"].fullmatch(t) for t in args.tag or []):
        parser.error("expected stable release tags")
    tags = sorted(set(args.tag),key=UP["version"]) if args.tag else pending(UP["stable_tags"](),PIN)
    if tags and not args.tag:
        if not (DESKTOP / ".git").exists():
            subprocess.run(["git","init","-q", DESKTOP], check=True)
        git("fetch","--no-tags","--depth=1", UP["UPSTREAM"]+".git",
            *[f"refs/tags/{x}:refs/tags/{x}" for x in [PIN,*tags]])
    if not tags:
        print(f"No newer stable tag than {PIN}")
    results = []
    for tag in tags:
        try:
            results.append(inspect_tag(tag))
        except (ValueError, OSError, subprocess.SubprocessError) as exc:
            print(f"Cannot compare {tag}: {exc}")
            results.append(dict(tag=tag,status="error",reason=str(exc)))
    if args.report:
        args.report.parent.mkdir(parents=True,exist_ok=True)
        args.report.write_text(json.dumps(dict(pin=PIN, releases=results),indent=2,sort_keys=True)+"\n")
    return int(any(r["status"] != "matched" for r in results))


if __name__ == "__main__":
    raise SystemExit(main())
