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
PATHS = SYSTEM / "TimerPaths.lean"
FRAMES = SYSTEM / "Frames.lean"
SIMULATION = SYSTEM / "Simulation.lean"
SIM_ROOTS = {"paired", "next_step", "simulate", "all_linked"}
EXECUTION = SYSTEM / "Execution.lean"
EXEC_ROOTS = {"safe_pair", "valid_step", "computed", "same_step", "entries", "lockstep",
              "all_entries_safe", "time_safe", "edit_normal", "independent", "fault_free", "arbitrary_bytes"}
FRAME_ROOTS = {"all_entries","confined","restored","wrapper_save","wrapper_restore","wrapper_words","remote_words",
               "arithmetic_refines", "flag_effect", "flag_state", "branch_choices", "call_return"}
COMPLETE = SYSTEM / "EndToEnd.lean"
COMPLETE_ROOTS = {"fields", "decode_result", "complete", "aligned_stack", "stack_refines"}
SIZE_PROOF = SYSTEM / "CompilerProbe.lean"
SIZE_NAMES = {"identity": "sizeIdentity", "response": "sizeResponse", "localTimer": "sizeLocalTimer"}
SIZE_TIMERS = {"localTimer":"localTimerBody", "remoteTimer":"remoteTimerBody",
               "acceptsTimer":"acceptsTimer", "acceptsTimerBody":"acceptsTimerBody"}
GENERATOR = SYSTEM / "TracePaths.lean"
PATH_NAMES = {f"{k}p{i}" for k in ("l","r") for i in range(4)}
PATH_ROOTS = {
    "paths_linked","branch_eq","follows","local_all","remote_all","local_spec","remote_spec",
    "local_frame","remote_frame","local0","local1","local2","local3","remote0",
    "remote1N","remote1S","remote2N","remote2S","remote3N","remote3S",
}
CACHE = ROOT / ".build/arm64-reference" / PIN["commit"]
EXTRA = ("mayRequest", "promote", "profileKey", "edit", "deletion", "reaction", "receipt", "acceptsLinkedSync",
         "reviewIdentity","submitIdentity","senderGeneration","storyAudience","manifestBase")
FINITE = ("acceptsTimer", "storageSharing", "profile", "mayPost", "resend", "viewOnce",
          "attachment", "identity", "response", *EXTRA)
TIMERS = ("localTimer", "remoteTimer")
ADAPTERS = ("deletion", "reaction", "receipt", "profile", "response", "reviewIdentity", "submitIdentity", "profileAction")
HANDWRITTEN = {
    "transcriptAdapter": b"_$s10SignalCore13DeliveryRulesO10transcript",
    "visibleAdapter": b"_$s10SignalCore13DeliveryRulesO7visible",
    "acceptAdapter": b"_$s10SignalCore13DeliveryRulesO6accept",
    "mirrorAdapter": b"_$s10SignalCore13DeliveryRulesO6mirror",
    "retryAdapter": b"_$s10SignalCore13DeliveryRulesO5retry",
    "publishAdapter": b"_$s10SignalCore13DeliveryRulesO7publish",
    "fitsAdapter": b"_$s10SignalCore16MessageBodyRangeV4fits",
    "muteAdapter": b"_$s10SignalCore12StorageLocalO11muteToProto",
    "fromFlagAdapter": b"_$s10SignalCore12StorageLocalO16fromOptionalBool",
    "toFlagAdapter": b"_$s10SignalCore12StorageLocalO14toOptionalBool",
    "noticeAdapter": b"_$s16SignalSafeSystem19NotificationContentO9showsBody",
}
ENTRIES = {n + s for n in (*FINITE, *TIMERS) for s in ("", "Body")} | {"editCopy","shared","editCaller"}
ENTRIES.update(n + "Caller" for n in ADAPTERS)
ENTRIES.update(HANDWRITTEN)
ROOTS = {n + s + "_ok" for n in FINITE for s in ("", "Body")} | {"editCopy_ok","local_edges","remote_edges","caller_ok"}
ROOTS.update(n + "Caller_ok" for n in ADAPTERS)
ROOTS.add("profileComposition_ok")
ROOTS.update(n + "_ok" for n in HANDWRITTEN)
COUNTS = {"localTimer": 1782, "remoteTimer": 32076}
AXIOMS = {"propext", "Classical.choice", "Quot.sound"}
MIN_ARM64_RESULTS = 121
PROOF_GROUPS = ("paths", "frame", "simulation", "execution", "complete")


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
    caller, = [pc for label,pc in symbols if label ==
               b"_$s10SignalCore17MessageEditPolicyO7allowed8outgoing7deleted3sms4poll7hasBody10noteToSelf6sentAt3nowS2b_S5bs5Int64VANtFZ"]
    if caller not in end or not 0 < end[caller]-caller <= 256 or (end[caller]-caller) % 4:
        raise ValueError("unknown edit caller extent")
    add("editCaller", caller, (end[caller]-caller)//4)
    for name in ADAPTERS:
        prefix = f"_$s10SignalCore13PolicyAdapterO{len(name)}{name}".encode()
        pc, = [pc for label, pc in symbols if label.startswith(prefix)]
        if pc not in end or not 0 < end[pc]-pc <= 256 or (end[pc]-pc) % 4:
            raise ValueError(f"unknown adapter extent {name}")
        add(name + "Caller", pc, (end[pc]-pc)//4)
    for name, prefix in HANDWRITTEN.items():
        matches = [pc for label, pc in symbols if label.startswith(prefix)]
        if len(matches) != 1 or matches[0] not in end:
            raise ValueError(f"missing or ambiguous handwritten adapter {name}")
        pc = matches[0]
        if not 0 < end[pc]-pc <= 256 or (end[pc]-pc) % 4:
            raise ValueError(f"unexpected handwritten adapter extent {name}")
        add(name,pc,(end[pc]-pc)//4)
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
    # Swift merges three equal predicates. The promotion and receipt
    # wrappers can also forward through the sync entry. Lean fetches
    # every branch at its original address, including that extra hop.
    pc, word = segments["acceptsLinkedSync"]
    if word >> 26 != 5:
        raise ValueError("expected a direct linked-sync thunk")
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


def from_binary(image, checker):
    """Independent extraction for replay and new compiler layouts, without
    requiring a build directory, an old disassembly or a linker map."""
    layout = checker["layout"]
    _, _, _, boundaries, symbols = layout(image)
    starts = sorted(boundaries)
    end = dict(zip(starts, starts[1:]))
    leaves, typed = [], []
    prefix = checker["TYPED"]["PREFIX"]
    for label, pc in symbols.items():
        if label.endswith(b"Ma"):
            continue
        if pc not in end or end[pc] - pc > 512 or (end[pc]-pc) % 4:
            raise ValueError(f"unexpected code boundary at {pc:#x}")
        size = (end[pc] - pc)//4
        base, _, suffix = label.partition(b"Tf4")
        if suffix and not re.fullmatch(b"n+d_n",suffix):
            raise ValueError(f"unknown specialization {label!r}")
        if base in checker["NAMES"]:
            leaves.append(dict(name=checker["NAMES"][base], symbol=label.decode(),
                               instructions=size,address=hex(pc)))
        else:
            name, = [n for n in checker["TYPED"]["TYPED"] if label.startswith(prefix+f"{len(n)}{n}".encode())]
            typed.append(dict(name=name,specialized=bool(suffix),instructions=size,address=hex(pc)))
    return extract(image, layout, leaves, typed)


def proof_roots(text, namespace, required):
    seen = {}
    for line in text.splitlines():
        m = re.fullmatch(rf"'{namespace}\.(\w+)' depends on axioms: \[([^]]*)\]", line)
        if m:
            name, used = m.groups()
            if name in seen or not set(used.split(", ")) <= AXIOMS:
                raise ValueError(f"unexpected axiom or duplicate theorem: {line}")
            seen[name] = used.split(", ")
    if seen.keys() != required or "warning:" in text:
        raise ValueError(f"reference proof audit failed: {text[-1600:]}")
    return seen


def audit(text, reuse=None, timers=False):
    reuse = reuse or {}
    seen = reuse | proof_roots(text, "SereinISA", ROOTS - reuse.keys())
    if timers:
        return seen
    for name, count in COUNTS.items():
        marker = f"timer {str(name == 'remoteTimer').lower()} {count}"
        if text.splitlines().count(marker) != 1:
            raise ValueError(f"missing reference execution: {marker}")
    return seen


def timer_source(trace):
    """The trace generator supplies data only. Lean rechecks fetch and decode."""
    steps = {k:[] for k in PATH_NAMES}
    for line in trace.splitlines():
        fields = line.split(" ",3)
        if len(fields) != 4:
            raise ValueError("invalid timer trace")
        prefix, path, pc, instruction = fields
        if (prefix != "path" or path not in steps or not re.fullmatch("[0-9]+",pc) or int(pc) >= 2**64
                or not re.fullmatch(r"Arm64\.Instr\.[A-Za-z0-9]+ [a-zA-Z0-9_.#() ]+",instruction)
                or not all(re.fullmatch(r"(?:Arm64|AsmCore)(?:\.\w+)+|0x[0-9a-f]+#\d+|\d+|true|false", token)
                           for token in instruction.replace("("," ").replace(")"," ").split())):
            raise ValueError(f"unrecognized decoded step {line}")
        steps[path].append(f"({pc}, {instruction})")
    if not all(0 < len(v) <= 64 for v in steps.values()):
        raise ValueError("incomplete timer paths")
    data = "\n".join(f"def {name} : List Step := [{', '.join(steps[name])}]" for name in sorted(steps))
    return PATHS.read_text().replace("-- GENERATED PATHS",data)


def run_paths(work, env):
    def lean(path):
        emit = ["-R", work, "-o", Path(env["LEAN_PATH"])/"TimerProof.olean"] if path != GENERATOR else []
        r = subprocess.run(["lake","env","lean","-s","65536",*emit,path],cwd=SYSTEM,env=env,
                           stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=240)
        if r.returncode:
            raise ValueError(f"{path} failed:\n{r.stdout[-1800:]}")
        return r.stdout
    generated = timer_source(lean(GENERATOR))
    proof = work/"TimerProof.lean"
    proof.write_text(generated)
    roots = proof_roots(lean(proof), "Symbolic", PATH_ROOTS)
    print(f"Reconstructed timer paths: {len(roots)} audited symbolic theorems")
    return dict(theorems=roots, source_sha256=sha(PATHS.read_bytes()), generator_sha256=sha(GENERATOR.read_bytes()),
                regenerated_sha256=sha(generated.encode()))


def compare_hardware(text, hardware):
    rows = {}
    for line in text.splitlines():
        if line.startswith("native "):
            query, answer = line[7:].split(" = ")
            if query in rows:
                raise ValueError("duplicate reference query")
            rows[query] = answer
    if len(rows) != 15390 or (hardware is not None and rows != hardware):
        raise ValueError("timer results differ between native Swift and the CPU evaluator")
    if hardware is not None:
        print(f"Apple Silicon: {len(rows)} native timer results matched the reference CPU")
    return sha(json.dumps(rows, sort_keys=True).encode())


def proof_count(evidence):
    # Theorem names are scoped by Lean module. Neither sampled executions
    # nor multiple references to the same theorem are separate results.
    return len(evidence["theorems"]) + sum(len(evidence[group]["theorems"]) for group in PROOF_GROUPS)


def validate(evidence, segments):
    """Check the linked report against the current manifest and a fresh extraction."""
    if not isinstance(evidence, dict):
        raise ValueError("missing independent ISA report")
    roots = evidence.get("theorems")
    if (not isinstance(roots, dict) or roots.keys() != ROOTS or
            any(not isinstance(a, list) or not a or not set(a) <= AXIOMS for a in roots.values())):
        raise ValueError("unexpected ISA theorem or axiom")
    frame = evidence.get("frame", {})
    if (frame.get("source_sha256") != sha(FRAMES.read_bytes()) or frame.get("runs") != 4480
            or frame.get("theorems", {}).keys() != FRAME_ROOTS
            or any(not a or not set(a) <= AXIOMS for a in frame["theorems"].values())):
        raise ValueError("missing register or stack evidence")
    simulation = evidence.get("simulation", {})
    if (simulation.get("source_sha256") != sha(SIMULATION.read_bytes())
            or simulation.get("theorems", {}).keys() != SIM_ROOTS
            or any(not a or not set(a) <= AXIOMS for a in simulation["theorems"].values())):
        raise ValueError("missing simulation evidence")
    execution = evidence.get("execution", {})
    if (execution.get("source_sha256") != sha(EXECUTION.read_bytes())
            or execution.get("theorems", {}).keys() != EXEC_ROOTS
            or any(not a or not set(a) <= AXIOMS for a in execution["theorems"].values())):
        raise ValueError("missing fault freedom or data independence evidence")
    complete = evidence.get("complete", {})
    if (complete.get("source_sha256") != sha(COMPLETE.read_bytes())
            or complete.get("theorems", {}).keys() != COMPLETE_ROOTS
            or any(not a or not set(a) <= AXIOMS for a in complete["theorems"].values())):
        raise ValueError("missing end-to-end proof")
    paths = evidence.get("paths", {})
    if (paths.get("source_sha256") != sha(PATHS.read_bytes())
            or paths.get("generator_sha256") != sha(GENERATOR.read_bytes())
            or paths.get("theorems", {}).keys() != PATH_ROOTS
            or any(not a or not set(a) <= AXIOMS for a in paths["theorems"].values())
            or not re.fullmatch("[0-9a-f]{64}",paths.get("regenerated_sha256", ""))
            or not re.fullmatch("[0-9a-f]{64}",evidence.get("hardware_sha256",""))):
        raise ValueError("missing symbolic timer or hardware evidence")
    if (evidence.get("commit") != PIN["commit"] or evidence.get("manifest_sha256") != sha(LOCK.read_bytes())
            or evidence.get("proof_sha256") != sha(PROOF.read_bytes())
            or evidence.get("segments") != segments or evidence.get("timer_runs") != COUNTS
            or evidence.get("image_module_sha256") != sha(source(segments).encode())):
        raise ValueError("stale independent ISA evidence")
    total = proof_count(evidence)
    if total < MIN_ARM64_RESULTS:
        raise ValueError(f"Only {total} signed ARM64 results, minimum {MIN_ARM64_RESULTS}")


def size_source(code):
    if code.keys() != SIZE_NAMES.keys() | SIZE_TIMERS.keys():
        raise ValueError("incomplete size probe")
    defs = []
    for name, (pc, *words) in sorted(code.items()):
        if (type(pc) is not int or not 0 <= pc < 2**64 or pc % 4 or not 0 < len(words) <= 128
                or any(type(w) is not int or not 0 <= w < 2**32 for w in words)):
            raise ValueError("invalid size probe words")
        if name in SIZE_NAMES:
            defs.append(f"def {SIZE_NAMES[name]} : Nat × List W := ({pc}, {words})")
    header = PROOF.read_text().split("def testTimers ",1)[0]
    return header + SIZE_PROOF.read_text().replace("-- GENERATED PROBE", "\n".join(defs))


def size_paths(work, env, code):
    # Names are a fixed allowlist. size_source checked every numeric literal.
    defs = ["namespace LinkedImage"]
    for name, alias in SIZE_TIMERS.items():
        pc, *words = code[name]
        defs.append(f"def {alias} : Nat × List (BitVec 32) := ({pc}, {words})")
    defs.append("end LinkedImage")
    def check(src, marker):
        path = work/"Sized.lean"
        src = src.replace("import LinkedImage\n","").replace(marker,"\n".join(defs)+"\n"+marker,1)
        path.write_text(src)
        r = subprocess.run(["lake","env","lean","-s","65536",path], cwd=SYSTEM, env=env,
                           stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=300)
        if r.returncode:
            raise ValueError(f"optimized timer paths failed: {r.stdout[:1500]}")
        return r.stdout
    trace = check(GENERATOR.read_text(), "open LinkedImage")
    return proof_roots(check(timer_source(trace), "namespace Symbolic"), "Symbolic", PATH_ROOTS)


def check_sizes(work, env, compilers):
    checked = set()
    for row in compilers[1::2]:
        code = row["size_entries"]
        src = size_source(code)
        key = sha(json.dumps(code,sort_keys=True).encode())
        if key in checked:
            continue
        proof = work/"CompilerProbe.lean"
        proof.write_text(src)
        r = subprocess.run(["lake","env","lean","-s","65536",proof], cwd=SYSTEM, env=env,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT,text=True,timeout=120)
        if r.returncode:
            raise ValueError(f"size proof failed: {r.stdout[-1200:]}")
        proof_roots(r.stdout, "SereinISA", {n+"_ok" for n in SIZE_NAMES.values()})
        size_paths(work,env,code)
        checked.add(key)
    if checked:
        print("Swift -Osize: identity, response and both symbolic timer cores checked by Lean")


# Only used by a developer run with no output artifact. Release runs and
# bundle replay always start from sources. No compiled module is cached.
TIMER_CODE = {n+s for n in (*TIMERS, "acceptsTimer") for s in ("", "Body")}
CACHE_FILE = ROOT / ".build/qa/isa-incremental.json"


def cache_inputs():
    paths = [Path(__file__), LOCK]
    for base in (ROOT/"Verification").iterdir():
        if base.is_dir():
            paths.extend(base.glob("*.lean"))
            paths.extend((base/base.name).rglob("*.lean"))
            paths.extend(p for p in (base/"lean-toolchain",base/"lakefile.toml",base/"lake-manifest.json") if p.is_file())
    version = subprocess.check_output(["lake","env","lean","--version"],cwd=SYSTEM)
    return sha(version + json.dumps({str(p):sha(p.read_bytes()) for p in paths},sort_keys=True).encode())


def load_cache(path, key):
    try:
        cached = json.loads(path.read_text())
        report = cached["report"]
        if (cached["key"] == key and cached["digest"] == sha(json.dumps([key,report],sort_keys=True).encode())
                and report["segments"].keys() == ENTRIES):
            validate(report,report["segments"])
            return report
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        pass
    return {}


def save_cache(path, key, report):
    validate(report, report["segments"])
    path.parent.mkdir(parents=True,exist_ok=True)
    with tempfile.NamedTemporaryFile("w",dir=path.parent,delete=False) as tmp:
        json.dump(dict(key=key, report=report, digest=sha(json.dumps([key,report],sort_keys=True).encode())),tmp)
    os.replace(tmp.name,path)


def incremental_source(old, segments, hardware):
    changed = {k for k in segments if old.get("segments",{}).get(k) != segments[k]}
    reuse = {}
    def prune(match):
        name, body = match.group(1), match.group(0)
        # The finite proofs supply the complete fetch image to run. Keep
        # indirect helper dependencies explicit and recheck unknown forms.
        deps = set(re.findall(r"\b\w+\b",body)) & ENTRIES
        # Composition references both caller lemmas by name. Keep their
        # definitions together when either code range changes.
        if name in ("profileComposition_ok","profileCaller_ok","profileActionCaller_ok"):
            deps = {"profileCaller","profile","profileBody","profileActionCaller"}
        elif name in ("local_edges","remote_edges"):
            deps = TIMER_CODE
        elif name == "caller_ok":
            deps = {"editCaller","edit","editBody","editCopy"}
        elif name.removesuffix("_ok") in HANDWRITTEN:
            # The boundary tables call adapter(entry,...), which fetches
            # only from [entry]. Reject cache reuse on an unfamiliar shape.
            entry = name.removesuffix("_ok")
            if deps != {entry} or not (f"run [{entry}]" in body or f"adapter {entry} " in body):
                deps = set()
        elif "run [" not in body:
            deps = set()
        if deps and deps.isdisjoint(changed) and name in old.get("theorems",{}):
            reuse[name] = old["theorems"][name]
            return ""
        return body
    proof = re.sub(r"(?ms)^theorem (\w+) .*?^#print axioms \1$",prune,PROOF.read_text())
    timers = (not changed & TIMER_CODE and hardware is not None and
              old.get("hardware_sha256") == sha(json.dumps(hardware,sort_keys=True).encode()))
    if timers:
        proof = re.sub(r"(?m)^#eval testTimers .*$","",proof)
    return proof,reuse,timers

def review_instructions(work, env, segments, review):
    prefix, marker, _ = FRAMES.read_text().partition("theorem all_entries :")
    if not marker:
        raise ValueError("missing frame certificate boundary")
    probe = work/"InstructionReview.lean"
    probe.write_text(prefix+(SYSTEM/"InstructionReview.lean").read_text())
    result = subprocess.run(["lake","env","lean","-s","65536",probe],cwd=SYSTEM,env=env,
                            text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=180)
    instructions = {base+4*i:(name,word) for name,(base,*words) in segments.items() for i,word in enumerate(words)}
    control = f"control 1 {0xd503201f} "
    if (result.returncode or f"scanned {len(instructions)}" not in result.stdout.splitlines()
            or not any(s.startswith(control) for s in result.stdout.splitlines())):
        raise ValueError(f"instruction review incomplete: {result.stdout[-1000:]}")
    failures = []
    for line in result.stdout.splitlines():
        if line.startswith("unsupported "):
            _, address, value, decoded = line.split(" ",3)
            pc = int(address)
            name, word = instructions[pc]
            if int(value) != word:
                raise ValueError("decoder and extracted bytes disagree")
            failures.append(dict(entry=name, address=hex(pc), word=f"0x{word:08x}", decoded=decoded))
    review.update(scanned=len(instructions),unsupported=failures)
    if failures:
        raise ValueError(f"{len(failures)} unsupported instructions require review: {failures[0]}")


def verify(segments, self_test=False, hardware=None, compilers=(), incremental=False, review=None):
    if incremental and self_test:
        raise ValueError("self-test requires a fresh proof")
    key = cache_inputs() if incremental else None
    old = load_cache(CACHE_FILE,key) if incremental else {}
    proof, reuse, timers = incremental_source(old,segments,hardware)
    if incremental:
        print(f"Local cache only. Reused {len(reuse)} of {len(ROOTS)} finite proofs, timer replay {timers}")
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
        if review is not None:
            review_instructions(work,env,segments,review)
        check_sizes(work, env, compilers)
        paths = old["paths"] if timers else run_paths(work,env)
        frame = subprocess.run(["lake","env","lean","-s","65536","-o", Path(env["LEAN_PATH"])/"Frames.olean",
                                FRAMES.name],cwd=SYSTEM,env=env,
                               stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=240)
        if frame.returncode or "ABI executions 4480" not in frame.stdout.splitlines():
            raise ValueError(f"frame check failed: {frame.stdout[-1600:]}")
        frame_proofs = proof_roots(frame.stdout, "Frames", FRAME_ROOTS)
        sim = subprocess.run(["lake","env","lean","-s","65536","-o",Path(env["LEAN_PATH"])/"Simulation.olean",
                              SIMULATION.name],cwd=SYSTEM,env=env,
                             stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=240)
        if sim.returncode:
            raise ValueError(f"simulation proof failed: {sim.stdout[-1800:]}")
        sim_proofs = proof_roots(sim.stdout, "Simulation", SIM_ROOTS)
        print("Frame simulation: 4 kernel results across 70 linked ranges")
        execution = subprocess.run(["lake","env","lean","-s","65536",EXECUTION.name],cwd=SYSTEM,env=env,
                                   stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=300)
        if execution.returncode:
            raise ValueError(f"execution proof failed: {execution.stdout[-1800:]}")
        exec_proofs = proof_roots(execution.stdout,"Execution",EXEC_ROOTS)
        print("Fault freedom and data independence: 12 kernel results across 70 linked ranges")
        print("Register and stack audit: 70 ranges, 12 kernel results, 4480 ABI executions")
        if timers:
            returns = old["complete"]["theorems"]
        else:
            complete = subprocess.run(["lake","env","lean","-s","65536",COMPLETE.name], cwd=SYSTEM, env=env,
                                      stdout=subprocess.PIPE, stderr=subprocess.STDOUT,text=True,timeout=240)
            if complete.returncode:
                raise ValueError(f"timer return proof failed:\n{complete.stdout[-1800:]}")
            returns = proof_roots(complete.stdout, "EndToEnd", COMPLETE_ROOTS)
            print("Timer entry through return: 5 kernel results")
        check = work/"Remaining.lean" if incremental else PROOF
        if incremental:
            check.write_text(proof)
        result = subprocess.run(["lake","env","lean","-s","65536",check], cwd=SYSTEM, env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=420)
        if result.returncode:
            raise ValueError(f"independent ISA proof failed:\n{result.stdout[-2500:]}")
        theorems = audit(result.stdout,reuse,timers)
        if timers:
            hardware_digest = old["hardware_sha256"]
        else:
            hardware_digest = compare_hardware(result.stdout, hardware)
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
    report = {"commit": PIN["commit"], "manifest_sha256": sha(LOCK.read_bytes()), "proof_sha256": sha(PROOF.read_bytes()),
            "frame":dict(source_sha256=sha(FRAMES.read_bytes()), runs=4480, theorems=frame_proofs),
            "simulation":dict(source_sha256=sha(SIMULATION.read_bytes()), theorems=sim_proofs),
            "execution":dict(source_sha256=sha(EXECUTION.read_bytes()), theorems=exec_proofs),
            "complete":dict(source_sha256=sha(COMPLETE.read_bytes()), theorems=returns),
            "paths": paths, "hardware_sha256": hardware_digest,
            "image_module_sha256": sha(data.encode()), "segments": segments, "theorems": theorems, "timer_runs": COUNTS}
    if incremental:
        save_cache(CACHE_FILE,key,report)
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prepare", action="store_true", required=True)
    parser.parse_args()
    print(prepare())
