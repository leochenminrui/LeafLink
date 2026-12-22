"""Release preparation, notes and the decision to publish. Uses temporary files and Git repositories."""
import contextlib
import io
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


PROJECT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PROJECT / "scripts"))
import prepare_release as release  # noqa: E402


CHANGELOG = """# Changelog

# English

## Unreleased

- Faster sync.

# 简体中文

## 未发布

- 同步更快。

# 日本語

## 未リリース

- 同期が速くなりました。
"""


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        (self.root / "mac").mkdir()
        shutil.copy(PROJECT / release.PLIST, self.root / release.PLIST)
        self.set_plist("2.1.0", 3)
        self.write(CHANGELOG)

    def set_plist(self, version, build):
        path = self.root / release.PLIST
        text = release.set_plist_value(path.read_text(encoding="utf-8"), "CFBundleShortVersionString", version)
        path.write_text(release.set_plist_value(text, "CFBundleVersion", build), encoding="utf-8")

    def write(self, text):
        (self.root / release.CHANGELOG).write_text(text, encoding="utf-8")

    def read(self):
        return (self.root / release.CHANGELOG).read_text(encoding="utf-8")

    def versions(self):
        info = plistlib.loads((self.root / release.PLIST).read_bytes())
        return info["CFBundleShortVersionString"], info["CFBundleVersion"]

    def add_entries(self):
        text = self.read()
        for language in release.LANGUAGES:
            text = text.replace(language["unreleased"] + "\n", language["unreleased"] + "\n\n- Next change.\n")
        self.write(text)

    def test_repository_files_can_be_released(self):
        self.assertIn("## What's changed", release.notes(PROJECT))

    def test_first_release_keeps_the_declared_version(self):
        self.assertEqual(release.prepare(self.root, "none", "2026-01-02"), "2.1.0")
        self.assertEqual(self.versions(), ("2.1.0", "3"))
        self.assertEqual(self.read().count("## 2.1.0 - 2026-01-02\n\n- "), 3)
        self.assertIn("commits/v2.1.0", release.notes(self.root))
        self.add_entries()
        with self.assertRaises(SystemExit):
            release.prepare(self.root, "none")

    def test_bump_changes_version_build_and_changelog(self):
        release.prepare(self.root, "none", "2026-01-02")
        self.add_entries()
        self.assertEqual(release.prepare(self.root, "patch", "2026-01-03"), "2.1.1")
        self.assertEqual(self.versions(), ("2.1.1", "4"))
        notes = release.notes(self.root)
        self.assertEqual(notes.count("- Next change."), 3)
        self.assertNotIn("Faster sync", notes)
        self.assertIn("compare/v2.1.0...v2.1.1", notes)
        self.assertEqual(release.next_version("2.1.9", "minor"), "2.2.0")
        self.assertEqual(release.next_version("2.1.9", "major"), "3.0.0")

    def test_every_language_needs_entries(self):
        self.write(CHANGELOG.replace("- 同步更快。\n", ""))
        before = self.read()
        with self.assertRaises(SystemExit):
            release.prepare(self.root, "patch")
        self.assertEqual((self.read(), self.versions()), (before, ("2.1.0", "3")))

    def test_decision(self):
        passed = ("completed", "success")
        for expected, ci, tag in (("release", passed, None), ("release", passed, "a"), ("error", passed, "b"),
                                  ("error", None, None), ("skip", ("in_progress", None), None),
                                  ("error", ("completed", "failure"), None)):
            with self.subTest(ci=ci, tag=tag):
                self.assertEqual(release.decide("v1.0.0", "a", ci, tag)[0], expected)

    def git(self, *args):
        env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_SYSTEM": os.devnull}
        return subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", *args],
                              cwd=self.root, env=env, check=True, stdout=subprocess.PIPE, text=True).stdout.strip()

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")

    def test_check_releases_only_a_prepared_unpublished_version(self):
        self.git("init", "-q")
        self.commit("Add the app")
        here = os.getcwd()
        self.addCleanup(os.chdir, here)
        os.chdir(self.root)
        ci, published, merged = {}, set(), set()

        def check(dry_run=False):
            out = io.StringIO()
            with mock.patch.object(release, "ci_state", lambda repo, sha: ci.get(sha)), \
                    mock.patch.object(release, "merged_to_main", lambda repo, sha: sha in merged), \
                    mock.patch.object(release, "is_published", lambda repo, tag: tag in published), \
                    mock.patch.object(release, "tag_commit", lambda tag: None), \
                    contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
                if not release.check(self.root, "owner/repo", dry_run):
                    return None
            return dict(line.split("=", 1) for line in out.getvalue().splitlines())

        # Merging this flow, or any later change, releases nothing by itself.
        self.assertEqual(check()["release"], "false")
        self.assertEqual(check(dry_run=True)["release"], "true")

        # Two commits pushed together: CI only ran on the second one.
        release.prepare(self.root, "none")
        self.commit("Release 2.1.0")
        tested = self.commit("Fix a typo")
        self.assertIsNone(check())
        ci[tested] = ("completed", "success")
        ci[self.commit("Later change")] = ("completed", "success")
        self.assertEqual(check()["release"], "false")  # direct push
        merged.add(tested)
        result = check()
        self.assertEqual((result["release"], result["sha"], result["tag"]), ("true", tested, "v2.1.0"))

        published.add("v2.1.0")
        self.assertEqual(check()["release"], "false")


if __name__ == "__main__":
    unittest.main()
