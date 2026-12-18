#!/usr/bin/env python3
"""Complex-script shaping fixtures on macOS system fonts for SignalCodecs/Typography.

Runs hb-shape (HarfBuzz, what Chromium shapes with) over sentences in Arabic, Hebrew, the
Indic scripts, Thai, Lao, Khmer, Myanmar, Hangul and other scripts, with the macOS system
fonts that have OpenType layout for them, and writes glyph ids, clusters (code point
indices), advances and offsets to
Packages/SignalCodecs/Tests/TypographyTests/Resources/shaping-system.json.
Fonts with an AAT morx table (the macOS Sinhala, Lao, Khmer, Malayalam and Tibetan fonts,
Apple Color Emoji) are shaped with morx, as HarfBuzz does. Only the shaped output is written, never font data; the Swift test skips fonts the machine
does not have.

Usage: Tools/gen-system-shaping-fixtures.py   (macOS, hb-shape on PATH)
"""
import json
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "Packages/SignalCodecs/Tests/TypographyTests/Resources/shaping-system.json")
F = "/System/Library/Fonts/"
S = "/System/Library/Fonts/Supplemental/"

ARABIC = [
    "السلام عليكم ورحمة الله وبركاته",
    "مرحبا بالعالم! كيف حالك اليوم؟",
    "بِسْمِ اللَّهِ الرَّحْمَٰنِ الرَّحِيمِ",
    "لا إله إلا الله، لأن الأمر لله",
    "١٢٣٤٥ ٦٧٨٩٠ والرقم 2025",
    "كتـــاب ـــ ـبـ",
    "ب\u200dب \u200cب ب\u200c\u200dب",
    "این یک متن فارسی است که می‌خواهیم آزمایش کنیم.",
    "یہ اردو کا ایک جملہ ہے۔ پاکستان زندہ باد",
    "ٱلْحَمْدُ لِلَّهِ رَبِّ ٱلْعَٰلَمِينَ",
    "ﷲ ﷺ ﻻ ﺑ ﺒ",
    "ئۆ ۋ ڭ ڤ چ گ پ ژ",
]
HEBREW = [
    "שלום עולם! מה שלומך?",
    "בְּרֵאשִׁית בָּרָא אֱלֹהִים אֵת הַשָּׁמַיִם וְאֵת הָאָרֶץ",
    "עִבְרִית 123 (סוגריים) [מרובעים]",
    "שָׁלוֹם וּבְרָכָה, יְרוּשָׁלַיִם",
    "ﬠ ﬡ שּׁ בּ",
]
DEVANAGARI = [
    "नमस्ते दुनिया! आप कैसे हैं?",
    "हिन्दी भारत की राजभाषा है।",
    "क्षत्रिय त्रिशूल श्रीमान् द्वार",
    "र्क र्क्ष कृ हृदय प्रकृति",
    "मराठी भाषा महाराष्ट्राची आहे",
    "संस्कृतम् ॐ नमः शिवाय",
    "क़ ख़ ग़ ज़ ड़ ढ़ फ़ य़",
    "क्\u200dष क्\u200cष द्ध द्व ङ्क",
    "१२३ ४५६ ७८९०",
    "र्\u200d र\u200d्",
]
BENGALI = [
    "আমি বাংলায় গান গাই",
    "ক্ষ জ্ঞ শ্রী র্ক স্ত্র",
    "কি কী কু কূ কৃ কে কৈ কো কৌ",
    "বাংলাদেশ ভারত ১২৩",
]
GUJARATI = ["ગુજરાતી ભાષા", "ક્ષ જ્ઞ શ્રી ર્ક દ્ધ", "કિ કી કુ કે કૈ કો કૌ"]
TELUGU = ["తెలుగు భాష", "క్ష శ్రీ ర్క స్త్ర", "కి కీ కు కూ కె కే కై కొ కో"]
GURMUKHI = ["ਪੰਜਾਬੀ ਭਾਸ਼ਾ", "ਸ੍ਰੀ ਪ੍ਰੇਮ ਕ੍ਰਿਪਾ", "ਕਿ ਕੀ ਕੁ ਕੂ ਕੇ ਕੈ ਕੋ ਕੌ ਕੰ ਕਂ"]
KANNADA = ["ಕನ್ನಡ ಭಾಷೆ", "ಕ್ಷ ಶ್ರೀ ರ್ಕ ಸ್ತ್ರ", "ಕಿ ಕೀ ಕು ಕೂ ಕೆ ಕೇ ಕೈ ಕೊ ಕೋ"]
ORIYA = ["ଓଡ଼ିଆ ଭାଷା", "କ୍ଷ ଶ୍ରୀ ର୍କ ସ୍ତ୍ର", "କି କୀ କୁ କୂ କେ କୈ କୋ କୌ"]
TAMIL = ["தமிழ் மொழி", "க்ஷ ஸ்ரீ கொ கோ கௌ", "கி கீ கு கூ கெ கே கை"]
SINHALA = ["සිංහල භාෂාව", "ශ්‍රී ක්‍ෂ ක්‍ය", "කි කී කු කූ කෙ කේ කො කෝ"]
THAI = ["ภาษาไทย สวัสดีครับ", "น้ำ ป่า ฝ้าย ฟ้า ปิ่น", "กำ ก่ำ ก้ำ ญู ฐุ ฎุ", "ประเทศไทย ๑๒๓"]
LAO = ["ພາສາລາວ ສະບາຍດີ", "ນ້ຳ ກຳ ກ່ຳ ປູ່"]
KHMER = ["ភាសាខ្មែរ សួស្តី", "ក្រុង ស្ត្រី ព្រះ", "កើ កៀ កឿ កោះ", "ក៏ ក់ ក៍ ក៌"]
MYANMAR = ["မြန်မာဘာသာ မင်္ဂလာပါ", "ကြွ ကျွ ပြည် ကွ", "သင်္ချိုင်း ဗုဒ္ဓ", "၁၂၃ ၄၅၆"]
HANGUL = ["한국어 안녕하세요", "\u1100\u1161\u11A8 \u1100\u1161 \u1112\u1161\u11AB", "\u1100\u1161\u302E 가\u302F"]
ETHIOPIC = ["ሰላም ለዓለም", "ኢትዮጵያ ፲፪፫"]
SYRIAC = ["ܫܠܡܐ ܥܠܡܐ", "ܐܢܐ ܡܢ ܐܬܘܪ"]
THAANA = ["ދިވެހި ބަސް", "މާލެ ސިޓީ"]
MONGOLIAN = ["ᠮᠣᠩᠭᠣᠯ ᠬᠡᠯᠡ", "ᠠ᠋ ᠡ᠌"]
NKO = ["ߒߞߏ ߞߊ߲ߜߍ", "ߊ߬ ߌ߬"]
JAVANESE = ["ꦲꦏ꧀ꦱꦫꦗꦮ", "ꦧꦱꦗꦮ"]
TAI_THAM = ["ᨧᩮᩢ᩠ᨿᨦᩉ᩠ᨾᩲ᩵", "ᨣᩴ᩠ᨾᩮᩥᨦ"]
CHAKMA = ["𑄌𑄋𑄴𑄟𑄳𑄦", "𑄃𑄧𑄏𑄛𑄖𑄴"]
BATAK = ["ᯘᯮᯒᯖ᯲ ᯅᯖᯂ᯲"]
TIBETAN = ["བོད་སྐད་", "སྒྲུབ་ བསྒྲུབས་ ཀྵ ཧཱུྃ", "ཀི ཀུ ཀེ ཀོ ཀཾ ཀྃ ཀྐ"]
MALAYALAM = ["മലയാളം ഭാഷ", "ക്ഷ ശ്രീ ര്ക സ്ത്ര", "കി കീ കു കൂ കെ കേ കൈ കൊ കോ", "ൺ ൻ ർ ൽ ൾ ക്‍"]
EMOJI = ["👨‍👩‍👧‍👦 👩🏽‍💻", "👍🏽 🇳🇱 🏳️‍🌈", "❤️ 1️⃣ #️⃣ ©️", "🧑🏿‍🤝‍🧑🏻 👩‍❤️‍👨"]
BALINESE = ["ᬅᬓ᭄ᬱᬭᬩᬮᬶ", "ᬲ᭄ᬯᬲ᭄ᬢ᭄ᬬᬲ᭄ᬢᬸ"]
SUNDANESE = ["ᮃᮊ᮪ᮞᮛ ᮞᮥᮔ᮪ᮓ"]
NEWA = ["𑐣𑐾𑐥𑐵𑐮𑐶 𑐮𑐶𑐥𑐶"]
TIFINAGH = ["ⵜⴰⵎⴰⵣⵉⵖⵜ"]
ADLAM = ["𞤀𞤣𞤤𞤢𞤥 𞤆𞤵𞤤𞤢𞤪"]
ROHINGYA = ["𐴌𐴟𐴇𐴥𐴝𐴚𐴒𐴙𐴝"]

FONTS = [
    (F + "SFArabic.ttf", 0, "arab", "rtl", ARABIC),
    (F + "NotoNastaliq.ttc", 0, "arab", "rtl", ARABIC[:4] + ARABIC[8:9]),
    (S + "Tahoma.ttf", 0, "arab", "rtl", ARABIC),
    (F + "SFHebrew.ttf", 0, "hebr", "rtl", HEBREW),
    (S + "Arial.ttf", 0, "hebr", "rtl", HEBREW),
    (F + "Kohinoor.ttc", 0, "deva", "ltr", DEVANAGARI),
    (S + "ITFDevanagari.ttc", 0, "deva", "ltr", DEVANAGARI),
    (F + "KohinoorBangla.ttc", 0, "beng", "ltr", BENGALI),
    (F + "KohinoorGujarati.ttc", 0, "gujr", "ltr", GUJARATI),
    (F + "KohinoorTelugu.ttc", 0, "telu", "ltr", TELUGU),
    (F + "MuktaMahee.ttc", 0, "guru", "ltr", GURMUKHI),
    (F + "NotoSansKannada.ttc", 0, "knda", "ltr", KANNADA),
    (F + "NotoSansOriya.ttc", 0, "orya", "ltr", ORIYA),
    (S + "Tamil Sangam MN.ttc", 0, "taml", "ltr", TAMIL),
    (F + "ThonburiUI.ttc", 0, "thai", "ltr", THAI),
    (F + "NotoSansMyanmar.ttc", 0, "mymr", "ltr", MYANMAR),
    (F + "AppleSDGothicNeo.ttc", 0, "hang", "ltr", HANGUL),
    (S + "KefaIII.ttf", 0, "ethi", "ltr", ETHIOPIC),
    (S + "NotoSansSyriac-Regular.ttf", 0, "syrc", "rtl", SYRIAC),
    (S + "NotoSansThaana-Regular.ttf", 0, "thaa", "rtl", THAANA),
    (S + "NotoSansMongolian-Regular.ttf", 0, "mong", "ltr", MONGOLIAN),
    (S + "NotoSansNKo-Regular.ttf", 0, "nkoo", "rtl", NKO),
    (S + "NotoSansJavanese-Regular.otf", 0, "java", "ltr", JAVANESE),
    (S + "NotoSansTaiTham-Regular.ttf", 0, "lana", "ltr", TAI_THAM),
    (S + "NotoSansChakma-Regular.ttf", 0, "cakm", "ltr", CHAKMA),
    (S + "NotoSansBatak-Regular.ttf", 0, "batk", "ltr", BATAK),
    (S + "NotoSerifBalinese-Regular.ttf", 0, "bali", "ltr", BALINESE),
    (S + "NotoSansSundanese-Regular.ttf", 0, "sund", "ltr", SUNDANESE),
    (S + "NotoSansNewa-Regular.ttf", 0, "newa", "ltr", NEWA),
    (S + "NotoSansTifinagh-Regular.otf", 0, "tfng", "ltr", TIFINAGH),
    (S + "NotoSansAdlam-Regular.ttf", 0, "adlm", "rtl", ADLAM),
    (S + "NotoSansHanifiRohingya-Regular.ttf", 0, "rohg", "rtl", ROHINGYA),
    # AAT morx fonts.
    (S + "Kailasa.ttc", 0, "tibt", "ltr", TIBETAN),
    (S + "Malayalam Sangam MN.ttc", 0, "mlym", "ltr", MALAYALAM),
    (S + "Malayalam MN.ttc", 0, "mlym", "ltr", MALAYALAM),
    (S + "Sinhala Sangam MN.ttc", 0, "sinh", "ltr", SINHALA),
    (S + "Lao Sangam MN.ttf", 0, "laoo", "ltr", LAO),
    (S + "Khmer Sangam MN.ttf", 0, "khmr", "ltr", KHMER),
    (F + "Apple Color Emoji.ttc", 0, "zyyy", "ltr", EMOJI),
    # AAT kerx state machines (format 1 stacks, format 4 ankr attachment) and kern format 1.
    (S + "Telugu MN.ttc", 0, "telu", "ltr", TELUGU),
    (S + "Kannada MN.ttc", 0, "knda", "ltr", KANNADA),
    (S + "Oriya MN.ttc", 0, "orya", "ltr", ORIYA),
    (S + "Bangla MN.ttc", 0, "beng", "ltr", BENGALI),
    (S + "Gujarati Sangam MN.ttc", 0, "gujr", "ltr", GUJARATI),
    (S + "Myanmar MN.ttc", 0, "mymr", "ltr", MYANMAR),
    (F + "ArialHB.ttc", 0, "hebr", "rtl", HEBREW),
    (F + "GeezaPro.ttc", 0, "arab", "rtl", ARABIC),
    (S + "Farisi.ttf", 0, "arab", "rtl", ARABIC),
    (S + "Waseem.ttc", 0, "arab", "rtl", ARABIC),
]


def shape(path, index, script, direction, text):
    cmd = ["hb-shape", "--font-funcs=ot", "--no-glyph-names", "--output-format=json", f"--face-index={index}",
           f"--script={script}", f"--direction={direction}",
           "--unicodes=" + ",".join(f"U+{ord(c):04X}" for c in text), path]
    out = subprocess.check_output(cmd, text=True, env=dict(os.environ, LC_ALL="C", LANG="C"))
    return json.loads(out)


def main():
    version = subprocess.check_output(["hb-shape", "--version"], text=True).splitlines()[0]
    cases = []
    for path, index, script, direction, texts in FONTS:
        if not os.path.exists(path):
            print(f"skip {path}", file=sys.stderr)
            continue
        for text in texts:
            glyphs = shape(path, index, script, direction, text)
            cases.append({
                "font": path, "index": index, "script": script, "direction": direction, "text": text,
                "glyphs": [[g["g"], g["cl"], g["ax"], g["ay"], g["dx"], g["dy"]] for g in glyphs],
            })
    with open(OUT, "w", encoding="utf-8") as f:
        json.dump({"generator": version, "cases": cases}, f, ensure_ascii=False, indent=0)
        f.write("\n")
    print(f"{len(cases)} cases → {os.path.relpath(OUT, ROOT)} ({version})")


if __name__ == "__main__":
    sys.exit(main())
