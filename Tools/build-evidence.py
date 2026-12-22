"""Produce deterministic input identities for local QA and release evidence."""
import hashlib
import json
import shutil
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]


def sha(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def digest(data):
    return hashlib.sha256(json.dumps(data, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def run(*args, cwd=ROOT):
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


def toolchain():
    # The Swift driver may write part of its version to stderr without a newline.
    swift = subprocess.check_output(["swiftc", "--version"], cwd=ROOT, stderr=subprocess.STDOUT, text=True).strip()
    lean = shutil.which("lean") or Path.home()/".elan/bin/lean"
    return {
        "swift": swift,
        "sdk": run("xcrun", "--sdk", "macosx", "--show-sdk-version"),
        "lean": run(lean, "--version", cwd=ROOT/"Verification/System"),
        "libsignal_rust": run("rustc", "--version", "--verbose", cwd=ROOT/"vendor/libsignal"),
        "ringrtc_rust": run("rustc", "--version", "--verbose", cwd=ROOT/"Packages/SignalRingRTC/rust"),
        "node": run("node", "--version"),
    }


def dependencies():
    deps = {}
    for dep in ["GRDB.swift","libsignal","ringrtc"]:
        path = ROOT / "vendor" / dep
        pin = run("git","rev-parse",":vendor/"+dep)
        record = {"pin":pin}
        if (path/".git").exists():
            head = run("git","rev-parse","HEAD",cwd=path)
            if head != pin:
                raise ValueError(f"unexpected {dep} checkout")
            diff = subprocess.check_output(["git","diff","--no-ext-diff","--binary","HEAD","--"], cwd=path)
            extra = run("git","ls-files","-o","--exclude-standard","-z",cwd=path).split("\0")
            record.update(checkout=head, patch_sha256=hashlib.sha256(diff).hexdigest(),
                          untracked_sha256=digest({p:sha(path/p) for p in extra if p and (path/p).is_file()}))
        deps[dep] = record
    return deps


def provenance():
    files = run("git", "ls-files", "-co", "--exclude-standard", "-z", "--",
                "Packages", "App", "Verification", "Tools").split("\0")
    def manifest(paths):
        return {name:sha(ROOT/name) for name in sorted(paths) if name and (ROOT/name).is_file()}
    audits = manifest(p for p in files if p.startswith("Verification/") and p.endswith("/audit-expected.txt"))
    lean = manifest(p for p in files if p.startswith("Verification/") and p.endswith(".lean"))
    generated = manifest(p for p in files if p.endswith(("/Transitions.generated.swift", "/VerifiedPolicy.generated.swift")))
    return dict(commit=run("git","rev-parse","HEAD"), tree=run("git","rev-parse","HEAD^{tree}"),
                source_sha256=digest(manifest(files)), audits=audits, generated=generated,
                assumptions_sha256=sha(ROOT/"Verification/assumptions.json"),
                correspondence_sha256=sha(ROOT/"Verification/System/correspondence.json"),
                desktop=json.loads((ROOT/"Verification/System/desktop-decisions.json").read_text())["commit"],
                dependencies=dependencies(), lean_sources=lean, toolchain=toolchain())
