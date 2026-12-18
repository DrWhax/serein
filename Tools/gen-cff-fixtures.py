#!/usr/bin/env python3
"""Builds the CFF test font and its outline oracle for TypographyTests.

  Tools/gen-cff-fixtures.py   (needs fontTools; the repo's .cache/pyenv has it)

Writes Packages/SignalCodecs/Tests/TypographyTests/Resources/cff-operators.otf, a name-keyed
CFF font whose hand-written Type 2 charstrings use every operator the parser supports
(hints and masks, all line/curve operators, the four flex forms, local and global
subroutines, arithmetic and storage, seac accented glyphs), and cff-operators.json, each glyph's outline as drawn
by fontTools' charstring interpreter from the saved file.
"""
import json
import os
import sys

from fontTools.cffLib import CharStrings, GlobalSubrsIndex, SubrsIndex
from fontTools.fontBuilder import FontBuilder
from fontTools.misc.psCharStrings import T2CharString
from fontTools.pens.recordingPen import DecomposingRecordingPen, RecordingPen
from fontTools.ttLib import TTFont

OUT = os.path.join(os.path.dirname(__file__), "..", "Packages", "SignalCodecs", "Tests", "TypographyTests", "Resources")

# Local subrs (bias 107 for < 1240 subrs): index i is called as i - 107.
LOCAL = [
    [10, 20, "rlineto", "return"],                       # 0: a line
    [-107 + 0, "callsubr", 30, 0, "rlineto", "return"],  # 1 → 0, nested
    [100, 0, "rlineto", "return"],                       # 2
]
GLOBAL = [
    [0, 50, "rlineto", -107 + 2, "callsubr", "return"],  # 0: global calling local
    [5, 5, 5, 5, 5, 5, "rrcurveto", "return"],           # 1
]

GLYPHS = {
    ".notdef": [500, "endchar"],
    "lines": [
        600, 100, 0, "rmoveto",
        100, 0, 0, 100, -100, 0, "rlineto",
        50, "hmoveto", 40, 30, 20, "hlineto",
        60, "vmoveto", 25, 35, 45, 55, "vlineto",
        "endchar",
    ],
    "curves": [
        700, 0, 50, 300, 40, "hstem", 20, 60, "vstem",
        50, 50, "rmoveto",
        10, 20, 30, 40, 50, 60, 5, 5, 5, 5, 5, 5, "rrcurveto",
        7, 10, 20, 30, 40, 1, 2, 3, 4, "hhcurveto",
        8, 10, 20, 30, 40, 50, 60, 70, 80, "vvcurveto",
        10, 20, 30, 40, 50, 60, 70, 80, 9, "hvcurveto",
        10, 20, 30, 40, 50, 60, 70, 80, "vhcurveto",
        10, 20, 30, 40, 50, 60, 15, 25, "rcurveline",
        5, 6, 7, 8, 10, 20, 30, 40, 50, 60, "rlinecurve",
        "endchar",
    ],
    "flex": [
        100, 100, "rmoveto",
        10, 0, 20, 5, 30, 0, 40, 0, 20, -5, 10, 0, 50, "flex",
        10, 20, 5, 30, 40, 50, 60, "hflex",
        10, 2, 20, 5, 30, 40, 50, -3, 60, "hflex1",
        10, 2, 20, 5, 30, 1, 40, -1, 20, -5, 15, "flex1",
        2, 10, 5, 20, 1, 30, -1, 40, -5, 20, 15, "flex1",
        "endchar",
    ],
    "subrs": [
        0, 0, "rmoveto",
        -107 + 1, "callsubr",
        -107 + 0, "callgsubr",
        -107 + 1, "callgsubr",
        "endchar",
    ],
    "arith": [
        0, 0, "rmoveto",
        # 7 3 sub → 4; 4 5 mul → 20; 20 2 div → 10; neg → -10; abs → 10 (dx)
        7, 3, "sub", 5, "mul", 2, "div", "neg", "abs",
        # 1 6 dup add → 1 12; exch → 12 1; drop → 12 (dy)
        1, 6, "dup", "add", "exch", "drop",
        "rlineto",
        # put/get: store 33 in slot 3, read it back; ifelse picks 33 (1 <= 2)
        33, 3, "put", 3, "get", 44, 1, 2, "ifelse", 0, "rlineto",
        # index and roll: 1 2 3 → 0 index → 1 2 3 3; 4 1 roll → 3 1 2 3; drop drop → 3 1
        1, 2, 3, 0, "index", 4, 1, "roll", "drop", "drop", "rlineto",
        # eq / and / or / not: 5 5 eq → 1; 1 0 and → 0; not → 1; 0 or → 1
        5, 5, "eq", 0, "and", "not", 0, "or", 1, "rlineto",
        "endchar",
    ],
    "masks": [
        650, 0, 20, 100, 20, "hstemhm", 10, 20, 50, 20, "hintmask", bytes([0b11110000]),
        0, 0, "rmoveto", 100, 0, "rlineto",
        "cntrmask", bytes([0b10100000]),
        0, 100, "rlineto", "hintmask", bytes([0b01010000]),
        -100, 0, "rlineto",
        "endchar",
    ],
    "numbers": [
        0, 0, "rmoveto",
        1000, -1000, "rlineto",      # 28 i16 / 247–254 forms
        1131, -1131, "rlineto",      # 28
        12.5, -0.25, "rlineto",      # 255 16.16 fixed
        -108, 108, "rlineto",        # 251 / 247
        "endchar",
    ],
    "contours": [
        0, 0, "rmoveto", 100, 0, 0, 100, "rlineto",
        200, 0, "rmoveto", 50, 0, 0, 50, -50, 0, "rlineto",
        0, -200, "rmoveto", 10, 10, "rlineto", -10, -10, "rlineto",   # closes on itself
        "endchar",
    ],
    "open": [ 0, 0, "rmoveto", 100, 100, "rlineto", "endchar" ],
    "lonemove": [ 0, 0, "rmoveto", 100, 100, "rmoveto", 10, 0, 0, 10, "rlineto", "endchar" ],
    # seac: endchar with base and accent StandardEncoding codes ('A' 65, acute 194), the accent
    # offset by (adx, ady); with and without a width first.
    "A": [0, 0, "rmoveto", 300, 700, "rlineto", 300, -700, "rlineto", "endchar"],
    "acute": [100, 0, "rmoveto", 80, 120, "rlineto", -30, 10, "rlineto", "endchar"],
    "Aacute": [600, 220, 640, 65, 194, "endchar"],
    "Abreve": [-20, 30, 65, 194, "endchar"],
}

# fontTools does not run the arithmetic operators: the oracle for these glyphs is drawn from an
# equivalent program, worked out by hand from the comments above.
EQUIVALENT = {
    "arith": [0, 0, "rmoveto", 10, 12, "rlineto", 33, 0, "rlineto", 3, 1, "rlineto", 1, 1, "rlineto", "endchar"],
}


def main():
    order = list(GLYPHS)
    fb = FontBuilder(1000, isTTF=False)
    fb.font.recalcBBoxes = False  # would run the arithmetic charstrings
    fb.setupGlyphOrder(order)
    fb.setupCharacterMap({0x41 + i: n for i, n in enumerate(order[1:])})
    gsubrs = GlobalSubrsIndex()
    for p in GLOBAL:
        gsubrs.append(T2CharString(program=p))
    lsubrs = SubrsIndex()
    for p in LOCAL:
        lsubrs.append(T2CharString(program=p))
    charStrings = {n: T2CharString(program=p) for n, p in GLYPHS.items()}
    fb.setupCFF("CFFOperators", {"FullName": "CFF Operators"}, charStrings, {})
    cff = fb.font["CFF "].cff
    top = cff.topDictIndex[0]
    cff.GlobalSubrs = gsubrs
    top.GlobalSubrs = gsubrs
    top.Private.Subrs = lsubrs
    for name in order:
        cs = top.CharStrings[name]
        cs.private = top.Private
        cs.globalSubrs = gsubrs
    fb.setupHorizontalMetrics({n: (600, 0) for n in order})
    fb.setupHorizontalHeader(ascent=800, descent=-200)
    fb.setupNameTable({"familyName": "CFF Operators", "styleName": "Regular"})
    fb.setupOS2()
    fb.setupPost()
    path = os.path.join(OUT, "cff-operators.otf")
    fb.save(path)

    font = TTFont(path, recalcBBoxes=False)
    gs = font.getGlyphSet()
    top = font["CFF "].cff.topDictIndex[0]
    oracle = []
    for gid, name in enumerate(font.getGlyphOrder()):
        pen = DecomposingRecordingPen(gs)
        if name in EQUIVALENT:
            cs = T2CharString(program=EQUIVALENT[name], private=top.Private, globalSubrs=top.GlobalSubrs)
            cs.draw(pen)
        else:
            gs[name].draw(pen)
        oracle.append({"glyph": gid, "name": name,
                       "ops": [[op, [list(map(float, p)) for p in args]] for op, args in pen.value]})
    with open(os.path.join(OUT, "cff-operators.json"), "w") as f:
        json.dump(oracle, f, indent=1)
    print(f"wrote {path} ({os.path.getsize(path)} bytes), {len(oracle)} glyphs")


if __name__ == "__main__":
    sys.exit(main())
