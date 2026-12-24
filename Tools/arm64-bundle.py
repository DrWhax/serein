"""Export or independently replay a verification bundle for a signed Serein executable."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
SYSTEM = ROOT / "Verification/System"
TOOLS = ["arm64-bundle.py", "check-independent-isa.py", "check-linked-policies.py",
         "check-policy-arm64.py", "check-transitions.py"]
INSTRUCTIONS = """Serein ARM64 evidence

Obtain the archive and its digest from a trusted source. Verify the archive
before running its contents. File checksums detect corruption, not authorship.
Install Python 3.11+ and the exact Lean
toolchain named by Verification/System/lean-toolchain (including Lake).
With the standalone verify-release.py from a trusted release, run

  python3 -I verify-release.py --sha256 DIGEST archive.zip /path/to/Serein.app

Or unpack the verified archive into a writable directory and run

  python3 -I Tools/arm64-bundle.py replay /path/to/Serein.app

Alternatively supply the extracted Contents/MacOS/Serein executable.
No Git checkout, linker map, Swift compiler or network access is required
after installing the tools. On macOS, app paths also receive a codesign
check. A bare executable is identified by its SHA-256 digest.

Replay extracts the instructions again from the supplied executable, builds
the supplied pinned reference sources and Lean models, regenerates the
symbolic timer paths, checks the theorem audits and reproduces the reference
results. The recorded Apple Silicon outputs are compared by digest. Replay
does not repeat the native run, authenticate the publisher or reproduce the
entire release QA suite. See Verification/System/README.md for the scopes.
The reference sources in Reference/ are unmodified Google DeepMind
code-verification modules distributed under Reference/LICENSE.
"""


def sha(data):
    return hashlib.sha256(data).hexdigest()


def read_binary(path):
    if path.is_dir():
        if sys.platform == "darwin":
            subprocess.run(["codesign","--verify","--strict",path],check=True)
        path = path / "Contents/MacOS/Serein"
    return path.read_bytes()


def sources():
    packages = json.loads((SYSTEM/"lake-manifest.json").read_text())["packages"]
    for name in ["System", *[p["name"] for p in packages]]:
        folder = ROOT/"Verification"/name
        for file in ["lakefile.toml","lean-toolchain","lake-manifest.json"]:
            yield folder/file
        yield from folder.glob("*.lean")
        yield from (folder/name).rglob("*.lean")
    for tool in TOOLS:
        yield ROOT/"Tools"/tool
    yield ROOT/"LICENSE"
    yield SYSTEM/"arm64-reference.json"
    yield SYSTEM/"README.md"


def export(path, linked):
    isa = runpy.run_path(str(ROOT/"Tools/check-independent-isa.py"))
    cached = isa["prepare"]()
    files = {str(f.relative_to(ROOT)):f.read_bytes() for f in sources()}
    for name in isa["PIN"]["files"]:
        files["Reference/"+name] = (cached/name).read_bytes()
    files["README.txt"] = INSTRUCTIONS.encode()
    files["linked.json"] = (json.dumps(linked,sort_keys=True,indent=2)+"\n").encode()
    files["manifest.json"] = (json.dumps({k:sha(v) for k,v in files.items()},sort_keys=True,indent=2)+"\n").encode()
    path.parent.mkdir(exist_ok=True,parents=True)
    with zipfile.ZipFile(path,"w") as archive:
        for name,data in sorted(files.items()):
            archive.writestr(zipfile.ZipInfo(name),data,compress_type=zipfile.ZIP_DEFLATED)
    digest = sha(path.read_bytes())
    path.with_suffix(".zip.sha256").write_text(f"{digest}  {path.name}\n")
    verifier = path.parent/"verify-release.py"
    if verifier.resolve() != (ROOT/"Tools/verify-release.py").resolve():
        shutil.copyfile(ROOT/"Tools/verify-release.py",verifier)
    return digest


def verify_tree(root):
    expected = json.loads((root/"manifest.json").read_text())
    for name, checksum in expected.items():
        path = root/name
        if not path.resolve().is_relative_to(root.resolve()) or path.is_symlink() or sha(path.read_bytes()) != checksum:
            raise ValueError(f"bundle file mismatch: {name}")
    return expected


def changes(old, new):
    """Keep address-only relocations distinct from changes to linked words."""
    result = {}
    for name in sorted(old.keys() | new.keys()):
        if name not in old:
            result[name] = "added"
        elif name not in new:
            result[name] = "removed"
        elif old[name][1:] != new[name][1:]:
            result[name] = "words"
        elif old[name][0] != new[name][0]:
            result[name] = "address"
    return result


def check(path, replay, review=None, baseline=None):
    # Rebuild from source only. Do not reuse oleans, environment overrides
    # or artifacts left by a previous verification.
    with tempfile.TemporaryDirectory(prefix="serein-replay-") as tmp:
        work = Path(tmp)
        if replay:
            names = verify_tree(ROOT)
            linked = json.loads((ROOT/"linked.json").read_text())
            if linked["sha256"] != sha(path):
                raise ValueError("supplied binary differs from the checked executable")
        else:
            names = [str(p.relative_to(ROOT)) for p in sources()]
        for name in names:
            item = Path(name)
            if not item.parts or item.parts[0] not in ("Verification","Reference","Tools"):
                continue
            dest = work/item
            dest.parent.mkdir(parents=True,exist_ok=True)
            shutil.copyfile(ROOT/item,dest)
        isa = runpy.run_path(str(work/"Tools/check-independent-isa.py"))
        checker = runpy.run_path(str(work/"Tools/check-linked-policies.py"))
        segments = isa["from_binary"](path,checker)
        if review is not None:
            review["ranges"] = len(segments)
            if baseline:
                previous = json.loads(baseline.read_text())
                review["baseline_sha256"] = previous["sha256"]
                review["changes"] = changes(previous["independent_isa"]["segments"],segments)
        if replay:
            isa["validate"](linked["independent_isa"],segments)
            cached = work/"Reference"
        else:
            cached = runpy.run_path(str(ROOT/"Tools/check-independent-isa.py"))["prepare"]()
        isa["check_source"](cached)
        # Give the isolated runner only the checked source files.
        shutil.copytree(cached,isa["CACHE"])
        env = os.environ.copy()
        env.pop("LEAN_PATH",None)
        env["PATH"] += os.pathsep + str(Path.home()/".elan/bin")
        subprocess.run(["lake","build","System.Transitions","System.Decisions","System.Representation",
                        "System.BoundarySyntax","System.Adapters","System.CollectionSyntax","System.SessionPolicy"],
                       cwd=work/"Verification/System",env=env,check=True,timeout=480)
        compilers = linked["compilers"] if replay else []
        if replay:
            checker["TYPED"]["validate_matrix"](compilers)
        result = isa["verify"](segments, compilers=compilers, review=review)
        isa["validate"](result,segments)
        if replay and result != linked["independent_isa"]:
            raise ValueError("regenerated ARM64 evidence differs")
        return result


def candidate(data, output, baseline=None, reason=None):
    result = {"review_only":True, "sha256":sha(data), "trigger":reason}
    try:
        result["reference"] = check(data,False,review=result,baseline=baseline)
        result["status"] = "proved"
    except (OSError, ValueError, TypeError, KeyError, IndexError, subprocess.SubprocessError) as error:
        result.update(status="review required",error=str(error)[-2400:])
    output.parent.mkdir(parents=True,exist_ok=True)
    with output.open("x") as f:
        json.dump(result,f,sort_keys=True,indent=2)
        f.write("\n")
    print(f"Candidate {result['status']}: {output}. No release credit.")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="mode",required=True)
    sub.add_parser("replay").add_argument("binary",type=Path)
    regen = sub.add_parser("regenerate",help="review a compatible new build without changing the pinned reference")
    regen.add_argument("binary",type=Path)
    regen.add_argument("--output",type=Path,required=True)
    regen.add_argument("--baseline",type=Path,help="Previous linked report for comparison")
    args = parser.parse_args()
    data = read_binary(args.binary)
    if args.mode == "replay":
        check(data,True)
        print("Independent replay passed for",sha(data))
    else:
        result = candidate(data,args.output,args.baseline)
        if result["status"] != "proved":
            raise SystemExit(result["error"])


if __name__ == "__main__":
    main()
