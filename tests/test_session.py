"""Check scheduling and safety features with a fake clock and real repositories."""
from pathlib import Path
from unittest.mock import patch

from leaflink import Session, Project, NetworkError, LinkError, project_id
from test_sync import GitFixture, URL, BASE, write, git, actions


class SessionTests(GitFixture):
    def setUp(self):
        super().setUp()
        self.now = 0
        self.events = []
        self.session = Session(self.events.append, factory=lambda *a, **kw: self.project,
                               clock=lambda: self.now)
        self.addCleanup(self.session.close)

    def command(self, cmd, **kwargs):
        self.session.step(dict(cmd=cmd, **kwargs))
        return self.events[-1]

    def preview(self):
        event = self.command("preview", url=URL, folder=str(self.local), interval=90, delay=5)
        self.assertEqual(event["event"], "preview", event)
        self.assertTrue(Path(event["backupPath"]).is_dir())
        return event

    def start(self):
        self.preview()
        self.assertEqual(self.command("start")["state"], "watching")

    def reopen(self, resume=False):
        self.session.close()
        self.disconnect()
        self.project = self.connect()
        return self.command("preview", url=URL, folder=str(self.local), resume=resume)

    def tick(self, elapsed):
        self.now += elapsed
        self.session.step()

    def test_blank_temporary_token_never_falls_back_to_keychain(self):
        with patch.object(self.session, "factory") as factory:
            for token in ("", " \t\n"):
                with self.assertRaisesRegex(LinkError, "Git 令牌"):
                    self.session.command(dict(cmd="preview", url=URL, folder=str(self.local),
                                              token=token, remember=False))
            factory.assert_not_called()

    def test_watch_bursts_and_pause(self):
        self.start()
        write(self.local, "main.tex", b"draft 1")
        self.tick(1)
        self.tick(4)
        self.assertEqual(self.cloud("main.tex"), BASE)
        write(self.local, "main.tex", b"draft 2")
        self.tick(1)
        self.tick(4)
        self.assertEqual(self.cloud("main.tex"), BASE)
        self.tick(1)
        self.assertEqual(self.cloud("main.tex"), b"draft 2")
        self.assertEqual(self.command("pause")["state"], "paused")
        write(self.local, "refs.bib", b"refs")
        self.tick(200)
        self.assertNotIn("refs.bib", self.cloud_files())
        self.assertEqual(self.command("start")["state"], "watching")
        self.assertEqual(self.cloud("refs.bib"), b"refs")

    def test_web_poll_and_backups(self):
        self.start()
        write(self.web, "main.tex", b"changed on web")
        self.publish()
        self.tick(89)
        self.assertEqual((self.local / "main.tex").read_bytes(), BASE)
        self.tick(1)
        self.assertEqual((self.local / "main.tex").read_bytes(), b"changed on web")
        saved = list((self.project.session / "backups").glob("*/本地/main.tex"))
        self.assertEqual(saved[0].read_bytes(), BASE)
        write(self.local, "main.tex", b"edited again")
        self.command("sync")
        saved = list((self.project.session / "backups").glob("*/网页/main.tex"))
        self.assertEqual(saved[0].read_bytes(), b"changed on web")

    def test_conflict_while_watching(self):
        self.start()
        write(self.local, "main.tex", b"mine")
        write(self.web, "main.tex", b"theirs")
        self.publish()
        blocked = self.command("sync")
        self.assertEqual(blocked["state"], "blocked")
        item = blocked["items"][0]
        self.assertIn("-mine", item["diff"])
        self.assertIn("+theirs", item["diff"])
        self.assertEqual(Path(item["remotePath"]).read_bytes(), b"theirs")
        review = self.command("resolve", path="main.tex", choice="local")
        self.assertEqual(review["event"], "preview")
        self.assertEqual(review["items"][0]["choice"], "local")
        self.tick(180)
        self.assertEqual(self.cloud("main.tex"), b"theirs")
        self.assertEqual(self.command("start")["state"], "watching")
        self.assertEqual(self.cloud("main.tex"), b"mine")

    def test_scope_changes_persist_and_only_apply_after_start(self):
        self.start()
        write(self.local, "main.tex", b"private edits")
        write(self.local, "data/table.csv", b"x,y\n1,2\n")
        write(self.local, "drafts/note.tex", b"notes")
        write(self.local, "code/model.py", b"# private code")
        write(self.web, "appendix.docx", b"remote attachment")
        self.publish()
        settings = dict(inclusions=["appendix.docx", "data/table.csv"],
                        exclusions=["main.tex"], patterns=["drafts/*"])
        review = self.command("scope", **settings)
        self.assertEqual(review["event"], "preview")
        entries = {row["path"]: row for row in review["scope"]}
        self.assertEqual({p for p, row in entries.items() if row["selected"]},
                         {"appendix.docx", "data/table.csv"})
        self.assertFalse(entries["drafts/note.tex"]["editable"])
        self.assertTrue(entries["code/model.py"]["editable"])
        self.assertTrue(entries["main.tex"]["editable"])
        self.assertEqual(actions(review["items"]), {"appendix.docx": "download",
                                                    "data/table.csv": "upload"})
        self.tick(180)
        self.assertFalse((self.local / "appendix.docx").exists())
        self.assertNotIn("data/table.csv", self.cloud_files())
        reopened = self.reopen(resume=True)
        self.assertEqual(reopened["event"], "preview")
        for key, value in settings.items():
            self.assertEqual(reopened[key], value)
        self.assertEqual(self.command("start")["state"], "watching")
        self.assertEqual((self.local / "appendix.docx").read_bytes(), b"remote attachment")
        self.assertEqual(self.cloud("data/table.csv"), b"x,y\n1,2\n")
        self.assertEqual(self.cloud_files(), {"main.tex", "appendix.docx", "data/table.csv"})
        self.assertEqual(self.cloud("main.tex"), BASE)
        self.assertEqual((self.local / "main.tex").read_bytes(), b"private edits")

    def test_scope_priority_and_failed_save(self):
        write(self.local, ".leaflinkignore", b"private.*\n")
        write(self.local, "private.csv", b"protected")
        write(self.local, "code/test.py", b"private")
        self.preview()
        settings = dict(inclusions=["code/test.py", "private.csv"], exclusions=[], patterns=["*.py"])
        result = self.command("scope", **settings)
        protected = [i for i in result["scope"] if i["path"] in settings["inclusions"]]
        self.assertEqual(len(protected), 2)
        self.assertTrue(all(not i["selected"] and not i["editable"] for i in protected))
        rejected = self.command("scope", inclusions=["private.secret"], exclusions=[], patterns=[])
        self.assertEqual(rejected["event"], "error")
        with patch.object(self.project, "_fetch", side_effect=NetworkError("offline")):
            failed = self.command("scope", inclusions=[], exclusions=[], patterns=[])
        self.assertEqual(failed["event"], "error")
        reopened = self.reopen()
        for key, value in settings.items():
            self.assertEqual(reopened[key], value)
        self.assertEqual(actions(reopened["items"]), {"main.tex": "download"})

    def test_review_pauses_and_never_transfers_files(self):
        self.start()
        write(self.local, "local.tex", b"unpublished")
        write(self.web, "remote.tex", b"pending download")
        self.publish()
        before = git(self.remote, "rev-parse", "HEAD")
        review = self.command("review")
        self.assertEqual(review["event"], "preview")
        self.assertEqual(actions(review["items"]), {"local.tex": "upload", "remote.tex": "download"})
        self.tick(200)
        self.assertEqual(self.session.mode, "preview")
        self.assertEqual(git(self.remote, "rev-parse", "HEAD"), before)
        self.assertFalse((self.local / "remote.tex").exists())
        self.assertEqual(self.command("start")["state"], "watching")
        self.assertEqual(self.cloud("local.tex"), b"unpublished")
        self.assertEqual((self.local / "remote.tex").read_bytes(), b"pending download")

    def test_create_uses_fresh_subfolder_without_overwriting(self):
        self.disconnect()
        self.session.factory = lambda folder, url, **kw: Project(
            folder, url, self.state, test_remote=self.remote)
        stem = "Overleaf-" + project_id(URL)[-8:]
        write(self.local, stem + "/main.tex", b"existing paper")
        write(self.local, stem + "-1", b"existing file")
        result = self.command("preview", url=URL, folder=str(self.local), create=True)
        self.assertEqual(result["event"], "preview", result)
        target = Path(result["folder"])
        self.assertEqual(target, self.local / (stem + "-2"))
        self.assertEqual(list(target.iterdir()), [])
        self.assertEqual(self.command("start")["state"], "watching")
        self.assertEqual((target / "main.tex").read_bytes(), BASE)
        self.assertEqual((self.local / stem / "main.tex").read_bytes(), b"existing paper")
        self.assertEqual((self.local / (stem + "-1")).read_bytes(), b"existing file")
        self.assertEqual(self.cloud_files(), {"main.tex"})

    def test_create_cleans_empty_directory_on_failure(self):
        self.disconnect()
        self.session.factory = lambda folder, url, **kw: Project(
            folder, url, self.state, test_remote=self.remote)
        with patch.object(Project, "_fetch", side_effect=NetworkError("offline")):
            result = self.command("preview", url=URL, folder=str(self.local), create=True)
        self.assertEqual(result["event"], "error")
        self.assertEqual(list(self.local.iterdir()), [])

    def test_resume_allows_known_edits_but_requires_preview_for_new_upload(self):
        first = self.command("preview", url=URL, folder=str(self.local), resume=True)
        self.assertEqual(first["event"], "preview")
        self.assertEqual(self.command("start")["state"], "watching")
        self.session.close()
        write(self.local, "main.tex", b"edited while offline")
        self.assertEqual(self.reopen(resume=True)["state"], "watching")
        self.assertEqual(self.cloud("main.tex"), b"edited while offline")
        self.session.close()
        write(self.local, "new.tex", b"private until confirmed")
        result = self.reopen(resume=True)
        self.assertEqual(result["event"], "preview")
        self.assertEqual(actions(result["items"]), {"new.tex": "upload"})
        self.tick(200)
        self.assertNotIn("new.tex", self.cloud_files())
        self.assertEqual(self.command("start")["state"], "watching")
        self.assertEqual(self.cloud("new.tex"), b"private until confirmed")

    def test_resume_requires_review_for_changed_rules_or_deletions(self):
        self.start()
        self.session.close()
        write(self.local, ".leaflinkignore", b"private*\n")
        self.assertEqual(self.reopen(resume=True)["event"], "preview")
        self.assertEqual(self.command("start")["state"], "watching")
        self.session.close()
        (self.local / "main.tex").unlink()
        review = self.reopen(resume=True)
        self.assertEqual(review["event"], "preview")
        self.assertEqual(actions(review["items"]), {"main.tex": "delete_remote"})
        self.assertEqual(self.cloud("main.tex"), BASE)

    def test_new_preview_required(self):
        self.preview()
        write(self.local, "late.tex", b"new")
        self.assertEqual(self.command("start")["event"], "preview")
        self.assertFalse((self.local / "main.tex").exists())
        self.assertNotIn("late.tex", self.cloud_files())
        self.assertEqual(self.command("start")["state"], "watching")
        self.assertEqual(self.cloud("late.tex"), b"new")

    def test_rule_change_and_reinclusion(self):
        write(self.local, ".leaflinkignore", b"secret*\nmain.tex\n")
        write(self.local, "secret.tex", b"notes")
        write(self.local, "main.tex", BASE)
        self.start()
        write(self.web, "main.tex", b"updated")
        self.publish()
        self.command("sync")
        (self.local / ".leaflinkignore").unlink()
        refreshed = self.command("sync")
        self.assertEqual(refreshed["event"], "preview")
        self.assertEqual({i["path"]: i["kind"] for i in refreshed["items"]},
                         {"main.tex":"conflict", "secret.tex":"upload"})
        self.assertEqual(self.cloud("main.tex"), b"updated")
        self.assertNotIn("secret.tex", self.cloud_files())

    def test_interrupted_network(self):
        self.start()
        write(self.local, "main.tex", b"offline")
        with patch.object(self.project, "_fetch", side_effect=NetworkError("offline")):
            self.assertEqual(self.command("sync")["state"], "retry")
            self.tick(30)
        self.tick(59)
        self.assertEqual(self.cloud("main.tex"), BASE)
        self.tick(1)
        self.assertEqual(self.cloud("main.tex"), b"offline")

    def test_concurrent_web_edit_during_push(self):
        self.start()
        write(self.local, "main.tex", b"local edit")
        push = self.project._push
        def race(files):
            write(self.web, "main.tex", b"web edit")
            self.publish()
            push(files)
        with patch.object(self.project, "_push", side_effect=race):
            self.assertEqual(self.command("sync")["state"], "retry")
        self.tick(30)
        self.assertEqual(self.session.mode, "blocked")
        self.assertEqual(self.cloud("main.tex"), b"web edit")
        self.assertEqual((self.local / "main.tex").read_bytes(), b"local edit")

    def test_master_compatibility(self):
        git(self.remote, "branch", "-m", "main", "master")
        write(self.local, "chapter.tex", b"chapter")
        self.start()
        self.assertEqual(self.cloud("chapter.tex"), b"chapter")
        self.assertEqual(self.project.branch, "master")

    def test_destination_move(self):
        self.start()
        other = self.local.parent / "external"
        other.mkdir()
        self.local.rename(self.local.parent / "previous")
        self.local.symlink_to(other, target_is_directory=True)
        self.tick(2)
        self.assertEqual(self.session.mode, "blocked")
        self.assertFalse(list(other.iterdir()))

    def test_addresses(self):
        pid = URL.split("/")[-1]
        for url in (URL, pid, "https://git.overleaf.com/" + pid, "git clone https://git@git.overleaf.com/" + pid):
            self.assertEqual(project_id(url), pid)
        for address in ("https://evil.example/" + pid, "https://git:dummy@git.overleaf.com/" + pid, URL + "/../x"):
            with self.assertRaises(LinkError):
                project_id(address)

    def test_switching_local_git_branch_requests_preview(self):
        git(self.local, "init", "-q", "-b", "writing")
        write(self.local, "main.tex", BASE)
        git(self.local, "add", "main.tex")
        git(self.local, "commit", "-qm", "starting point")
        self.start()
        git(self.local, "switch", "-qc", "notes")
        write(self.local, "main.tex", b"private notes")
        self.tick(1)
        self.tick(5)
        self.assertEqual(self.session.mode, "preview")
        self.assertEqual(self.cloud("main.tex"), BASE)

    def test_late_save_during_web_download(self):
        self.start()
        write(self.web, "main.tex", b"web revision")
        self.publish()
        install = self.project._install
        def race(*args):
            write(self.local, "main.tex", b"latest local save")
            install(*args)
        with patch.object(self.project, "_install", side_effect=race):
            self.assertEqual(self.command("sync")["state"], "retry")
        self.tick(31)
        self.assertEqual(self.session.mode, "blocked")
        self.assertEqual((self.local / "main.tex").read_bytes(), b"latest local save")
        self.assertEqual(self.cloud("main.tex"), b"web revision")
