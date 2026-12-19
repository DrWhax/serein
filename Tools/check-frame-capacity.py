"""Match two SwiftPM release leaves with Codecs.Arm64 on Apple silicon."""
from pathlib import Path
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SYMBOL = b"_$s9CodecCore13frameCapacityyS2u_S2utF"


def text_section(obj, symbol=SYMBOL):
    # arm64 MH_OBJECT, one relocation-free __TEXT,__text. Require the public
    # entry point at its start, not simply a matching byte sequence somewhere.
    magic, cpu, _, kind, count = struct.unpack_from("<5I", obj)
    if (magic, cpu, kind) != (0xfeedfacf, 0x100000c, 1):
        raise ValueError("expected an arm64 Mach-O object")
    offset, index, sections, symbols = 32, 0, [], None
    for _ in range(count):
        cmd, size = struct.unpack_from("<II", obj, offset)
        if cmd == 0x19:  # LC_SEGMENT_64
            n, = struct.unpack_from("<I", obj, offset + 64)
            for i in range(n):
                index += 1
                name, seg, addr, length, start, _, _, relocs = struct.unpack_from(
                    "<16s16sQQ4I", obj, offset + 72 + 80*i)
                if (name.rstrip(b"\0"), seg.rstrip(b"\0")) == (b"__text", b"__TEXT"):
                    if relocs or start + length > len(obj):
                        raise ValueError("relocated or truncated text")
                    sections.append((index, addr, obj[start:start+length]))
        if cmd == 2:  # LC_SYMTAB
            symbols = struct.unpack_from("<4I", obj, offset + 8)
        offset += size
    if len(sections) != 1 or not symbols:
        raise ValueError("missing text or symbol table")
    section, address, text = sections[0]
    start, count, strings, size = symbols
    names = obj[strings:strings+size]
    for i in range(count):
        name, kind, number, _, value = struct.unpack_from("<IBBHQ", obj, start + i*16)
        if (kind, number, value) == (0x0f, section, address) and names.startswith(symbol + b"\0", name):
            return text
    raise ValueError(f"{symbol!r} is not the text entry point")


def compare(obj, expected, symbol=SYMBOL):
    actual = text_section(obj, symbol)
    if not expected or actual != expected:
        raise SystemExit(f"review arm64 {symbol!r} before release: expected {expected.hex()}, got {actual.hex()}")


def main():
    oracle = ROOT / "Verification/Codecs/.lake/build/bin/oracle"
    checks = [("frameCapacity", "FrameCapacity.o", "arm64", SYMBOL),
              ("fitsCount", "FitsCount.o", "arm64-count", b"_$s9CodecCore9fitsCount_5limitSbSi_SitF")]
    with tempfile.TemporaryDirectory() as scratch:
        subprocess.run(["swift", "build", "--package-path", ROOT / "Packages/SignalCodecs",
                        "--scratch-path", scratch, "-c", "release", "--target", "CodecCore"], check=True)
        for name, file, mode, symbol in checks:
            words = subprocess.check_output([oracle, mode], text=True).split()
            expected = b"".join(struct.pack("<I", int(word)) for word in words)
            objects = list(Path(scratch).rglob(file))
            if len(objects) != 1:
                raise SystemExit(f"expected a single {file}, got {len(objects)}")
            compare(objects[0].read_bytes(), expected, symbol)
            print(f"{name} matched {len(words)} audited arm64 instructions in SwiftPM release object")


if __name__ == "__main__":
    main()
