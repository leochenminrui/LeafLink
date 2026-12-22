"""Replay the README example with both ends in a temporary directory."""
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from leaflink import Session


class DemoTests(unittest.TestCase):
    def test_deleted_web_note_and_reset_keep_previous_demo(self):
        with tempfile.TemporaryDirectory() as tmp, patch("leaflink.DEFAULT_STATE", Path(tmp)), \
                patch.object(Path, "home", return_value=Path(tmp)):
            events = []
            session = Session(events.append)

            def command(cmd, **kwargs):
                session.step(dict(cmd=cmd, **kwargs))
                return events[-1]

            try:
                self.assertEqual(command("demo", uid="00000000-0000-4000-8000-000000000002")["state"], "watching")
                old = session.project
                note = old.folder / "web-notes.tex"
                original = note.read_bytes()
                note.unlink()
                blocked = command("sync")
                self.assertEqual(blocked["state"], "blocked")
                self.assertEqual([(i["path"], i["kind"]) for i in blocked["items"]],
                                 [("web-notes.tex", "delete_remote")])
                command("resolve", path=note.name, choice="local")
                self.assertEqual(command("start")["state"], "watching")
                failure = command("simulate", side="remote")
                self.assertEqual(failure["state"], "blocked")
                self.assertIn("web-notes.tex", failure["message"])
                self.assertIn("重置示例", failure["message"])

                draft = old.folder / "local-notes.tex"
                draft.write_bytes(b"work saved in the old demo")
                self.assertEqual(command("demo", uid="00000000-0000-4000-8000-000000000003")["state"], "watching")
                fresh = session.project
                self.assertNotEqual(fresh.folder, old.folder)
                self.assertNotEqual(fresh.remote, old.remote)
                self.assertNotEqual(fresh.session, old.session)
                new_note = fresh.folder / note.name
                self.assertEqual(new_note.read_bytes(), original)
                self.assertEqual(command("simulate", side="remote")["state"], "watching")
                self.assertNotEqual(new_note.read_bytes(), original)
                self.assertEqual(draft.read_bytes(), b"work saved in the old demo")
                self.assertFalse(note.exists())
                self.assertTrue((Path(old.remote) / "HEAD").is_file())
                backups = list((old.session / "backups").glob("*/网页/web-notes.tex"))
                self.assertEqual([file.read_bytes() for file in backups], [original])
            finally:
                session.close()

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
