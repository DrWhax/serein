"""Compile and execute the generated decisions separately, then compare linked arm64 code."""
import hashlib
import platform
from pathlib import Path
import re
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PREFIX = b"_$s10SignalCore11TransitionsO"
TYPED = ("remoteTimer", "localTimer", "response", "identity")
COUNTS = dict(remoteTimer=14580, localTimer=810, response=6, identity=32,
              mayRequest=8, promote=4, profileKey=4, edit=128, deletion=16, reaction=64, receipt=4,
              acceptsLinkedSync=4, reviewIdentity=32, submitIdentity=8, senderGeneration=8,
              storyAudience=64, manifestBase=8)


def probe(oracle, compiler="swiftc", optimization="-O"):
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp)
        sources = ROOT / "Packages/SignalCore/Sources"
        def compile_swift(*args):
            sdk = [] if compiler == "swiftc" else ["-sdk", Path(compiler).parents[2]/"SDKs/MacOSX.sdk"]
            subprocess.run([compiler, optimization, *sdk, "-I", out, *args], check=True)
        for name, files in [
            ("PolicyCore", [sources / "PolicyCore/VerifiedPolicy.generated.swift"]),
            ("SignalCore", [sources / "SignalCore/Messaging/Transitions.generated.swift", ROOT / "Tools/TransitionProbe.swift"]),
        ]:
            compile_swift("-parse-as-library", "-whole-module-optimization", "-module-name", name, "-emit-module",
                          "-emit-module-path", out / f"{name}.swiftmodule", "-emit-object", *files, "-o", out / f"{name}.o")
        (out/"main.swift").write_text("import SignalCore\ncheckTransitions()\n")
        compile_swift(out/"main.swift", out/"PolicyCore.o", out/"SignalCore.o", "-Xlinker", "-no_deduplicate",
                      "-Xlinker", "-map", "-Xlinker", out/"map", "-o", out/"probe")
        cases = subprocess.check_output([oracle, "native-cases"], text=True).splitlines()
        inputs, expected, counts = [], [], {}
        for row in cases:
            name = row.split()[0]
            n = {"response": 4, "localTimer": 3, "remoteTimer": 3}.get(name, 1)
            args, *outputs = row.rsplit(" ", n)
            counts[name] = counts.get(name, 0) + 1
            inputs.append(args)
            expected.append(" ".join(outputs))
        if counts != COUNTS or len(set(inputs)) != len(inputs):
            raise ValueError("incomplete or duplicate transition cases")
        actual = subprocess.check_output([out/"probe"], text=True, input="\n".join(inputs)+"\n").splitlines()
        if len(actual) != len(cases):
            raise ValueError("missing transition results")
        for n, result in enumerate(actual):
            if result != expected[n]:
                raise ValueError(f"{inputs[n]} expected {expected[n]}, got {result}")
        print(f"Optimized transitions matched {len(cases)} Lean cases")
        if (platform.system(), platform.machine()) != ("Darwin", "arm64"):
            raise ValueError("hardware comparison requires native Apple Silicon")
        timers = {args:result for args,result in zip(inputs,actual)
                  if args.startswith(("localTimer ", "remoteTimer "))}
        return (out/"probe").read_bytes(), (out/"map").read_bytes().splitlines(), timers


def size_entries(image, layout):
    base, length, start, starts, symbols = layout(image)
    boundaries = sorted(starts)
    end = dict(zip(boundaries, boundaries[1:]))
    code = {}
    for name in ("identity", "response", "localTimer", "remoteTimer", "acceptsTimer"):
        prefix = b"_$s10PolicyCore08VerifiedA0O" if name == "acceptsTimer" else PREFIX
        label = prefix + f"{len(name)}{name}".encode()
        pc, = [addr for k,addr in symbols.items() if k.startswith(label)]
        if pc not in end or pc % 4 or not base <= pc < end[pc] <= base+length:
            raise ValueError(f"invalid size-optimized entry {name}")
        n = end[pc] - pc
        if n > 512 or n % 4:
            raise ValueError(f"invalid size-optimized extent {name}")
        code[name] = [pc, *struct.unpack_from(f"<{n//4}I", image, start+pc-base)]
    # The size optimizer tail-merges the helper. Keep the original B word.
    pc, _, branch = code["acceptsTimer"]
    dest = pc + 4 + 4 * (((branch & 0x3ffffff) ^ 0x2000000) - 0x2000000)
    if branch >> 26 != 5 or dest not in end or end[dest]-dest != 8 or not base <= dest < end[dest] <= base+length:
        raise ValueError("unknown optimized timer tail")
    code["acceptsTimerBody"] = [dest, *struct.unpack_from("<2I",image,start+dest-base)]
    return code


def compiler_matrix(oracle, primary, typed, audited, layout):
    """Keep native conformance distinct from matching the Lean instruction catalog."""
    matrix = []
    versions = set()
    clt = Path("/Library/Developer/CommandLineTools/usr/bin/swiftc")
    for compiler in ["swiftc", *([str(clt)] if clt.is_file() else [])]:
        version = subprocess.check_output([compiler, "--version"], text=True).strip()
        if version in versions:
            continue
        versions.add(version)
        for mode in ("-O", "-Osize"):
            first = compiler == "swiftc" and mode == "-O"
            image, lines, timers = primary if first else probe(oracle, compiler, mode)
            if timers != primary[2]:
                raise ValueError("compiler disagreement on timer results")
            try:
                check_audited(audited, typed(image, lines))
            except ValueError as error:
                if first:
                    raise
                reason = str(error)
            else:
                reason = None
            matrix.append(dict(compiler=version, mode=mode, cases=sum(COUNTS.values()),
                               size_entries=size_entries(image, layout) if mode == "-Osize" else None,
                               catalog_match=reason is None, difference=reason))
            print(f"{version.splitlines()[0]} {mode}: {reason or 'matched ARM64 catalog'}")
    validate_matrix(matrix)
    print(f"Swift matrix: {len(matrix)} builds, {len(versions)} toolchains")
    return matrix


def validate_matrix(matrix):
    if not isinstance(matrix, list) or len(matrix) not in (2, 4):
        raise ValueError("missing Swift compiler matrix")
    for i, row in enumerate(matrix):
        if (not row["compiler"] or row["mode"] != ("-Osize" if i % 2 else "-O")
                or (i % 2 == 1) != bool(row["size_entries"])
                or row["cases"] != sum(COUNTS.values())
                or row["catalog_match"] is not (row["difference"] is None)
                or i % 2 and row["compiler"] != matrix[i-1]["compiler"]):
            raise ValueError("inconsistent Swift compiler evidence")
    if not matrix[0]["catalog_match"] or len({r["compiler"] for r in matrix}) * 2 != len(matrix):
        raise ValueError("missing optimized proof or duplicate compiler")


def functions(image, lines, layout, timer, timer_bytes):
    """Normalize only direct transfers to the tested specialization or acceptsTimer."""
    base, length, start, boundaries, symbols = layout(image)
    bodies, targets = {}, {}
    for line in lines:
        if line.startswith(b"# Dead Stripped Symbols"):
            break
        if not line.startswith(b"0x"):
            continue
        m = re.fullmatch(rb"(0x[0-9a-fA-F]+)\s+(0x[0-9a-fA-F]+)\s+\[\s*\d+\]\s+(\S+)", line.strip())
        if not m:
            continue
        pc, size, label = int(m[1],16), int(m[2],16), m[3]
        if label.partition(b"Tf4")[0] == timer:
            if pc not in boundaries or image[start+pc-base:start+pc-base+size] != timer_bytes:
                raise ValueError("unexpected timer helper")
            targets[pc] = "acceptsTimer"
        name = next((x for x in TYPED if label.startswith(PREFIX + f"{len(x)}{x}".encode())), None)
        if name is None:
            continue
        if (pc not in boundaries or pc % 4 or not size or size % 4 or not base <= pc < pc+size <= base+length
                or any(x in boundaries for x in range(pc+4,pc+size,4)) or label in bodies or pc in targets):
            raise ValueError(f"invalid linked range {label!r}")
        if symbols.get(label) != pc:
            raise ValueError(f"symbol and map disagree for {label!r}")
        suffix = label.partition(b"Tf4")[2]
        if suffix and not re.fullmatch(b"n+d_n", suffix):
            raise ValueError(f"unknown specialization {suffix!r}")
        targets[pc] = (name, bool(suffix))
        bodies[label] = (pc, image[start+pc-base:start+pc-base+size])
    if set(targets.values()) != {"acceptsTimer"} | {(n,s) for n in TYPED for s in (False,True)}:
        raise ValueError("missing typed function or specialization")
    if len(bodies) != 2*len(TYPED):
        raise ValueError("ambiguous transition variants")
    result = {}
    for label, (pc, body) in bodies.items():
        name, specialized = targets[pc]
        signature = []
        external = []
        for off in range(0, len(body), 4):
            word, = struct.unpack_from("<I", body, off)
            if word >> 26 in (0b000101, 0b100101):
                addr = pc + off + 4 * (((word & 0x3ffffff) ^ 0x2000000) - 0x2000000)
                if not pc <= addr < pc+len(body):
                    dest = targets.get(addr)
                    if (specialized and (name != "remoteTimer" or dest != "acceptsTimer")) or (
                            not specialized and dest != (name, True)):
                        raise ValueError(f"unexpected external branch for {name}")
                    external.append(dest)
                    signature.append((word >> 26, dest))
                    continue
            signature.append(word)
        if len(external) != int(not specialized or name == "remoteTimer"):
            raise ValueError(f"unrecognized call structure for {name}")
        result[label] = (signature, dict(name=name, address=hex(pc), specialized=specialized,
                                         instructions=len(signature), sha256=hashlib.sha256(body).hexdigest()))
    return result


def audited_programs(oracle):
    result = {}
    for row in subprocess.check_output([oracle, "arm64-transitions"], text=True).splitlines():
        key, *words = row.split()
        if key in result or not words:
            raise ValueError("duplicate or empty typed program")
        result[key] = list(map(int, words))
    if set(result) != {name + suffix for name in TYPED for suffix in ("", ".body")}:
        raise ValueError("incomplete typed program registry")
    return result


def check_audited(programs, candidate):
    # functions() already checked the actual B/BL destination and the timer helper.
    # Only replace the validated PC-relative offset. Preserve B versus BL.
    seen = set()
    for code, info in candidate.values():
        key = info["name"] + (".body" if info["specialized"] else "")
        words = [item if isinstance(item, int) else item[0] << 26 for item in code]
        if key in seen or programs.get(key) != words:
            raise ValueError(f"typed instruction mismatch for {key}")
        seen.add(key)
    if seen != set(programs):
        raise ValueError("missing typed ARM64 program")


def compare(reference, candidate):
    if reference.keys() != candidate.keys():
        raise ValueError("typed Swift ABI differs from the probe")
    for label, (code, info) in candidate.items():
        if code != reference[label][0]:
            raise ValueError(f"linked transition mismatch for {label!r}")
    return [v[1] for v in candidate.values()]
