#!/usr/bin/env python3
"""Tonewell Field system permission texts in every app language: <lproj>/InfoPlist.strings from i18n/field/strings.json.
Run by the build. A language without its own text gets the English one.
usage: make_infoplist_strings.py <strings.json> <the app's resources folder>"""
import json, os, sys

KEYS = {"NSPhotoLibraryAddUsageDescription": "legal.system.photos_add", "NSFaceIDUsageDescription": "legal.system.face_id"}
FOLDER = {"zh-CN": "zh-Hans", "zh-TW": "zh-Hant"}
table = json.load(open(sys.argv[1], encoding="utf-8"))
for lang in table["meta"]["languages"]:
    lines = []
    for plist, key in KEYS.items():
        entry = table["strings"][key]
        text = entry.get(lang) or entry.get("zh-Hans" if lang == "zh-CN" else "en") or entry["en"]
        lines.append('"%s" = %s;' % (plist, json.dumps(text, ensure_ascii=False)))
    folder = os.path.join(sys.argv[2], FOLDER.get(lang, lang) + ".lproj")
    os.makedirs(folder, exist_ok=True)
    with open(os.path.join(folder, "InfoPlist.strings"), "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
