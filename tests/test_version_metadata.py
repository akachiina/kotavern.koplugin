"""Check the version guard against release and installer metadata fixtures."""

from pathlib import Path
import re
import tempfile
import unittest
from check_version import check_versions


class VersionMetadataTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / "kt/core").mkdir(parents=True)
        (self.root / "VERSION").write_text("1.0.1\n", encoding="utf-8")
        (self.root / "kt/core/constants.lua").write_text(
            'return {\n    VERSION = "1.0.1",\n}\n', encoding="utf-8"
        )
        self.meta = self.root / "_meta.lua"
        self.meta.write_text(
            'return {\n    version = "1.0.1",\n}\n', encoding="utf-8"
        )

    def test_matching_release(self):
        self.assertEqual(check_versions(self.root, "v1.0.1"), "1.0.1")
        # Mirrors ZenPM's source regex and Storefront's textual metadata parser.
        source = self.meta.read_text(encoding="utf-8")
        zenpm = re.search(r"""\bversion\s*=\s*["']([^"']+)["']""", source)
        storefront = re.search(r"""version\s*=\s*['"]([^'"]+)['"]""", source)
        self.assertEqual(zenpm.group(1), "1.0.1")
        self.assertEqual(storefront.group(1), "1.0.1")

    def test_stale_plugin_version(self):
        self.meta.write_text('return {\n    version = "0.1.0",\n}\n', encoding="utf-8")
        with self.assertRaisesRegex(ValueError, r"_meta.lua=0\.1\.0"):
            check_versions(self.root)

    def test_stale_runtime_version(self):
        (self.root / "kt/core/constants.lua").write_text(
            'return {\n    VERSION = "0.1.0",\n}\n', encoding="utf-8"
        )
        with self.assertRaisesRegex(ValueError, r"constants.lua=0\.1\.0"):
            check_versions(self.root)

    def test_wrong_release_tag(self):
        with self.assertRaisesRegex(ValueError, r"release tag=1\.0\.2"):
            check_versions(self.root, "v1.0.2")

    def test_dynamic_metadata_rejected(self):
        self.meta.write_text("return {\n    version = getVersion(),\n}\n", encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "literal version"):
            check_versions(self.root)

    def test_commented_version_rejected(self):
        self.meta.write_text('return {\n    -- version = "1.0.1",\n}\n', encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "literal version"):
            check_versions(self.root)


if __name__ == "__main__":
    unittest.main()
