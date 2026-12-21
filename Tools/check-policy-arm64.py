"""Compare the seven named SwiftPM production leaves to the Lean ARM64 programs."""
from pathlib import Path
import struct
import subprocess

ROOT = Path(__file__).resolve().parent.parent
PACKAGE = ROOT / "Packages/SignalCore"
ORACLE = ROOT / "Verification/System/.lake/build/bin/oracle"
PREFIX = b"_$s10PolicyCore08VerifiedA0O"
SYMBOLS = {
    "acceptsTimer": b"12acceptsTimer7present7currentS2b_SbtFZ",
    "storageSharing": b"14storageSharing7blocked11whitelistedS2b_SbtFZ",
    "profile": b"7profile5owner3key7sharing7blocked6hiddenS2b_S4btFZ",
    "mayPost": b"7mayPost4ours6sender10terminated13announcements5adminS2b_S4btFZ",
    "resend": b"6resend7blocked9unchanged17includesRequester7coveredS2b_S3btFZ",
    "viewOnce": b"8viewOnce6marked6erased6viewed7deletedS2b_S3btFZ",
    "attachment": b"10attachment4slot10validBytes0F4Cost04fitsG0S2b_S3btFZ",
}


def leaves(obj):
    magic, cpu, _, kind, ncmds = struct.unpack_from("<5I", obj)
    if (magic, cpu, kind) != (0xfeedfacf, 0x100000c, 1):
        raise ValueError("expected a Darwin arm64 object")
    index, offset, sections, tables = 0, 32, [], []
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", obj, offset)
        if cmd == 0x19:
            n, = struct.unpack_from("<I", obj, offset + 64)
            for i in range(n):
                index += 1
                name, seg, addr, length, start, _, rel, count = struct.unpack_from(
                    "<16s16sQQ4I", obj, offset + 72 + 80*i)
                if (name.rstrip(b"\0"), seg.rstrip(b"\0")) == (b"__text", b"__TEXT"):
                    if start + length > len(obj):
                        raise ValueError("truncated text")
                    relocs = [struct.unpack_from("<I", obj, rel + 8*j)[0] for j in range(count)]
                    if any(p >= length for p in relocs):
                        raise ValueError("unexpected relocation")
                    sections.append((index, addr, obj[start:start+length], relocs))
        if cmd == 2:
            tables.append(struct.unpack_from("<4I", obj, offset+8))
        offset += size
    (section, base, code, relocs), = sections
    (syms, count, strings, size), = tables
    entries = []
    for i in range(count):
        name, kind, number, _, value = struct.unpack_from("<IBBHQ", obj, syms+16*i)
        if kind == 0x0f and number == section:
            label = obj[strings+name:strings+size].split(b"\0", 1)[0]
            entries.append((value-base, label))
    entries.sort()
    for (start, name), (end, _) in zip(entries, entries[1:] + [(len(code), b"")]):
        if not (0 <= start < end <= len(code)) or start % 4 or end % 4:
            raise ValueError("unexpected symbol boundary")
        # Metadata accessors have relocations. The policies must have none.
        if any(start <= r < end for r in relocs):
            continue
        yield name, code[start:end]


def compare(obj, programs):
    entries = list(leaves(obj))
    symbols = dict(entries)
    if len(entries) != len(symbols) or programs.keys() != SYMBOLS.keys():
        raise ValueError("policy registry or object symbol mismatch")
    for name, suffix in SYMBOLS.items():
        actual = symbols.get(PREFIX + suffix)
        expected = programs[name]
        if not expected or actual != expected:
            raise ValueError(f"review arm64 {name}: expected {expected.hex()}, got {actual and actual.hex()}")
        print(f"{name} matched {len(expected)//4} audited arm64 instructions in SwiftPM release object")


def reference():
    programs = {}
    for line in subprocess.check_output([ORACLE, "arm64-policy"], text=True).splitlines():
        name, *words = line.split()
        if name in programs:
            raise ValueError("duplicate policy")
        programs[name] = b"".join(struct.pack("<I", int(w)) for w in words)
    if programs.keys() != SYMBOLS.keys():
        raise ValueError("mismatched policy registry")
    return programs


def main():
    subprocess.run(["swift", "build", "--package-path", PACKAGE,
                    "-c", "release", "--target", "PolicyCore"], check=True)
    objects = [p for p in (PACKAGE / ".build").rglob("VerifiedPolicy.generated.o")
               if any(part.lower() == "release" for part in p.parts)
               and any(part.startswith("PolicyCore") for part in p.parts)]
    if len(objects) != 1:
        raise SystemExit(f"expected one PolicyCore release object, got {objects}")
    compare(objects[0].read_bytes(), reference())


if __name__ == "__main__":
    main()
