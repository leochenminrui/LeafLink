"""Replay the README example with both ends in a temporary directory."""
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from leaflink import Session


class DemoTests(unittest.TestCase):
    def test_fresh_demo_and_conflict(self):
        with tempfile.TemporaryDirectory() as tmp, patch("leaflink.DEFAULT_STATE", Path(tmp)), \
                patch.object(Path, "home", return_value=Path(tmp)):
            session = Session(lambda event: None)
            try:
                session.command({"cmd": "demo", "uid": "00000000-0000-4000-8000-000000000002"})
                project = session.project
                self.assertEqual(session.mode, "watching")
                self.assertEqual({item["path"]: item["kind"] for item in project.last_changes}, {
                    "local-notes.tex": "upload",
                    "main.tex": "download",
                    "notes.tex": "download",
                    "sections/method.tex": "download",
                    "sections/results.tex": "download",
                    "web-notes.tex": "download",
                })
                for side, kind in (("local", "upload"), ("remote", "download")):
                    session.command({"cmd": "simulate", "side": side})
                    self.assertEqual([item["kind"] for item in project.last_changes], [kind])
                session.command({"cmd": "simulate", "side": "conflict"})
                self.assertEqual(session.mode, "blocked")
                notes = project.folder / "notes.tex"
                self.assertIn("{local ", notes.read_text())
                session.command({"cmd": "resolve", "path": "notes.tex", "choice": "remote"})
                self.assertEqual(session.mode, "preview")
                self.assertIn("{local ", notes.read_text())
                session.command({"cmd": "start"})
                self.assertEqual(session.mode, "watching")
                self.assertIn("{web ", notes.read_text())
            finally:
                session.close()
