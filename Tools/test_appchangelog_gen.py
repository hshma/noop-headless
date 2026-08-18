#!/usr/bin/env python3
"""Pins the generated Apple in-app "What's New" entry shape.

The generator inserts Release blocks into AppChangelog.swift and bumps its currentVersion. These
tests pin the emitted shape and the title-refresh behaviour — re-running after editing the headline
must update the entry in place, not leave it stale or mint a duplicate.
"""
import importlib.util
import pathlib
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
_spec = importlib.util.spec_from_file_location("acg", ROOT / "Tools/appchangelog-gen.py")
acg = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(acg)

TITLE = "Battery saver quiets the gauges, and instant chart loads"


class EscapingTests(unittest.TestCase):

    def test_quotes_and_backslashes_are_escaped(self):
        self.assertEqual(r'a \"b\" \\ c', acg.esc_sw('a "b" \\ c'))


class EmittedBlockTests(unittest.TestCase):

    WN = {"title": TITLE, "date": "July 2026", "items": ["**One.** A thing."]}

    def test_swift_title_is_a_literal(self):
        """SwiftUI auto-extracts into the catalog, so the Swift title stays a literal."""
        block = acg.sw_block("9.2.1", self.WN)
        self.assertIn(f'title: "{TITLE}"', block)

    def test_items_are_literals(self):
        block = acg.sw_block("9.2.1", self.WN)
        self.assertIn('"**One.** A thing."', block)


class TitleRefreshTests(unittest.TestCase):
    """Re-running after editing the headline must update the entry, not leave it stale.

    apply() skips an entry that already exists but re-applies its title line, so an edited headline
    updates the card rather than leaving the previous one in place.
    """

    SW_HEAD = "enum AppChangelog {\n    static let currentVersion = \"0.0.0\"\n    static let releases: [Release] = [\n"
    SW_TAIL = "    ]\n}\n"

    def _file(self, body):
        f = tempfile.NamedTemporaryFile("w", suffix=".swift", delete=False)
        f.write(self.SW_HEAD + body + self.SW_TAIL)
        f.close()
        return pathlib.Path(f.name)

    ENTRY = ('        Release(\n'
             '            version: "9.9.9",\n'
             '            title: "Old title",\n'
             '            date: "July 2026",\n'
             '            items: [\n'
             '                "**One.** A thing.",\n'
             '            ],\n'
             '        ),\n')

    def test_existing_entry_gets_its_title_updated(self):
        path = self._file(self.ENTRY)
        acg.apply(path, "static let releases: [Release] = [\n", "IGNORED", "9.9.9",
                  r'(static let currentVersion = ")[^"]*(")', r'\g<1>9.9.9\g<2>',
                  title_line='title: "New title",')
        out = path.read_text()
        self.assertIn('title: "New title"', out)
        self.assertNotIn('title: "Old title"', out)
        path.unlink()

    def test_it_does_not_duplicate_the_entry(self):
        path = self._file(self.ENTRY)
        acg.apply(path, "static let releases: [Release] = [\n", "SHOULD_NOT_APPEAR", "9.9.9",
                  r'(static let currentVersion = ")[^"]*(")', r'\g<1>9.9.9\g<2>',
                  title_line='title: "New title",')
        out = path.read_text()
        self.assertEqual(1, out.count('version: "9.9.9"'))
        self.assertNotIn("SHOULD_NOT_APPEAR", out)
        path.unlink()

    def test_unchanged_title_is_left_alone(self):
        path = self._file(self.ENTRY)
        acg.apply(path, "static let releases: [Release] = [\n", "IGNORED", "9.9.9",
                  r'(static let currentVersion = ")[^"]*(")', r'\g<1>9.9.9\g<2>',
                  title_line='title: "Old title",')
        out = path.read_text()
        self.assertEqual(1, out.count('title: "Old title"'))
        self.assertEqual(1, out.count('version: "9.9.9"'))
        self.assertIn('static let currentVersion = "9.9.9"', out)   # the constant DOES move
        path.unlink()


if __name__ == "__main__":
    unittest.main()