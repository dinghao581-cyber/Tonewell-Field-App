#!/usr/bin/env python3
"""Tonewell Field strings: merge translated tables and check completeness.
usage: i18n_check.py check <strings.json>
       i18n_check.py merge <strings.json> <folder with <code>.json files>"""
import json, re, sys
from collections import OrderedDict

LANGS = ["zh-TW", "ja", "ko", "de", "fr", "es", "it", "pt-BR", "nl", "sv", "nb", "pl", "cs", "tr", "ru", "id", "vi", "th",
         "ar", "fa", "ur", "he", "uk", "my", "ps", "ckb", "hi", "bn", "ta", "te", "mr", "ne", "si", "km", "lo", "ms", "fil",
         "sw", "am", "ha", "ro", "pt-PT"]
ALL = ["zh-CN", "en"] + LANGS
KEEP = {"Tonewell Field", "HEIC", "JPEG", "RAW", "Face ID"}  # values that may stay English
# Reviewed 2026-11-29: the same spelling is the normal word (or accepted loanword) in that language.
SAME_OK = set("""tone.exposure fil|tone.tint nl|tone.tint fil|enc.passphrase de|enc.passphrase it|enc.passphrase fil|enc.viewer fr|cover.mode.ellipse de|cover.mode.ellipse sv|cover.mode.ellipse tr|cover.mode.ellipse id|cover.mode.ellipse ha|cover.mode.polygon de|cover.mode.polygon sv|cover.mode.polygon fil|cover.mode.polygon ha|cover.mode.brush fil|cover.mode.text de|cover.mode.text sv|cover.mode.text cs|cover.mode.text ro|cover.mode.person nb|batch.photo fr""".split("|"))
PLACEHOLDER = re.compile(r"\{[a-z_]+\}")


def problems(table):
    found = []
    strings = table["strings"]
    if table["meta"]["languages"] != ALL:
        found.append("meta.languages is not the 44-language list")
    for key, entry in strings.items():
        expected = sorted(PLACEHOLDER.findall(entry["en"]))
        for lang in ALL + ["zh-Hans"]:
            value = entry.get(lang)
            if not isinstance(value, str) or not value.strip():
                found.append(f"{key} {lang}: missing")
                continue
            if sorted(PLACEHOLDER.findall(value)) != expected:
                found.append(f"{key} {lang}: placeholders {PLACEHOLDER.findall(value)} != {expected}")
            if value != value.strip():
                found.append(f"{key} {lang}: leading/trailing space")
            if lang in LANGS and value == entry["en"] and value not in KEEP and len(entry["en"]) > 3 \
                    and f"{key} {lang}" not in SAME_OK:
                found.append(f"{key} {lang}: still English")
    return found


def main():
    mode, path = sys.argv[1], sys.argv[2]
    table = json.load(open(path, encoding="utf-8"), object_pairs_hook=OrderedDict)
    if mode == "merge":
        folder = sys.argv[3]
        for lang in LANGS:
            translated = json.load(open(f"{folder}/{lang}.json", encoding="utf-8"))
            extra = set(translated) - set(table["strings"])
            if extra:
                print(f"{lang}: ignoring unknown keys {sorted(extra)}")
            for key, entry in table["strings"].items():
                if key in translated:
                    entry[lang] = translated[key].strip()
        table["meta"]["languages"] = ALL
        table["meta"]["note"] = ("zh-CN and zh-Hans are the same Simplified Chinese text. Other languages: machine "
                                 "translation (draft + review), not yet checked by native speakers.")
        with open(path, "w", encoding="utf-8") as f:
            json.dump(table, f, ensure_ascii=False, indent=2)
            f.write("\n")
    found = problems(table)
    for line in found[:200]:
        print("FAIL", line)
    if found:
        print(f"FAIL {len(found)} string problems")
        sys.exit(1)
    print(f"PASS strings: {len(table['strings'])} keys x {len(ALL)} languages complete, placeholders intact")


main()
