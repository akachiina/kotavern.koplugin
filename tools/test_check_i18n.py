#!/usr/bin/env python3
"""Regression tests for the locale coverage gate."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


CHECKER = Path(__file__).resolve().with_name("check_i18n.py")
LANGUAGES = ("pt_BR", "es", "ja", "zh_CN", "ko", "de", "fr", "it")


class CheckI18nTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        (self.root / "locales").mkdir()
        (self.root / "example.lua").write_text('local x = _("Message: %s")\n', encoding="utf-8")
        for language in LANGUAGES:
            self.catalog(language).write_text(
                'msgid "Message: %s"\nmsgstr "Translation: %s"\n', encoding="utf-8"
            )

    def tearDown(self):
        self.directory.cleanup()

    def catalog(self, language):
        return self.root / "locales" / (language + ".po")

    def run_checker(self):
        return subprocess.run(
            [sys.executable, str(CHECKER)], cwd=self.root, text=True, capture_output=True
        )

    def test_complete_catalogs_pass(self):
        self.assertEqual(self.run_checker().returncode, 0)

    def test_new_language_catalog_is_required(self):
        self.catalog("ja").unlink()
        result = self.run_checker()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("ja.po", result.stdout)

    def test_missing_placeholder_fails(self):
        self.catalog("zh_CN").write_text(
            'msgid "Message: %s"\nmsgstr "消息"\n', encoding="utf-8"
        )
        result = self.run_checker()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("zh_CN.po", result.stdout)


if __name__ == "__main__":
    unittest.main()
