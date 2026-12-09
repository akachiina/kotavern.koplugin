#!/usr/bin/env python3
"""Check every shipped locale for coverage and format-placeholder parity.
Usage: python3 tools/check_i18n.py (run from the plugin root)."""
from collections import Counter
import glob
import json
import os
import re
import sys

PAT = re.compile(r'_\(\"((?:[^\"\\\\]|\\\\.)*)\"\)')
ENTRY = re.compile(r'(?m)^msgid ("(?:[^"\\]|\\.)*")\nmsgstr ("(?:[^"\\]|\\.)*")$')
PLACEHOLDER = re.compile(r"%(?:[-+#0 ]*\d*(?:\.\d+)?[cdiouxXeEfgGqs])")
LANGUAGES = ("pt_BR", "es", "ja", "zh_CN", "ko", "de", "fr", "it")


def main():
    ids = set()
    for path in glob.glob("**/*.lua", recursive=True):
        # Skip our own tooling, per-device data and the reference clones under
        # ref/ (they are not part of the plugin and have their own i18n).
        if (path.startswith("tools/") or path.startswith("data/")
                or "/data/" in path
                or path.startswith("ref/") or "/ref/" in path):
            continue
        with open(path, encoding="utf-8", errors="replace") as f:
            ids.update(PAT.findall(f.read()))
    failed = False
    for lang in LANGUAGES:
        po_path = os.path.join("locales", lang + ".po")
        if not os.path.exists(po_path):
            print(f"{lang}.po: MISSING FILE")
            failed = True
            continue
        with open(po_path, encoding="utf-8") as f:
            content = f.read()
        entries = {}
        for raw_id, raw_value in ENTRY.findall(content):
            try:
                msgid = json.loads(raw_id)
                value = json.loads(raw_value)
            except ValueError as error:
                print(f"{lang}.po: invalid entry: {error}")
                failed = True
                continue
            if msgid in entries:
                print(f"{lang}.po: duplicate msgid {msgid!r}")
                failed = True
            entries[msgid] = value
        decoded_ids = set()
        for msgid in ids:
            try:
                decoded_ids.add(json.loads('"' + msgid + '"'))
            except ValueError:
                print(f"invalid msgid in source: {msgid!r}")
                failed = True
        missing = sorted(decoded_ids - set(entries))
        if missing:
            print(f"{lang}.po: {len(missing)} missing msgids:")
            for m in missing:
                print(f"  {m!r}")
            failed = True
        for msgid, value in entries.items():
            if msgid and not value:
                print(f"{lang}.po: empty translation for {msgid!r}")
                failed = True
            if Counter(PLACEHOLDER.findall(msgid)) != Counter(PLACEHOLDER.findall(value)):
                print(f"{lang}.po: format placeholders differ for {msgid!r}")
                failed = True
    print(f"checked {len(ids)} msgids")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
