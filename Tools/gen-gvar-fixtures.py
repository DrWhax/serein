#!/usr/bin/env python3
"""Oracle for Typography's gvar support: SignalSymbolsVariable instanced by fontTools.

Writes Packages/SignalCodecs/Tests/TypographyTests/Resources/gvar-symbols.json with, per
weight, every 30th glyph's advance and outline points (fontTools' instancer, coordinates kept
unrounded so the comparison is exact up to float error).
"""
import json, os
from fontTools.ttLib import TTFont
from fontTools.varLib import instancer

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FONT = os.path.join(ROOT, "Packages/SignalUI/Sources/SignalUI/Resources/Fonts/SignalSymbolsVariable.ttf")
OUT = os.path.join(ROOT, "Packages/SignalCodecs/Tests/TypographyTests/Resources/gvar-symbols.json")

def main():
    cases = []
    for wght in (250, 300, 400, 517, 600):
        font = instancer.instantiateVariableFont(TTFont(FONT), {"wght": wght}, inplace=False)
        glyf, hmtx = font["glyf"], font["hmtx"]
        order = font.getGlyphOrder()
        for gid in range(0, len(order), 30):
            name = order[gid]
            coords, ends, flags = glyf[name].getCoordinates(glyf)
            cases.append({"wght": wght, "glyph": gid, "advance": hmtx[name][0],
                          "points": [[float(x), float(y)] for x, y in coords]})
    with open(OUT, "w") as f:
        json.dump({"cases": cases}, f, separators=(",", ":"))
    print(f"{len(cases)} cases -> {OUT}")

if __name__ == "__main__":
    main()
