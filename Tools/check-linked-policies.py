"""Match the final signed executable's public and specialized policy bodies."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import runpy
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "App/SignalSafe/.build"
ARM = runpy.run_path(str(ROOT / "Tools/check-policy-arm64.py"))
TYPED = runpy.run_path(str(ROOT / "Tools/check-transitions.py"))
NAMES = {ARM["PREFIX"] + suffix: name for name, suffix in ARM["SYMBOLS"].items()}
EDIT_CALLER = b"_$s10SignalCore17MessageEditPolicyO7allowed"
ADAPTER = b"_$s10SignalCore13PolicyAdapterO"
HANDWRITTEN_TYPES = (b"_$s10SignalCore13DeliveryRulesO", b"_$s10SignalCore12StorageLocalO", b"_$s10SignalCore16MessageBodyRangeV",
                     b"_$s16SignalSafeSystem19NotificationContentO")


def function_starts(raw, base):
    value = shift = 0
    result = set()
    for b in raw:
        value |= (b & 127) << shift
        if b & 128:
            shift += 7
            if shift > 63:
                raise ValueError("oversized function start")
        elif not value:
            return result
        else:
            base += value
            result.add(base)
            value = shift = 0
    raise ValueError("unterminated LC_FUNCTION_STARTS")


def layout(binary, *, extra_symbols=None):
    magic, cpu, _, kind, ncmds = struct.unpack_from("<5I", binary)
    if (magic, cpu, kind) != (0xfeedfacf, 0x100000c, 2):
        raise ValueError("expected thin Darwin arm64 MH_EXECUTE")
    sections, tables, starts = [], [], []
    offset, index = 32, 0
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", binary, offset)
        if cmd == 0x19:
            segment, base = struct.unpack_from("<16sQ", binary, offset+8)
            count, = struct.unpack_from("<I", binary, offset+64)
            for i in range(count):
                index += 1
                name, seg, addr, length, start = struct.unpack_from("<16s16sQQI", binary, offset+72+80*i)
                if name.rstrip(b"\0") == b"__text" and seg == segment and seg.rstrip(b"\0") == b"__TEXT":
                    if start + length > len(binary):
                        raise ValueError("truncated executable text")
                    sections.append((index, base, addr, length, start))
        if cmd == 2:
            tables.append(struct.unpack_from("<4I", binary, offset+8))
        if cmd == 0x26:
            starts.append(struct.unpack_from("<II", binary, offset+8))
        offset += size
    (section, base, addr, length, start), = sections
    (syms, count, strings, sz), = tables
    (pos, size), = starts
    boundaries = function_starts(binary[pos:pos+size], base)
    symbols = {}
    for i in range(count):
        key, kind, num, _, value = struct.unpack_from("<IBBHQ", binary, syms+16*i)
        if num != section or kind & 0xe0 or kind & 0x0e != 0x0e:
            continue
        if key < sz and binary.startswith((ARM["PREFIX"], TYPED["PREFIX"], EDIT_CALLER, ADAPTER, *HANDWRITTEN_TYPES), strings+key):
            label = bytes(binary[strings+key:binary.index(b"\0", strings+key, strings+sz)])
            if label.startswith((EDIT_CALLER, ADAPTER, *HANDWRITTEN_TYPES)):
                if extra_symbols is not None:
                    extra_symbols.add((label,value))
                continue
            if extra_symbols is not None and label.startswith(TYPED["PREFIX"]):
                extra_symbols.add((label,value))
            if label.startswith(TYPED["PREFIX"]) and not any(
                    label.startswith(TYPED["PREFIX"] + f"{len(n)}{n}".encode()) for n in TYPED["TYPED"]):
                continue
            if label in symbols:
                raise ValueError("duplicate policy symbol")
            symbols[label] = value
    return addr, length, start, boundaries, symbols


def compare(binary, lines, programs):
    addr, length, start, boundaries, symbols = layout(binary)
    bodies = {}
    for line in lines:
        if line.startswith(b"# Dead Stripped Symbols"):
            break
        if ARM["PREFIX"] not in line or not line.startswith(b"0x"):
            continue
        match = re.fullmatch(rb"(0x\w+)\s+(0x\w+)\s+\[\s*\d+\]\s+(\S+)", line.strip())
        if not match:
            raise ValueError("invalid policy map record")
        pc, size, label = int(match[1], 16), int(match[2], 16), match[3]
        if not addr <= pc < addr + length or label == ARM["PREFIX"] + b"Ma":
            continue
        stem, _, specialization = label.partition(b"Tf4")
        if stem not in NAMES or (specialization and not re.fullmatch(rb"n+d_n", specialization)):
            raise ValueError(f"unexpected policy variant {label!r}")
        if pc not in boundaries or pc % 4 or not (addr <= pc < pc+size <= addr+length):
            raise ValueError(f"unrecognized function range {label!r}")
        if pc in bodies or any(p in boundaries for p in range(pc+4, pc+size, 4)):
            raise ValueError("overlapping policy functions")
        off = start + pc - addr
        bodies[pc] = (label, NAMES[stem], binary[off:off+size])
    by_name = {label: pc for pc, (label, _, _) in bodies.items()}
    if len(by_name) != len(bodies) or not NAMES.keys() <= by_name.keys():
        raise ValueError("missing or ambiguous canonical policy")
    for sym, pc in symbols.items():
        if sym.startswith(ARM["PREFIX"]) and sym != ARM["PREFIX"] + b"Ma" and by_name.get(sym) != pc:
            raise ValueError(f"link map disagrees with {sym!r}")
    for label in NAMES:
        if symbols.get(label) != by_name[label]:
            raise ValueError(f"missing executable symbol {label!r}")
    results = []
    for pc, (label, name, body) in bodies.items():
        forwarded = False
        if len(body) == 4:
            word, = struct.unpack("<I", body)
            if word >> 26 != 0b000101:
                raise ValueError(f"unexpected thunk for {name}")
            # B imm26, PC relative in words. Accept exactly one hop to the
            # same policy with no register changes.
            delta = ((word & 0x3ffffff) ^ 0x2000000) - 0x2000000
            dest = bodies.get(pc + 4*delta)
            if dest is None or dest[1] != name:
                raise ValueError(f"unexpected branch target for {name}")
            body, forwarded = dest[2], True
        if body != programs[name]:
            raise ValueError(f"linked instruction mismatch for {label!r}: {body.hex()}")
        results.append(dict(name=name, symbol=label.decode(), address=hex(pc), forwarded=forwarded,
                            instructions=len(body)//4))
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--map", default=BUILD/"Serein-LinkMap.txt", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--incremental", action="store_true", help="Reuse local proof results for development only")
    parser.add_argument("--self-test", action="store_true", help="Check rejection of altered copies in memory")
    args = parser.parse_args()
    if args.incremental and (args.output or args.self_test):
        parser.error("incremental mode cannot produce release evidence or run self-tests")
    binary = args.app / "Contents/MacOS/Serein"
    # A cached QA record can outlive .lake. Build and check the oracle for this tree.
    subprocess.run([ROOT / "Tools/generate-policy.sh", "--check"], check=True)
    subprocess.run(["codesign", "--verify", "--strict", args.app], check=True)
    image = binary.read_bytes()
    try:
        verify_linked(args,image)
    except ValueError as mismatch:
        # Never replace approved code or issue QA evidence for a new layout.
        # Replay directly from this same signed image, without the linker map.
        if not args.incremental:
            bundle = runpy.run_path(str(ROOT/"Tools/arm64-bundle.py"))
            parent = ROOT/".build/qa"
            parent.mkdir(parents=True,exist_ok=True)
            destination = Path(tempfile.mkdtemp(prefix="compiler-review-",dir=parent))/"candidate.json"
            baseline = args.output if args.output and args.output.is_file() else None
            bundle["candidate"](image,destination,baseline,str(mismatch))
        raise


def verify_linked(args, image):
    with args.map.open("rb") as lines:
        records = [line for line in lines if ARM["PREFIX"] in line or TYPED["PREFIX"] in line or line.startswith(b"# Dead Stripped Symbols")]
    programs = ARM["reference"]()
    entries = compare(image, records, programs)
    def typed(data, rows):
        return TYPED["functions"](data, rows, layout, ARM["PREFIX"] + ARM["SYMBOLS"]["acceptsTimer"], programs["acceptsTimer"])
    probe, probe_map, hardware = TYPED["probe"](ARM["ORACLE"])
    reference = typed(probe, probe_map)
    actual = typed(image, records)
    audited = TYPED["audited_programs"](ARM["ORACLE"])
    compilers = TYPED["compiler_matrix"](ARM["ORACLE"], (probe, probe_map, hardware), typed, audited, layout)
    TYPED["check_audited"](audited, actual)
    print(f"Typed ARM64: {sum(map(len, audited.values()))} audited instructions across {len(audited)} entries")
    matched = TYPED["compare"](reference, actual)
    print(f"Linked transitions: 4 decisions, {len(matched)} matched entry points")
    if args.self_test:
        addr, _, start, _, _ = layout(image)
        copy = bytearray(image)
        for entry in entries + matched:
            offset = start + int(entry["address"], 16) - addr
            copy[offset] ^= 1
            try:
                if entry in matched:
                    TYPED["check_audited"](audited, typed(copy, records))
                else:
                    compare(copy, records, programs)
            except ValueError:
                pass
            else:
                raise ValueError(f"accepted changed bytes at {entry['address']}")
            copy[offset] ^= 1
        if compare(copy, records, programs) != entries:
            raise ValueError("unchanged copy failed to match")
        print(f"Rejected all {len(entries)+len(matched)} altered entry points in memory")
    evidence = dict(sha256=hashlib.sha256(image).hexdigest(), architecture="arm64", functions=entries,
                    transitions=matched, native_cases=TYPED["COUNTS"], typed_programs=audited, compilers=compilers)
    independent = runpy.run_path(str(ROOT / "Tools/check-independent-isa.py"))
    segments = independent["extract"](image, layout, entries, matched)
    isa = independent["verify"](segments, args.self_test, hardware, compilers=compilers, incremental=args.incremental)
    independent["validate"](isa, segments)
    evidence["independent_isa"] = isa
    print(f"Independent ARM64: {len(isa['theorems'])} kernel proofs, {sum(isa['timer_runs'].values())} timer executions")
    build = runpy.run_path(str(ROOT / "Tools/build-evidence.py"))
    evidence["inputs"] = build["provenance"]()
    evidence["link_map_sha256"] = build["sha"](args.map)
    evidence["evidence_sha256"] = build["digest"](evidence)
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(evidence, indent=2) + "\n")
    print(f"Linked Serein: {len(NAMES)} policies, {len(entries)} verified entry points, sha256 {evidence['sha256']}")


if __name__ == "__main__":
    main()
