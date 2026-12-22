"""Prove return values using an independent ARM64 decoder and CPU evaluator.

The linked checker supplies validated entry boundaries. This path reads the
original words again, including branch displacements, with no rewriting.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SYSTEM = ROOT / "Verification/System"
LOCK = SYSTEM / "arm64-reference.json"
PIN = json.loads(LOCK.read_text())
PROOF = SYSTEM / "Independent.lean"
CACHE = ROOT / ".build/arm64-reference" / PIN["commit"]
EXTRA = ("mayRequest", "promote", "profileKey", "edit", "deletion", "reaction", "receipt")
FINITE = ("acceptsTimer", "storageSharing", "profile", "mayPost", "resend", "viewOnce",
          "attachment", "identity", "response", *EXTRA)
TIMERS = ("localTimer", "remoteTimer")
ENTRIES = {n + s for n in (*FINITE, *TIMERS) for s in ("", "Body")} | {"editCopy","shared"}
ROOTS = {n + s + "_ok" for n in FINITE for s in ("", "Body")} | {"editCopy_ok","local_edges","remote_edges"}
COUNTS = {"localTimer": 1782, "remoteTimer": 32076}
AXIOMS = {"propext", "Classical.choice", "Quot.sound"}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def check_source(root):
    for name, expected in PIN["files"].items():
        if sha((root/name).read_bytes()) != expected:
            raise ValueError(f"ARM64 reference source mismatch: {name}")


def prepare():
    """Cache only verified source files. Never execute the dependency's build scripts."""
    if not CACHE.exists():
        CACHE.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=CACHE.parent) as tmp:
            dest = Path(tmp)/"source"
            repo = Path(tmp)/"upstream"
            def git(*args):
                subprocess.run(["git","-C",repo,*args], check=True, timeout=180)
            repo.mkdir()
            git("init", "-q")
            git("remote", "add", "origin", PIN["repository"])
            git("sparse-checkout", "set", "arm64-semantics/Arm64/Trusted/ISA", "arm64-semantics/AsmCore")
            git("fetch","--depth=1","--filter=blob:none","--no-tags","origin",PIN["commit"])
            git("checkout","--detach","-q",PIN["commit"])
            for name in PIN["files"]:
                target = dest/name
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(repo/"arm64-semantics"/name, target)
            check_source(dest)
            if not CACHE.exists():
                dest.rename(CACHE)
    check_source(CACHE)
    return CACHE


def extract(image, layout, functions, transitions):
    symbols = set()
    base, length, start, boundaries, _ = layout(image, extra_symbols=symbols)
    segments = {}
    occupied = set()
    def add(key, pc, count):
        if key in segments or key not in ENTRIES:
            raise ValueError(f"unexpected or duplicate ISA entry {key}")
        if count <= 0 or pc % 4 or pc not in boundaries or not base <= pc < pc+4*count <= base+length:
            raise ValueError("invalid ISA code range")
        slots = set(range(pc, pc+4*count, 4))
        if slots & occupied or pc < 0x10000:
            raise ValueError("overlap in ISA program or test stack")
        occupied.update(slots)
        words = struct.unpack_from(f"<{count}I", image, start+pc-base)
        segments[key] = [pc, *words]
    for f in functions + transitions:
        count = 1 if f.get("forwarded") else f["instructions"]
        body = f["specialized"] if "specialized" in f else "Tf4" in f["symbol"]
        add(f["name"] + ("Body" if body else ""), int(f["address"],16), count)
    # Include the additional generated Swift predicates, not just the original
    # seven. Function starts bound the ranges independently of symbol order.
    starts = sorted(boundaries)
    end = dict(zip(starts, starts[1:]))
    for name in EXTRA:
        prefix = f"_$s10SignalCore11TransitionsO{len(name)}{name}".encode()
        for label, pc in sorted(symbols):
            if not label.startswith(prefix):
                continue
            key = name + ("Body" if b"Tf4" in label else "")
            if key == "editBody" and key in segments:
                key = "editCopy"
            if pc not in end or not 0 < end[pc]-pc <= 256 or (end[pc]-pc) % 4:
                raise ValueError(f"unrecognized function extent {name}")
            add(key, pc, (end[pc]-pc)//4)
    # Swift merged two equal predicates into one unnamed leaf. Resolve only
    # the direct tail branch. The proof executes the branch itself as well.
    pc, word = segments["promote"]
    if word >> 26 != 5:
        raise ValueError("expected a direct promotion thunk")
    helper = pc + 4 * (((word & 0x3ffffff) ^ 0x2000000) - 0x2000000)
    if helper not in end or end[helper] - helper != 12:
        raise ValueError("unexpected shared predicate")
    add("shared", helper, 3)
    if segments.keys() != ENTRIES:
        raise ValueError(f"missing ISA entries {ENTRIES - segments.keys()}")
    return segments


def source(segments):
    # Only allow fixed names and unsigned integer literals into the generated module.
    if segments.keys() != ENTRIES:
        raise ValueError("invalid ISA inventory")
    lines = ["namespace LinkedImage"]
    for name, (address, *words) in sorted(segments.items()):
        if (type(address) is not int or not 0 <= address < 2**64 or not words
                or any(type(w) is not int or not 0 <= w < 2**32 for w in words)):
            raise ValueError("invalid instruction or address")
        lines.append(f"def {name} : Nat × List (BitVec 32) := ({address:#x}, [{', '.join(map(hex,words))}])")
    return "\n".join(lines + ["end LinkedImage", ""])


def audit(text):
    seen = {}
    for line in text.splitlines():
        m = re.fullmatch(r"'SereinISA\.(\w+)' depends on axioms: \[([^]]*)\]", line)
        if m:
            name, used = m.groups()
            if name in seen or not set(used.split(", ")) <= AXIOMS:
                raise ValueError(f"unexpected axiom or duplicate theorem: {line}")
            seen[name] = used.split(", ")
    if seen.keys() != ROOTS or "warning:" in text:
        raise ValueError(f"reference proof audit failed: {text[-1600:]}")
    for name, count in COUNTS.items():
        marker = f"timer {str(name == 'remoteTimer').lower()} {count}"
        if text.splitlines().count(marker) != 1:
            raise ValueError(f"missing reference execution: {marker}")
    return seen


def validate(evidence, segments):
    """Check the linked report against the current manifest and a fresh extraction."""
    if not isinstance(evidence, dict):
        raise ValueError("missing independent ISA report")
    roots = evidence.get("theorems")
    if (not isinstance(roots, dict) or roots.keys() != ROOTS or
            any(not isinstance(a, list) or not a or not set(a) <= AXIOMS for a in roots.values())):
        raise ValueError("unexpected ISA theorem or axiom")
    if (evidence.get("commit") != PIN["commit"] or evidence.get("manifest_sha256") != sha(LOCK.read_bytes())
            or evidence.get("proof_sha256") != sha(PROOF.read_bytes())
            or evidence.get("segments") != segments or evidence.get("timer_runs") != COUNTS
            or evidence.get("image_module_sha256") != sha(source(segments).encode())):
        raise ValueError("stale independent ISA evidence")


def verify(segments, self_test=False):
    cached = prepare()
    data = source(segments)
    env = os.environ.copy()
    env.pop("LEAN_PATH", None)
    env["PATH"] += os.pathsep + str(Path.home()/".elan/bin")
    with tempfile.TemporaryDirectory(prefix="serein-isa-") as tmp:
        work = Path(tmp)
        # Build just the 19 imported modules. Use the application's Lean toolchain
        # and fresh oleans, independent of the upstream Lake workspace.
        for name in PIN["files"]:
            target = work/name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(cached/name, target)
        check_source(work)
        shutil.copyfile(SYSTEM/"lean-toolchain", work/"lean-toolchain")
        (work/"lakefile.toml").write_text('name = "reference"\n[[lean_lib]]\nname = "AsmCore"\n'
                                         '[[lean_lib]]\nname = "Arm64"\n[[lean_lib]]\nname = "LinkedImage"\n')
        (work/"LinkedImage.lean").write_text(data)
        subprocess.run(["lake","build","Arm64.Trusted.ISA.Decode","Arm64.Trusted.ISA.Eval","LinkedImage"],
                       cwd=work,env=env,timeout=240,check=True)
        env["LEAN_PATH"] = str(work/".lake/build/lib/lean")
        result = subprocess.run(["lake","env","lean","-s","65536",PROOF.name], cwd=SYSTEM, env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=420)
        if result.returncode:
            raise ValueError(f"independent ISA proof failed:\n{result.stdout[-2500:]}")
        theorems = audit(result.stdout)
        if self_test:
            # Change the destination register of the first instruction in the
            # merged predicate. Only its callers can observe this altered copy.
            damaged = {k: list(v) for k,v in segments.items()}
            damaged["shared"][1] ^= 1
            (work/"LinkedImage.lean").write_text(source(damaged))
            subprocess.run(["lake","build","LinkedImage"], cwd=work, env=env, check=True, timeout=90)
            # Keep just the entry theorem under test. Building any other proof
            # or timing out cannot turn a failed control into a pass.
            text = PROOF.read_text()
            start = text.index("theorem promote_ok ")
            end = text.index("#print axioms promote_ok", start)
            control = work/"Control.lean"
            control.write_text(text[:text.index("theorem acceptsTimer_ok ")] + text[start:end] + "\nend SereinISA\n")
            test = subprocess.run(["lake","env","lean","-s","65536",control], cwd=SYSTEM, env=env,
                                  stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=90)
            if (not test.returncode or "error: Application type mismatch" not in test.stdout
                    or "Decisions.promote false true" not in test.stdout):
                raise ValueError(f"unexpected result for altered helper: {test.stdout[-1000:]}")
            print("Independent ARM64: altered shared helper rejected by Lean")
    return {"commit": PIN["commit"], "manifest_sha256": sha(LOCK.read_bytes()), "proof_sha256": sha(PROOF.read_bytes()),
            "image_module_sha256": sha(data.encode()), "segments": segments, "theorems": theorems, "timer_runs": COUNTS}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prepare", action="store_true", required=True)
    parser.parse_args()
    print(prepare())
