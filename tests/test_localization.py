"""Check catalog consistency without requiring a macOS build."""
import json
from pathlib import Path
import re
import unittest


MAC = Path(__file__).resolve().parents[1] / "mac"


def unique_keys(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("Duplicate translation key")
    return result


class CatalogTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.table = json.loads((MAC / "Translations.json").read_text(encoding="utf-8"),
                               object_pairs_hook=unique_keys)

    def test_translations_keep_all_placeholders(self):
        slots = re.compile(r"\{\d+\}")
        for group in ("labels", "messages"):
            for key, values in self.table[group].items():
                with self.subTest(key=key):
                    self.assertIsInstance(values, list)
                    self.assertEqual(len(values), 2)
                    for text in values:
                        self.assertTrue(text.strip())
                        self.assertCountEqual(slots.findall(key), slots.findall(text))

    def test_swift_literal_keys_are_present(self):
        keys = set(self.table["labels"]) | set(self.table["messages"])
        lookup = re.compile(r'\bL\(\s*("(?:[^"\\]|\\.)*")')
        for source in MAC.glob("*.swift"):
            with self.subTest(file=source.name):
                literals = lookup.findall(source.read_text(encoding="utf-8"))
                self.assertEqual({json.loads(s) for s in literals} - keys, set())
