"""Verify the literal version metadata read by KOReader plugin managers."""

import argparse
from pathlib import Path
import re
import sys


# Require a literal field. ZenPM scans the Lua source instead of executing it;
# Storefront also extracts metadata from remote source and release archives.
SEMVER = r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?"


def literal_version(path, field):
    text = path.read_text(encoding="utf-8")
    # Standalone table field, not a comment, function, or expression.
    pattern = rf"""^\s*{field}\s*=\s*(["'])([^"']+)\1\s*,?\s*$"""
    matches = re.findall(pattern, text, re.MULTILINE)
    if len(matches) != 1:
        raise ValueError(f"{path}: expected exactly one literal {field} field")
    return matches[0][1]


def check_versions(root, tag=None):
    source = (root / "VERSION").read_text(encoding="utf-8").strip()
    if not re.fullmatch(SEMVER, source):
        raise ValueError(f"VERSION: invalid version {source!r}")
    versions = {
        "VERSION": source,
        "_meta.lua": literal_version(root / "_meta.lua", "version"),
        "kt/core/constants.lua": literal_version(
            root / "kt/core/constants.lua", "VERSION"
        ),
    }
    if tag is not None:
        if not tag.startswith("v"):
            raise ValueError(f"Release tag must start with v: {tag!r}")
        versions["release tag"] = tag[1:]
    if len(set(versions.values())) != 1:
        details = ", ".join(f"{name}={value}" for name, value in versions.items())
        raise ValueError(f"Version metadata mismatch: {details}")
    return source


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--tag", help="Release tag, e.g. v1.0.1")
    args = parser.parse_args()
    try:
        version = check_versions(args.root, args.tag)
    except (OSError, ValueError) as error:
        print(error, file=sys.stderr)
        return 1
    print(f"Version metadata matches: {version}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
