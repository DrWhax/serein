#!/usr/bin/env python3
"""HarfBuzz's in-house shaping tests as glyph-id fixtures for SignalCodecs/Typography.

The in-house tests (test/shape/data/in-house in the HarfBuzz source) list expected output by
glyph name; Typography reads no glyph names. This reruns every test line through hb-shape
(the same HarfBuzz release, OpenType font functions) with glyph ids, clusters, advances and
offsets, and writes .cache/hb-inhouse.json next to the HarfBuzz checkout. The fonts stay in
.cache (they are not ours to commit), so TypographyTests/HarfBuzzInHouseTests skips when the
cache is missing.

Usage: Tools/gen-hb-inhouse-fixtures.py
  (clones harfbuzz 15.2.0 into .cache/harfbuzz-15.2.0 if missing; needs hb-shape 15.2.0)
"""
import json
import os
import shlex
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HB = os.path.join(ROOT, ".cache/harfbuzz-15.2.0")
TESTS = os.path.join(HB, "test/shape/data/in-house/tests")
OUT = os.path.join(ROOT, ".cache/hb-inhouse.json")

# Options that change shaping; output-format options are dropped.
KEEP = {"--direction", "--script", "--language", "--features", "--variations", "--cluster-level",
        "--bot", "--eot", "--unicodes-before", "--unicodes-after", "--remove-default-ignorables",
        "--preserve-default-ignorables", "--not-found-variation-selector-glyph", "--face-index",
        "--font-size", "--font-ptem", "--font-ppem", "--font-slant", "--font-bold", "--invisible-glyph"}


def parse_options(text):
    opts = {}
    for tok in shlex.split(text):
        if not tok.startswith("--"):
            continue
        key, _, value = tok.partition("=")
        if key in KEEP:
            opts[key[2:]] = value if value else True
    return opts


def main():
    if not os.path.isdir(HB):
        subprocess.check_call(["git", "clone", "--depth=1", "--branch=15.2.0",
                               "https://github.com/harfbuzz/harfbuzz.git", HB])
    version = subprocess.check_output(["hb-shape", "--version"], text=True).splitlines()[0]
    env = dict(os.environ, LC_ALL="C", LANG="C")
    cases = []
    for name in sorted(os.listdir(TESTS)):
        if not name.endswith(".tests"):
            continue
        shapers_ok = True
        for raw in open(os.path.join(TESTS, name), encoding="utf-8"):
            line = raw.strip()
            if line.startswith("@shapers="):
                shapers_ok = "ot" in line.split("=", 1)[1].split("#")[0].strip().split(",")
            if not line or line.startswith("#") or line.startswith("@") or not shapers_ok:
                continue
            fields = line.split(";")
            if len(fields) < 4:
                continue
            font = os.path.normpath(os.path.join(TESTS, fields[0]))
            opts = parse_options(fields[1])
            unicodes = fields[2]
            cmd = ["hb-shape", "--font-funcs=ot", "--no-glyph-names", "--output-format=json",
                   f"--unicodes={unicodes}", font]
            for k, v in opts.items():
                cmd.append(f"--{k}" if v is True else f"--{k}={v}")
            try:
                out = subprocess.check_output(cmd, text=True, env=env, stderr=subprocess.DEVNULL)
            except subprocess.CalledProcessError:
                continue
            glyphs = json.loads(out)
            cases.append({
                "file": name,
                "font": os.path.relpath(font, ROOT),
                "options": opts,
                "unicodes": unicodes,
                "glyphs": [[g["g"], g["cl"], g["ax"], g["ay"], g["dx"], g["dy"]] for g in glyphs],
            })
    with open(OUT, "w", encoding="utf-8") as f:
        json.dump({"generator": version, "cases": cases}, f)
    print(f"{len(cases)} cases → {os.path.relpath(OUT, ROOT)} ({version})")


if __name__ == "__main__":
    sys.exit(main())
