#!/usr/bin/env python3
"""Shaping oracle fixtures for SignalCodecs/Typography.

Runs HarfBuzz's hb-shape (what Chromium shapes with) over a corpus of strings in Serein's
bundled fonts and writes the glyph ids, clusters (code point indices), advances and offsets
to Packages/SignalCodecs/Tests/TypographyTests/Resources/shaping.json. The Swift tests
compare the pure-Swift shaper against it, so they run without HarfBuzz.

Usage: Tools/gen-shaping-fixtures.py   (needs hb-shape on PATH, e.g. brew install harfbuzz)
"""
import json
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FONTS = os.path.join(ROOT, "Packages/SignalUI/Sources/SignalUI/Resources/Fonts")
OUT = os.path.join(ROOT, "Packages/SignalCodecs/Tests/TypographyTests/Resources/shaping.json")

LATIN = [
    "Hello, world!",
    "The quick brown fox jumps over the lazy dog.",
    "AVA Wave Toyota LT Yo P. F. To",
    "office -> AVA 1/2 é",
    "--> <-- <-> => == != >= <= :-) ;) ...",
    "1x2 3×4 10:30 12:00 PM 4–5 6—7",
    "#hashtag @mention https://signal.org/download?x=1&y=2",
    "Straße Œuvre ĳ Ǆ ǅ ǆ ﬁ ﬂ",
    "Ç ç Ş ş Ğ ğ İ ı Ö ö Ü ü",
    "Ą ą Ę ę Ł ł Ń ń Ó ó Ś ś Ź ź Ż ż",
    "Ελληνικά κείμενα, Αθήνα",
    "Русский текст: съешь же ещё этих мягких французских булок",
    "Українська: ґ є і ї Ґ Є І Ї",
    "e\u0301 a\u0308 o\u0302\u0323 n\u0303 A\u030a",
    "x\u0300\u0301\u0302\u0303\u0304 q\u0327",
    "1234567890 $€£¥ 99.5% ½ ¼ ¾",
    "“Quotes” ‘single’ «guillemets» „German“",
    "a\u00adb soft\u00adhyphen zero\u200bwidth",
    "f\u200dl f\u200cl a\u034fb",
    "Signal Serein — private messenger",
    "AAAA aaaa WWWW wwww iiii IIII",
    "Ĳsselmeer Dvořák Łódź Kraków Zürich",
    "(parens) [brackets] {braces} <angles>",
    "@#$%^&*()_+-=[]{}|;':\",./<>?`~",
    "Tab\tseparated\tvalues",
    "Ⅻ ℃ № ™ © ® ° ±",
    "→ ← ↑ ↓ ↔ ⇒ ⇐ ✓ ✗",
    "0O o0 Il1 rn m cl d",
]

EMOJI = [
    "\U0001F44D",
    "\U0001F44D\U0001F3FD",
    "\u2764\ufe0f",
    "\u2764",
    "\U0001F469\u200d\U0001F469\u200d\U0001F467",
    "\U0001F468\U0001F3FB\u200d\U0001F4BB",
    "\U0001F1F3\U0001F1F1\U0001F1FA\U0001F1F8",
    "\U0001F3F3\ufe0f\u200d\U0001F308",
    "1\ufe0f\u20e3 #\ufe0f\u20e3",
    "\U0001F600\U0001F601\U0001F602\U0001F923",
    "\U0001F9D1\u200d\U0001F91D\u200d\U0001F9D1",
    "\U0001F3F4\U000E0067\U000E0062\U000E0073\U000E0063\U000E0074\U000E007F",
]

CASES = []
for weight in ["Regular", "Medium", "SemiBold", "Bold", "Italic"]:
    for text in LATIN:
        CASES.append((f"Inter-{weight}.ttf", text, ""))
for text in LATIN:
    CASES.append(("Inter-Regular.ttf", text, "liga=0,clig=0,calt=0"))
    CASES.append(("Inter-Regular.ttf", text, "tnum=1"))
    CASES.append(("Inter-Regular.ttf", text, "kern=0"))
for text in EMOJI:
    CASES.append(("SignalEmojiLarge.ttf", text, ""))
for text in LATIN[:6]:
    CASES.append(("MonoSpecial-Regular.ttf", text, ""))


def shape(font, text, features):
    cmd = ["hb-shape", "--no-glyph-names", "--output-format=json", os.path.join(FONTS, font), f"--text={text}"]
    if features:
        cmd.insert(1, f"--features={features}")
    return json.loads(subprocess.check_output(cmd, text=True))


def main():
    version = subprocess.check_output(["hb-shape", "--version"], text=True).splitlines()[0]
    cases = []
    for font, text, features in CASES:
        glyphs = shape(font, text, features)
        cases.append({
            "font": font,
            "text": text,
            "features": features,
            "glyphs": [[g["g"], g["cl"], g["ax"], g["ay"], g["dx"], g["dy"]] for g in glyphs],
        })
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "w", encoding="utf-8") as f:
        json.dump({"generator": version, "cases": cases}, f, ensure_ascii=False, indent=0)
        f.write("\n")
    print(f"{len(cases)} cases → {os.path.relpath(OUT, ROOT)} ({version})")


if __name__ == "__main__":
    sys.exit(main())
