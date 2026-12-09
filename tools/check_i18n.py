#!/usr/bin/env python3
"""Check every shipped locale for coverage and format-placeholder parity.
Usage: python3 tools/check_i18n.py (run from the plugin root)."""
from collections import Counter
import glob
import json
import os
import re
import sys

PAT = re.compile(r'_\("((?:[^"\\]|\\.)*)"\)')
PLACEHOLDER = re.compile(r"%(?:[-+#0 ]*\d*(?:\.\d+)?[cdiouxXeEfgGqs])")
LANGUAGES = ("pt_BR", "es", "ja", "zh_CN", "ko", "de", "fr", "it")


def parse_po(content):
    """Return (msgid -> msgstr, duplicated msgids).

    A PO entry may be split over several lines (msgid "a" then "b"): the old
    one-line regex could not see those, so a wrapped long string looked
    translated while it was absent, and those entries never failed the gate.
    """
    entries = {}
    duplicates = []
    state = {"id": None, "str": None, "field": None}

    def flush():
        msgid, value = state["id"], state["str"]
        if msgid is not None and value is not None:
            if msgid in entries:
                duplicates.append(msgid)
            else:
                entries[msgid] = value
        state["id"] = state["str"] = state["field"] = None

    for line in content.splitlines():
        if line.startswith("msgid "):
            flush()
            state["id"] = json.loads(line[6:])
            state["field"] = "id"
        elif line.startswith("msgstr "):
            state["str"] = json.loads(line[7:])
            state["field"] = "str"
        elif line.startswith('"') and state["field"]:
            state[state["field"]] += json.loads(line)
        elif not line.strip():
            flush()
    flush()
    return entries, duplicates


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
        try:
            entries, duplicates = parse_po(content)
        except ValueError as error:
            print(f"{lang}.po: invalid entry: {error}")
            failed = True
            continue
        for msgid in duplicates:
            print(f"{lang}.po: duplicate msgid {msgid!r}")
            failed = True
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
