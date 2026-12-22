"""Exercise LeafLink against a real Git server on disk, without network access."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from leaflink import LinkError, Project


URL = "https://www.overleaf.com/project/0123456789abcdef01234567"
BASE = b"Intro\n1\n2\n3\n4\n5\n6\n7\n8\n9\nConclusion\n"


def git(folder, *args):
    result = subprocess.run(["git", "-C", str(folder), *args], capture_output=True)
    if result.returncode:
        raise AssertionError(f"git {args}: {result.stderr.decode(errors='replace')}")
    return result.stdout


def write(folder, name, data):
    target = folder / name
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(data)


def actions(items):
    return {i["path"]: i["kind"] for i in items}


class GitFixture(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        env = patch.dict(os.environ, {
            "HOME": str(root),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_ALLOW_PROTOCOL": "file",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@example.invalid",
        })
        env.start()
        self.addCleanup(env.stop)
        self.local = root / "本地 论文"
        self.remote = root / "Overleaf server.git"
        self.web = root / "coauthor"
        self.state = root / "state"
        self.local.mkdir()
        self.state.mkdir()
        git(root, "init", "-q", "--bare", "-b", "main", str(self.remote))
        git(root, "clone", "-q", str(self.remote), str(self.web))
        write(self.web, "main.tex", BASE)
        self.publish()
        self.project = self.connect()
        self.addCleanup(self.disconnect)

    def connect(self):
        return Project(self.local, URL, self.state, test_remote=self.remote)

    def disconnect(self):
        if self.project is not None:
            self.project.close()
            self.project = None

    def publish(self):
        git(self.web, "add", "-A")
        git(self.web, "commit", "-qm", "Edit on Overleaf")
        git(self.web, "push", "-q", "origin", "HEAD:main")

    def cloud(self, name):
        return git(self.remote, "show", "HEAD:" + name)

    def cloud_files(self):
        return set(git(self.remote, "ls-tree", "-rz", "--name-only", "HEAD")
                   .decode().rstrip("\0").split("\0"))

    def initial_sync(self):
        self.project.preview()
        self.assertEqual(self.project.sync(), [])
        self.assertEqual((self.local / "main.tex").read_bytes(), BASE)


class SyncTests(GitFixture):
    def test_preview_bidirectional_and_noop(self):
        name = "章节/引言 草稿.tex"
        write(self.local, name, "引言\n".encode())
        before = git(self.remote, "rev-parse", "HEAD")
        plan = self.project.preview()
        self.assertEqual(actions(plan["items"]), {name: "upload", "main.tex": "download"})
        self.assertFalse((self.local / "main.tex").exists())
        self.assertEqual(git(self.remote, "rev-parse", "HEAD"), before)
        self.assertEqual(self.project.sync(), [])
        self.assertEqual(self.cloud(name), "引言\n".encode())
        self.assertEqual((self.local / "main.tex").read_bytes(), BASE)
        after = git(self.remote, "rev-parse", "HEAD")
        self.assertEqual(self.project.sync(), [])
        self.assertEqual(git(self.remote, "rev-parse", "HEAD"), after)

    def test_first_conflict_blocks_other_changes_until_resolved(self):
        write(self.local, "main.tex", b"Local\n")
        write(self.local, "refs.bib", b"@book{a}\n")
        plan = self.project.preview()
        self.assertEqual(actions(plan["items"])["main.tex"], "conflict")
        self.assertTrue(self.project.sync())
        self.assertNotIn("refs.bib", self.cloud_files())
        self.project.resolve("main.tex", "remote")
        self.assertEqual((self.local / "main.tex").read_bytes(), b"Local\n")
        self.assertEqual(self.project.sync(), [])
        self.assertEqual((self.local / "main.tex").read_bytes(), BASE)
        self.assertEqual(self.cloud("refs.bib"), b"@book{a}\n")

    def test_reconnect_keeps_baseline(self):
        write(self.web, "refs.bib", b"original")
        self.publish()
        self.initial_sync()
        self.disconnect()
        write(self.local, "main.tex", b"local version")
        write(self.web, "refs.bib", b"remote version")
        self.publish()
        self.project = self.connect()
        self.assertEqual(actions(self.project.preview()["items"]),
                         {"main.tex": "upload", "refs.bib": "download"})
        self.assertEqual(self.project.sync(), [])
        self.assertEqual(self.cloud("main.tex"), b"local version")
        self.assertEqual((self.local / "refs.bib").read_bytes(), b"remote version")

    def test_disjoint_edits_in_same_file_merge(self):
        self.initial_sync()
        write(self.local, "main.tex", BASE.replace(b"Intro", b"Local intro"))
        write(self.web, "main.tex", BASE.replace(b"Conclusion", b"Web conclusion"))
        self.publish()
        merged = BASE.replace(b"Intro", b"Local intro").replace(b"Conclusion", b"Web conclusion")
        self.assertEqual(actions(self.project.preview()["items"]), {"main.tex": "merge"})
        self.assertEqual(self.project.sync(), [])
        self.assertEqual(self.cloud("main.tex"), merged)
        self.assertEqual((self.local / "main.tex").read_bytes(), merged)

    def test_overlapping_edits_and_stale_decisions(self):
        self.initial_sync()
        write(self.local, "main.tex", b"local 1")
        write(self.web, "main.tex", b"remote 1")
        self.publish()
        self.assertEqual(actions(self.project.sync()), {"main.tex": "conflict"})
        self.project.resolve("main.tex", "local")
        write(self.web, "main.tex", b"remote 2")
        self.publish()
        self.assertEqual(actions(self.project.sync()), {"main.tex": "conflict"})
        self.project.resolve("main.tex", "remote")
        write(self.local, "main.tex", b"local 2")
        self.assertEqual(actions(self.project.sync()), {"main.tex": "conflict"})
        self.assertEqual(self.cloud("main.tex"), b"remote 2")
        self.assertEqual((self.local / "main.tex").read_bytes(), b"local 2")
        self.project.resolve("main.tex", "local")
        self.assertEqual(self.project.sync(), [])
        self.assertEqual(self.cloud("main.tex"), b"local 2")

    def test_deletions_require_choices_in_both_directions(self):
        write(self.web, "one.tex", b"one")
        write(self.web, "two.tex", b"two")
        self.publish()
        self.initial_sync()
        for restore in (True, False):
            with self.subTest(restore=restore):
                (self.local / "one.tex").unlink()
                (self.web / "two.tex").unlink()
                self.publish()
                pending = self.project.sync()
                self.assertEqual(actions(pending), {"one.tex": "delete_remote",
                                                    "two.tex": "delete_local"})
                self.assertEqual(self.cloud("one.tex"), b"one")
                self.assertEqual((self.local / "two.tex").read_bytes(), b"two")
                self.project.resolve("one.tex", "remote" if restore else "local")
                self.project.resolve("two.tex", "local" if restore else "remote")
                self.assertEqual(self.project.sync(), [])
                for name in ("one.tex", "two.tex"):
                    self.assertEqual((self.local / name).exists(), restore)
                    self.assertEqual(name in self.cloud_files(), restore)
                git(self.web, "pull", "--ff-only", "origin", "main")

    def test_local_git_is_untouched_and_compiler_outputs_stay_local(self):
        git(self.local, "init", "-q", "-b", "draft")
        for name in (".notes.tex", ".private/info.tex", "main.log", "main.aux",
                     "build/draft.tex", "main.pdf", "private.secret"):
            write(self.local, name, b"private")
        git(self.local, "add", "-A")
        git(self.local, "commit", "-qm", "Personal history")
        write(self.local, "private.secret", b"staged")
        git(self.local, "add", "private.secret")
        head = git(self.local, "rev-parse", "HEAD")
        index = git(self.local, "ls-files", "--stage")
        write(self.local, "figures/plot.pdf", b"%PDF-1.5\0\xff")
        write(self.web, "extra.unknown", b"remote only")
        self.publish()
        self.initial_sync()
        self.assertEqual(self.cloud_files(), {"main.tex", "figures/plot.pdf", "extra.unknown"})
        self.assertEqual(self.cloud("figures/plot.pdf"), b"%PDF-1.5\0\xff")
        self.assertEqual(self.cloud("extra.unknown"), b"remote only")
        self.assertFalse((self.local / "extra.unknown").exists())
        self.assertEqual(git(self.local, "rev-parse", "HEAD"), head)
        self.assertEqual(git(self.local, "branch", "--show-current"), b"draft\n")
        self.assertEqual(git(self.local, "ls-files", "--stage"), index)

    def test_binary_conflict_requires_manual_choice(self):
        name = "figures/x.png"
        write(self.web, name, b"\x89PNG\0a")
        self.publish()
        self.initial_sync()
        write(self.local, name, b"\x89PNG\0b")
        write(self.web, name, b"\x89PNG\0c")
        self.publish()
        self.assertEqual(actions(self.project.sync()), {name: "conflict"})
        self.project.resolve(name, "remote")
        self.assertEqual(self.project.sync(), [])
        self.assertEqual((self.local / name).read_bytes(), b"\x89PNG\0c")

    def test_single_writer(self):
        self.initial_sync()
        with self.assertRaises(LinkError):
            self.connect().close()
        self.disconnect()
        self.project = self.connect()
        self.assertEqual(self.project.preview()["items"], [])

    def test_nested_projects_block_both_orders_and_release_locks(self):
        child = self.local / "group" / "paper"
        child.mkdir(parents=True)
        alias = self.local.parent / "child-alias"
        alias.symlink_to(child, target_is_directory=True)

        def connect_child():
            return Project(alias, "2" * 24, self.state, test_remote=self.remote)

        with self.assertRaisesRegex(LinkError, "重叠"):
            connect_child().close()
        self.disconnect()
        self.project = connect_child()
        with self.assertRaisesRegex(LinkError, "重叠"):
            self.connect().close()
        self.disconnect()
        self.project = self.connect()
        self.assertEqual(self.project.folder, self.local)

    def test_sibling_projects_can_run_together(self):
        sibling = self.local.parent / (self.local.name + " 2")
        sibling.mkdir()
        other = Project(sibling, "2" * 24, self.state, test_remote=self.remote)
        self.addCleanup(other.close)
        self.disconnect()
        self.project = self.connect()
        self.assertEqual(other.folder, sibling)

    def test_symlinks_cannot_export_or_overwrite_other_files(self):
        self.initial_sync()
        external = self.local.parent / "outside"
        write(external, "secret.tex", b"private")
        (self.local / "alias").symlink_to(external, target_is_directory=True)
        (self.local / "shortcut.tex").symlink_to(external / "secret.tex")
        write(self.web, "alias/remote.tex", b"server")
        self.publish()
        try:
            self.project.sync()
        except LinkError:
            pass  # Refusing the entire operation is also safe.
        self.assertFalse((external / "remote.tex").exists())
        self.assertEqual((external / "secret.tex").read_bytes(), b"private")
        self.assertNotIn("shortcut.tex", self.cloud_files())
        self.assertNotIn("alias/secret.tex", self.cloud_files())


if __name__ == "__main__":
    unittest.main()
