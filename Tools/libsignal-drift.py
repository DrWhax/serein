"""Replay pinned Desktop interoperability vectors with each stable libsignal Node binding.

This only compares observable outputs. The native Swift gitlink has a separate
build and conformance job. Comparison runs never edit either pin or fixture.
"""
import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
TOOLS = ROOT / "Tools/crypto-vectors"
FIXTURE = ROOT / "Packages/SignalCore/Tests/SignalCoreTests/Resources/Crypto/upstream-vectors.json"
CLIENT = "@signalapp/libsignal-client"
PIN = json.loads((TOOLS / "package.json").read_text())["dependencies"][CLIENT]
STABLE = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")


def version(value):
    if not STABLE.fullmatch(value):
        raise ValueError(f"expected stable client version, got {value!r}")
    return tuple(map(int, value.split(".")))


def pending(tags, pin):
    floor = version(pin)
    return sorted({v for v in tags if STABLE.fullmatch(v) and version(v) > floor}, key=version)


def changed(a, b):
    # Do not print vector data. The names alone identify cases to review.
    return sorted(k for k in a.keys() | b.keys() if k not in a or k not in b or
                  json.dumps(a[k], sort_keys=True) != json.dumps(b[k], sort_keys=True))


def run(args, cwd=ROOT):
    result = subprocess.run(args, cwd=cwd, text=True, capture_output=True, timeout=240)
    if result.returncode:
        raise ValueError(f"{args[0]} {args[1]} failed ({result.returncode}): {result.stderr[-650:]}")
    return result.stdout.strip()


def generate(client, offline):
    version(client)
    with tempfile.TemporaryDirectory(prefix="serein-interop-") as temp:
        root = Path(temp)
        work = root / "Tools/crypto-vectors"
        work.mkdir(parents=True)
        for path in [*TOOLS.glob("*.mjs"), TOOLS/"package.json", TOOLS/"package-lock.json"]:
            shutil.copyfile(path, work/path.name)
        (root/"Signal-Desktop").symlink_to(ROOT/"Signal-Desktop", target_is_directory=True)
        flags = ["--no-audit", "--no-fund", "--ignore-scripts"] + (["--offline"] if offline else [])
        run(["npm", "ci", *flags], work)
        if client != PIN:
            run(["npm", "install", "--no-save", "--save-exact", *flags, f"{CLIENT}@{client}"], work)
        installed = json.loads((work/"node_modules"/CLIENT/"package.json").read_text())["version"]
        if installed != client:
            raise ValueError(f"expected {client}, installed {installed}")
        target = work / "generated/compiled.std.js"
        target.parent.mkdir()
        run([str(work/"node_modules/.bin/protopiler"), "--module", "esm", "--output", str(target), "protos"],
            ROOT/"Signal-Desktop")
        run(["node", "--no-warnings", "--import", "./register.mjs", "generate.mjs", "actual.json"], work)
        return json.loads((work/"actual.json").read_text())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--client", action="append", help="Explicit stable version, repeatable")
    parser.add_argument("--report", type=Path, required=True)
    parser.add_argument("--offline", action="store_true", help="Require cached npm dependencies")
    args = parser.parse_args()
    report = dict(pin=PIN, baseline="error", releases=[])
    try:
        expected = json.loads(FIXTURE.read_text())
        commit = run(["git", "-C", "Signal-Desktop", "rev-parse", "HEAD"])
        if commit != expected["desktopCommit"]:
            raise ValueError("Desktop checkout differs from the fixture revision")
        report["desktop"] = commit
        diff = changed(expected, generate(PIN, args.offline))
        if diff:
            raise ValueError(f"baseline fixture mismatch: {diff}")
        report.update(baseline="matched", categories=len(expected) - 2)
        clients = args.client
        if not clients:
            flags = ["--offline"] if args.offline else []
            clients = pending(json.loads(run(["npm", "view", CLIENT, "versions", "--json", *flags])), PIN)
        for client in sorted(set(clients) - {PIN}, key=version):
            try:
                diff = changed(expected, generate(client, args.offline))
                row = dict(client=client, status="different" if diff else "matched", changed=diff)
            except (ValueError, OSError, KeyError, subprocess.SubprocessError) as error:
                row = dict(client=client, status="error", reason=str(error))
            report["releases"].append(row)
    except (ValueError, OSError, KeyError, subprocess.SubprocessError) as error:
        report["error"] = str(error)
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(report, sort_keys=True, indent=2) + "\n")
    print(json.dumps(report, sort_keys=True))
    return int("error" in report or any(r["status"] != "matched" for r in report["releases"]))


if __name__ == "__main__":
    raise SystemExit(main())
