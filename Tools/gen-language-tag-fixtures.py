#!/usr/bin/env python3
"""BCP 47 → OpenType tag fixtures for the Typography Language tests.

Builds a list of language tags (every language in HarfBuzz's tables, examples of every
complex rule, regions, scripts, extended languages, private-use -hbot/-hbsc subtags and
malformed ones), maps each with HarfBuzz's hb_ot_tags_from_script_and_language through a
small C dumper linked against the installed libharfbuzz, and writes
Packages/SignalCodecs/Tests/TypographyTests/Resources/language-tags.json.

Usage: Tools/gen-language-tag-fixtures.py   (needs libharfbuzz 15.2 via pkg-config, clang)
"""
import json
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TABLE = os.path.join(ROOT, ".cache/harfbuzz-15.2.0/src/hb-ot-tag-table.hh")
OUT = os.path.join(ROOT, "Packages/SignalCodecs/Tests/TypographyTests/Resources/language-tags.json")

DUMPER = r"""
#include <hb-ot.h>
#include <stdio.h>
#include <string.h>
int main (void) {
  char line[512];
  while (fgets (line, sizeof line, stdin)) {
    line[strcspn (line, "\n")] = 0;
    hb_tag_t scripts[3], langs[3];
    unsigned sc = 3, lc = 3;
    hb_ot_tags_from_script_and_language (HB_SCRIPT_LATIN, hb_language_from_string (line, -1), &sc, scripts, &lc, langs);
    printf ("%s\t", line);
    for (unsigned i = 0; i < lc; i++) printf ("%s%08X", i ? "," : "", langs[i]);
    printf ("\t%08X\n", sc ? scripts[0] : 0);
  }
  return 0;
}
"""


def tags():
    text = open(TABLE, encoding="utf-8").read()
    out = []
    for m in re.finditer(r"HB_TAG\('(.)','(.)','(.)',' '\),\s*HB_TAG", text):
        out.append("".join(m.groups()).strip())
    for m in re.finditer(r"\{HB_TAG\('(.)','(.)','(.)',' '\),\s*\d+", text):
        out.append("".join(m.groups()).strip())
    for m in re.finditer(r"^  HB_TAG\('(.)','(.)','(.)',' '\),\s*/\* .* != ", text, re.M):
        out.append("".join(m.groups()).strip())
    start = text.index("hb_ot_tags_from_complex_language (const char")
    body = text[start:text.index("hb_ot_ambiguous_tag_to_language")]
    first = ""
    for line in body.splitlines():
        c = re.match(r"\s*case '(.)':", line)
        if c:
            first = c.group(1)
        for s in re.findall(r'subtag_matches \(p, limit, "([^"]+)"', line):
            out += ["und" + s, "en" + s, "el" + s + "-x-foo", "x" + s]
        for s in re.findall(r'strcmp \(&lang_str\[1\], "([^"]+)"\)', line):
            out += [first + s, first + s + "-x"]
        for s in re.findall(r'lang_matches \(&lang_str\[1\], limit, "([^"]+)"', line):
            out += [first + s, first + s + "-x-abc", first + s + "x", first + s[:-1]]
        m = re.search(r'strncmp \(&lang_str\[1\], "([^"]+)", \d+\)', line)
        if m:
            pending = first + m.group(1)
        for s in re.findall(r'subtag_matches \(lang_str, limit, "([^"]+)"', line):
            out += [pending + "hant" + s, pending + "abc" + s + "-x-y", pending + s[1:]]
    out += [
        "en", "en-US", "EN_us", "sr", "sr-Latn-RS", "SR_Latn_RS", "zh", "zh-cn", "zh-sg", "zh-tw", "zh-hk", "zh-mo",
        "zh-hans", "zh-hant", "zh-hant-hk", "zh-Hant-mo", "zh-yue", "zh-cmn-hant", "yue", "ar-arz", "ms-zsm",
        "pl", "tr", "az", "az-arab", "ro", "mo", "fa", "ur", "ja", "ko", "dv", "ber", "und", "und-fonipa",
        "x-hbot-test", "x-hbotabc", "en-x-hbotabcd", "en-x-hbsclatn", "x-hbsc-6c61746e", "en-x-hbot-44464c54",
        "x-hbscdflt", "en-x-hbsc", "a", "ab", "abc", "abcd", "abcde-fgh", "abcdef-ghi-jkl", "e-x", "en--us",
        "ssssssssssssssssssssssssssssssssssssssssssssssssssssssssssssssssss-sub", "qaa", "qtz", "art-lojban",
        "i-klingon", "sgn-be-fr", "gsw", "nds", "en-gb-oed", "zh-min-nan", "cel-gaulish", "-en", "en-", "x-",
    ]
    seen = set()
    return [t for t in out if not (t in seen or seen.add(t))]


def main():
    flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "harfbuzz"], text=True).split()
    with tempfile.TemporaryDirectory() as d:
        src = os.path.join(d, "dump.c")
        exe = os.path.join(d, "dump")
        open(src, "w").write(DUMPER)
        subprocess.check_call(["clang", "-O1", "-o", exe, src] + flags)
        out = subprocess.run([exe], input="\n".join(tags()) + "\n", capture_output=True, text=True, check=True).stdout
    cases = []
    for line in out.splitlines():
        lang, ot, script = line.split("\t")
        cases.append({"language": lang, "tags": ot.split(",") if ot else [], "script": script})
    with open(OUT, "w", encoding="utf-8") as f:
        json.dump({"generator": "hb_ot_tags_from_script_and_language (HarfBuzz 15.2, script latn)", "cases": cases},
                  f, indent=0)
        f.write("\n")
    print(f"{len(cases)} cases → {os.path.relpath(OUT, ROOT)}")


if __name__ == "__main__":
    sys.exit(main())
