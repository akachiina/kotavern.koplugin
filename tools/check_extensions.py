#!/usr/bin/env python3
"""Validate every extension manifest the plugin ships or can load.

Usage: python3 tools/check_extensions.py (run from the plugin root).

Catches, before a device does, the failures the host can only report late:
a manifest that is not JSON, a folder id the loader would reject, an entry
file that is missing, an api_version the host cannot serve, an unknown
permission name (silently ignored by the host, so the extension would run
with less access than its author thinks) and a loading_order that is not a
number. Exit 0 = pass.
"""
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOST = os.path.join(ROOT, "kt_extensions.lua")

# Fields the host reads. Anything else is carried but unused, so it is only a
# warning (SillyTavern manifests carry css/js/i18n that mean nothing here).
KNOWN = {"id", "name", "version", "author", "description", "api_version",
         "entry", "loading_order", "default_enabled", "permissions",
         "settings"}
REQUIRED = ("name",)
ID_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]*$")


def host_contract():
    """API_VERSION and the permission names, read from the host itself so the
    checker can never drift from the code it checks."""
    with open(HOST, encoding="utf-8") as f:
        source = f.read()
    version = re.search(r"Extensions\.API_VERSION\s*=\s*(\d+)", source)
    if not version:
        raise SystemExit("kt_extensions.lua: Extensions.API_VERSION not found")
    block = re.search(r"Extensions\.PERMISSIONS\s*=\s*\{(.*?)\n\}", source, re.S)
    if not block:
        raise SystemExit("kt_extensions.lua: Extensions.PERMISSIONS not found")
    permissions = re.findall(r'"([^"]+)"', block.group(1))
    return int(version.group(1)), set(permissions)


def manifests():
    roots = [os.path.join(ROOT, "extensions")]
    data = os.environ.get("KOTAVERN_DATA_EXTENSIONS")
    if data:
        roots.append(data)
    for root in roots:
        if not os.path.isdir(root):
            continue
        for name in sorted(os.listdir(root)):
            path = os.path.join(root, name, "manifest.json")
            if os.path.exists(path):
                yield root, name, path


def check_one(root, folder, path, api_version, permissions, problems, warns):
    label = os.path.relpath(path, ROOT)
    if not ID_PATTERN.match(folder):
        problems.append(f"{label}: folder name {folder!r} is not a valid id "
                        "(letters, digits, '_' and '-')")
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except ValueError as error:
        problems.append(f"{label}: invalid JSON ({error})")
        return
    if not isinstance(data, dict):
        problems.append(f"{label}: the manifest must be a JSON object")
        return

    for field in REQUIRED:
        if not str(data.get(field) or "").strip():
            problems.append(f"{label}: missing {field!r}")

    declared = data.get("api_version")
    if declared is not None:
        if not isinstance(declared, int) or declared < 1:
            problems.append(f"{label}: api_version must be a positive integer")
        elif declared > api_version:
            problems.append(f"{label}: needs extension API {declared}, "
                            f"this plugin serves {api_version}")

    entry = str(data.get("entry") or "init.lua")
    if ".." in entry or entry.startswith("/"):
        problems.append(f"{label}: entry {entry!r} points outside the folder")
    elif not os.path.exists(os.path.join(root, folder, entry)):
        problems.append(f"{label}: entry file {entry!r} does not exist")

    order = data.get("loading_order")
    if order is not None and not isinstance(order, (int, float)):
        problems.append(f"{label}: loading_order must be a number")

    raw = data.get("permissions")
    if raw is not None:
        if not isinstance(raw, list):
            problems.append(f"{label}: permissions must be a list")
        elif raw != ["all"]:
            for name in raw:
                if name == "all":
                    problems.append(f"{label}: 'all' cannot be mixed with "
                                    "other permissions")
                elif name not in permissions:
                    problems.append(f"{label}: unknown permission {name!r} "
                                    f"(known: {', '.join(sorted(permissions))})")

    schema = data.get("settings")
    if schema is not None and not isinstance(schema, dict):
        problems.append(f"{label}: settings must be an object")

    for field in sorted(set(data) - KNOWN):
        warns.append(f"{label}: unknown field {field!r} (ignored)")


def main():
    api_version, permissions = host_contract()
    problems, warns, count = [], [], 0
    for root, folder, path in manifests():
        count += 1
        check_one(root, folder, path, api_version, permissions, problems, warns)
    for line in warns:
        print("warn: " + line)
    for line in problems:
        print("FAIL: " + line)
    print(f"checked {count} extension manifest(s) against API {api_version}")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
