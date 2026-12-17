#!/usr/bin/env python3
"""Unicode character properties for SignalCodecs/Typography, generated from the UCD.

  python3 -I Tools/gen-unicode-properties.py

Reads the Unicode Character Database (downloaded to .cache/ucd-<version>/ when missing) and
writes Packages/SignalCodecs/Sources/Typography/Unicode/UnicodeProperties.swift:

  * one two-stage table (block index -> palette indices -> packed values) holding, per code
    point: Bidi_Class, Line_Break, Script, Grapheme_Cluster_Break, Indic_Conjunct_Break,
    East_Asian_Width, Joining_Type, Indic_Syllabic_Category, Indic_Positional_Category and
    Extended_Pictographic. It is embedded as a base64 string (Swift compiles big array
    literals slowly) and decoded once;
  * Script_Extensions as ranges, Bidi_Paired_Bracket(_Type) and Bidi_Mirroring_Glyph;
  * gzipped copies of the conformance test files the tests use (BidiCharacterTest,
    LineBreakTest, GraphemeBreakTest) in Tests/TypographyTests/Resources/ucd.

The Swift enums list values in the order used for packing. General_Category and
canonical combining classes come from the Swift standard library (same Unicode version).
"""
import base64
import gzip
import os
import re
import struct
import sys
import urllib.request

VERSION = "16.0.0"
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
UCD = os.path.join(ROOT, ".cache", f"ucd-{VERSION}")
OUT = os.path.join(ROOT, "Packages/SignalCodecs/Sources/Typography/Unicode/UnicodeProperties.swift")
TESTS = os.path.join(ROOT, "Packages/SignalCodecs/Tests/TypographyTests/Resources/ucd")
BASE = f"https://www.unicode.org/Public/{VERSION}/ucd/"
FILES = {
    "LineBreak.txt": "", "EastAsianWidth.txt": "", "Scripts.txt": "", "ScriptExtensions.txt": "",
    "ArabicShaping.txt": "", "BidiBrackets.txt": "", "BidiMirroring.txt": "",
    "DerivedBidiClass.txt": "extracted/", "DerivedJoiningType.txt": "extracted/",
    "emoji-data.txt": "emoji/", "IndicSyllabicCategory.txt": "", "IndicPositionalCategory.txt": "",
    "GraphemeBreakProperty.txt": "auxiliary/", "GraphemeBreakTest.txt": "auxiliary/",
    "LineBreakTest.txt": "auxiliary/", "BidiTest.txt": "", "BidiCharacterTest.txt": "",
    "DerivedCoreProperties.txt": "", "PropertyValueAliases.txt": "",
}
N = 0x110000


def path(name):
    p = os.path.join(UCD, name)
    if not os.path.exists(p):
        os.makedirs(UCD, exist_ok=True)
        print("downloading", name, file=sys.stderr)
        urllib.request.urlretrieve(BASE + FILES[name] + name, p)
    return p


def entries(name, field=1):
    """(first, last, value) for each data line, plus @missing defaults first."""
    missing, data = [], []
    for line in open(path(name), encoding="utf-8"):
        m = re.match(r"#\s*@missing:\s*([0-9A-F]+)\.\.([0-9A-F]+)\s*;\s*([^;#]+?)\s*$", line)
        if m:
            missing.append((int(m[1], 16), int(m[2], 16), m[3].strip()))
            continue
        line = line.split("#")[0].strip()
        if not line:
            continue
        parts = [p.strip() for p in line.split(";")]
        r = parts[0].split("..")
        first = int(r[0], 16)
        last = int(r[1], 16) if len(r) > 1 else first
        data.append((first, last, parts[field] if field < len(parts) else ""))
    return missing, data


def fill(name, values, default, field=1, accept=None):
    table = [values.index(default)] * N
    missing, data = entries(name, field)
    for first, last, v in missing + data:
        if accept and not accept(v):
            continue
        if v not in values:
            continue  # property values with other names (handled by aliases below)
        for cp in range(first, last + 1):
            table[cp] = values.index(v)
    return table


def aliases(prop):
    """Short names of a property's values, in file order."""
    out = []
    for line in open(path("PropertyValueAliases.txt"), encoding="utf-8"):
        line = line.split("#")[0].strip()
        if not line:
            continue
        parts = [p.strip() for p in line.split(";")]
        if parts[0] == prop:
            out.append(parts[1] if prop != "sc" else parts[1])
    return out


BIDI = ["L", "R", "AL", "EN", "ES", "ET", "AN", "CS", "NSM", "BN", "B", "S", "WS", "ON",
        "LRE", "LRO", "RLE", "RLO", "PDF", "LRI", "RLI", "FSI", "PDI"]
GCB = ["Other", "CR", "LF", "Control", "Extend", "ZWJ", "Regional_Indicator", "Prepend",
       "SpacingMark", "L", "V", "T", "LV", "LVT"]
INCB = ["None", "Linker", "Consonant", "Extend"]
EAW = ["N", "A", "H", "W", "F", "Na"]
JT = ["U", "C", "D", "L", "R", "T"]


def swift_case(name):
    """AL -> al, ZWJ -> zwj, Regional_Indicator -> regionalIndicator, Latn -> latn."""
    keywords = {"in", "is", "as", "do", "if", "for", "var", "let", "default", "case", "init", "self", "none", "repeat"}
    if name.replace("_", "").isupper() or name.isdigit() or re.fullmatch(r"[A-Z0-9]+", name):
        out = name.lower()
    else:
        words = name.replace("-", "_").split("_")
        out = words[0][0].lower() + words[0][1:] + "".join(w[:1].upper() + w[1:] for w in words[1:])
    return f"`{out}`" if out in keywords else out


def main():
    lb_values = aliases("lb")
    sc_values = aliases("sc")
    isc_values = ["Other"] + [v for v in aliases("InSC") if v != "Other"]
    ipc_values = ["NA"] + [v for v in aliases("InPC") if v != "NA"]
    assert len(lb_values) <= 64 and len(sc_values) <= 256 and len(isc_values) <= 64 and len(ipc_values) <= 16

    # Long script names in Scripts.txt -> short codes.
    sc_long = {}
    for line in open(path("PropertyValueAliases.txt"), encoding="utf-8"):
        parts = [p.strip() for p in line.split("#")[0].split(";")]
        if len(parts) >= 3 and parts[0] == "sc":
            sc_long[parts[2]] = parts[1]
            for extra in parts[3:]:
                sc_long[extra] = parts[1]
    isc_long, ipc_long = {}, {}
    for line in open(path("PropertyValueAliases.txt"), encoding="utf-8"):
        parts = [p.strip() for p in line.split("#")[0].split(";")]
        if len(parts) >= 3 and parts[0] == "InSC":
            isc_long[parts[2]] = parts[1]
        if len(parts) >= 3 and parts[0] == "InPC":
            ipc_long[parts[2]] = parts[1]

    bidi = fill("DerivedBidiClass.txt", BIDI, "L")
    lb = fill("LineBreak.txt", lb_values, "XX")
    eaw = fill("EastAsianWidth.txt", EAW, "N")
    gcb = fill("GraphemeBreakProperty.txt", GCB, "Other")
    jt = fill("DerivedJoiningType.txt", JT, "U")

    sc = [sc_values.index("Zzzz")] * N
    for first, last, v in entries("Scripts.txt")[1]:
        for cp in range(first, last + 1):
            sc[cp] = sc_values.index(sc_long.get(v, v))
    isc = [0] * N
    for first, last, v in entries("IndicSyllabicCategory.txt")[1]:
        v = isc_long.get(v, v)
        for cp in range(first, last + 1):
            isc[cp] = isc_values.index(v)
    ipc = [0] * N
    for first, last, v in entries("IndicPositionalCategory.txt")[1]:
        v = ipc_long.get(v, v)
        for cp in range(first, last + 1):
            ipc[cp] = ipc_values.index(v)
    incb = [0] * N
    for line in open(path("DerivedCoreProperties.txt"), encoding="utf-8"):
        line = line.split("#")[0].strip()
        parts = [p.strip() for p in line.split(";")]
        if len(parts) == 3 and parts[1] == "InCB":
            r = parts[0].split("..")
            for cp in range(int(r[0], 16), int(r[-1], 16) + 1):
                incb[cp] = INCB.index(parts[2])
    ep = [0] * N
    for first, last, v in entries("emoji-data.txt")[1]:
        if v == "Extended_Pictographic":
            for cp in range(first, last + 1):
                ep[cp] = 1

    # Pack: bidi 5 | lb 6 | sc 8 | gcb 4 | incb 2 | eaw 3 | jt 3 | isc 6 | ipc 4 | ep 1 = 42 bits.
    fields = [(bidi, 5), (lb, 6), (sc, 8), (gcb, 4), (incb, 2), (eaw, 3), (jt, 3), (isc, 6), (ipc, 4), (ep, 1)]
    packed = []
    for cp in range(N):
        v, shift = 0, 0
        for table, bits in fields:
            v |= table[cp] << shift
            shift += bits
        packed.append(v)
    palette = sorted(set(packed))
    assert len(palette) < 65536
    index = {v: i for i, v in enumerate(palette)}

    best = None
    for shift in (5, 6, 7, 8):
        size = 1 << shift
        blocks, stage1 = {}, []
        for b in range(N >> shift):
            key = tuple(index[packed[cp]] for cp in range(b << shift, (b + 1) << shift))
            stage1.append(blocks.setdefault(key, len(blocks)))
        total = len(stage1) * 2 + len(blocks) * size * 2
        if best is None or total < best[0]:
            best = (total, shift, stage1, blocks)
    total, shift, stage1, blocks = best
    stage2 = [i for block in sorted(blocks, key=blocks.get) for i in block]
    blob = (struct.pack(f"<{len(stage1)}H", *stage1) + struct.pack(f"<{len(stage2)}H", *stage2)
            + struct.pack(f"<{len(palette)}Q", *palette))
    b64 = base64.b64encode(blob).decode()
    print(f"palette {len(palette)}, block {1 << shift}, {len(blocks)} blocks, {len(blob)} bytes", file=sys.stderr)

    # Script_Extensions: ranges -> index into a list of script sets.
    scx_sets, scx = [], []
    for first, last, v in entries("ScriptExtensions.txt")[1]:
        s = tuple(sorted(sc_values.index(x) for x in v.split()))
        if s not in scx_sets:
            scx_sets.append(s)
        scx.append((first, last, scx_sets.index(s)))
    scx.sort()

    brackets = []
    for first, last, v in entries("BidiBrackets.txt")[1]:
        pass
    for line in open(path("BidiBrackets.txt"), encoding="utf-8"):
        line = line.split("#")[0].strip()
        if not line:
            continue
        cp, pair, kind = [p.strip() for p in line.split(";")]
        brackets.append((int(cp, 16), int(pair, 16), 0 if kind == "o" else 1))
    mirrors = []
    for line in open(path("BidiMirroring.txt"), encoding="utf-8"):
        line = line.split("#")[0].strip()
        if not line:
            continue
        a, b = [p.strip() for p in line.split(";")]
        mirrors.append((int(a, 16), int(b, 16)))

    def enum(name, values, doc):
        cases = "\n".join(f"    case {swift_case(v)}" for v in values)
        return f"/// {doc}\npublic enum {name}: UInt8, Sendable, CaseIterable {{\n{cases}\n}}\n"

    def flat(values, per=12):
        rows = [", ".join(f"0x{v:X}" for v in values[i:i + per]) for i in range(0, len(values), per)]
        return "\n".join(f"        {r}," for r in rows)

    lines = []
    for i in range(0, len(b64), 120):
        lines.append(b64[i:i + 120])
    with open(OUT, "w") as f:
        f.write(f"""// Generated by Tools/gen-unicode-properties.py from the Unicode Character Database {VERSION}.
// Do not edit.

{enum("BidiClass", BIDI, "Bidi_Class (UAX #9).")}
{enum("LineBreakClass", lb_values, "Line_Break (UAX #14), short value names.")}
{enum("Script", sc_values, "Script (ISO 15924 codes, as in PropertyValueAliases).")}
{enum("GraphemeBreak", GCB, "Grapheme_Cluster_Break (UAX #29).")}
{enum("IndicConjunctBreak", INCB, "Indic_Conjunct_Break (UAX #29).")}
{enum("EastAsianWidth", EAW, "East_Asian_Width (UAX #11).")}
{enum("JoiningType", JT, "Joining_Type (Arabic shaping); U is non-joining.")}
{enum("IndicSyllabicCategory", isc_values, "Indic_Syllabic_Category.")}
{enum("IndicPositionalCategory", ipc_values, "Indic_Positional_Category.")}
enum UnicodeData {{
    static let version = "{VERSION}"
    static let blockShift = {shift}
    static let stage1Count = {len(stage1)}
    static let stage2Count = {len(stage2)}
    static let paletteCount = {len(palette)}

    /// stage1 (u16 × {len(stage1)}) | stage2 (u16 × {len(stage2)}) | palette (u64 × {len(palette)}), little-endian.
    static let packed = \"\"\"
{chr(10).join(lines)}
\"\"\"

    /// Script_Extensions: (first, last, set index) triples, sorted.
    static let scriptExtensionRanges: [UInt32] = [
{flat([x for r in scx for x in r])}
    ]

    /// Script sets referenced by `scriptExtensionRanges` (Script raw values).
    static let scriptExtensionSets: [[UInt8]] = [
{chr(10).join("        [" + ", ".join(str(x) for x in s) + "]," for s in scx_sets)}
    ]

    /// Bidi_Paired_Bracket: (code point, pair, 0 open / 1 close) triples, sorted.
    static let brackets: [UInt32] = [
{flat([x for r in sorted(brackets) for x in r])}
    ]

    /// Bidi_Mirroring_Glyph: (code point, mirror) pairs, sorted.
    static let mirrors: [UInt32] = [
{flat([x for r in sorted(mirrors) for x in r])}
    ]
}}
""")
    print("wrote", OUT, file=sys.stderr)

    os.makedirs(TESTS, exist_ok=True)
    for name in ("BidiCharacterTest.txt", "LineBreakTest.txt", "GraphemeBreakTest.txt"):
        data = open(path(name), "rb").read()
        with open(os.path.join(TESTS, name + ".gz"), "wb") as f:
            f.write(gzip.compress(data, compresslevel=9, mtime=0))
    path("BidiTest.txt")  # large: tests read it from .cache when present


if __name__ == "__main__":
    main()
