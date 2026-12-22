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

    def test_files_refresh_preserves_pending_save_and_pause(self):
        self.start()
        write(self.local, "draft.tex", b"not yet uploaded")
        write(self.web, "remote.tex", b"not yet downloaded")
        self.publish()
        self.tick(1)
        self.tick(2)
        snapshot, stamp = self.project.snapshot.copy(), self.session.stamp.copy()
        head, cache = self.project.head, self.project.cache.copy()
        result = self.command("files")
        self.assertEqual(result["event"], "files")
        self.assertEqual(result["count"], 3)
        self.assertEqual({i["path"]: i["source"] for i in result["scope"]},
                         {"main.tex": "两端", "draft.tex": "本地", "remote.tex": "网页"})
        self.assertEqual(self.session.mode, "watching")
        self.assertEqual((self.session.due, self.session.check), (6, 90))
        self.assertEqual((self.project.snapshot, self.session.stamp), (snapshot, stamp))
        self.assertEqual((self.project.head, self.project.cache), (head, cache))
        self.tick(2)
        self.assertNotIn("draft.tex", self.cloud_files())
        self.assertFalse((self.local / "remote.tex").exists())
        self.tick(1)
        self.assertEqual(self.cloud("draft.tex"), b"not yet uploaded")
        self.assertEqual((self.local / "remote.tex").read_bytes(), b"not yet downloaded")

        self.command("pause")
        write(self.local, "later.tex", b"still paused")
        self.assertEqual(self.command("files")["count"], 4)
        self.assertEqual(self.session.mode, "paused")
        self.assertEqual((self.session.due, self.session.check), (None, 96))
        self.tick(200)
        self.assertNotIn("later.tex", self.cloud_files())

    def test_files_refresh_error_keeps_mode_and_deadlines(self):
        self.start()
        write(self.local, "main.tex", b"pending")
        self.tick(1)
        for mode in ("watching", "paused"):
            if mode == "paused":
                self.command("pause")
            with self.subTest(mode=mode), patch.object(Project, "_fetch", side_effect=NetworkError("offline")):
                result = self.command("files")
                self.assertEqual(result["event"], "files")
                self.assertEqual(result["message"], "offline")
                self.assertNotIn("scope", result)
                self.assertEqual(self.session.mode, mode)
                self.assertEqual((self.session.due, self.session.check), (6, 90))
        self.assertEqual(self.cloud("main.tex"), BASE)

    def test_live_timing_change_reschedules_upload_and_poll(self):
        self.start()
        write(self.web, "main.tex", b"web edit")
        self.publish()
        self.tick(10)
        self.assertEqual(self.command("timing", delay=8, interval=30), {"event": "timing"})
        self.assertEqual(self.session.mode, "watching")
        self.tick(29)
        self.assertEqual((self.local / "main.tex").read_bytes(), BASE)
        self.tick(1)
        self.assertEqual((self.local / "main.tex").read_bytes(), b"web edit")
        write(self.local, "main.tex", b"local edit")
        self.tick(1)
        self.assertEqual(self.session.due, 49)
        self.command("timing", delay=3, interval=45)
        for delay, interval in ((1, 45), (121, 45), (3, 29), (3, 3601)):
            result = self.command("timing", delay=delay, interval=interval)
            self.assertEqual(result["event"], "timing")
            self.assertTrue(result["message"])
        self.assertEqual(self.session.mode, "watching")
        self.assertEqual((self.session.delay, self.session.interval), (3, 45))
        self.assertEqual((self.session.due, self.session.check), (44, 86))
        self.tick(2)
        self.assertEqual(self.cloud("main.tex"), b"web edit")
        self.tick(1)
        self.assertEqual(self.cloud("main.tex"), b"local edit")
        self.command("pause")
        self.command("timing", delay=2, interval=60)
        self.assertEqual(self.session.mode, "paused")
        self.assertEqual(self.command("start")["state"], "watching")
        self.assertEqual(self.session.check, self.now + 60)

    def test_first_connection_marks_template_conflict_and_optional_files(self):
        write(self.local, "main.tex", b"existing manuscript")
        write(self.local, "data/table.csv", b"x,y\n")
        write(self.web, "README.md", b"read me")
        self.publish()
        review = self.preview()
        self.assertTrue(review["firstConnection"])
        self.assertEqual(actions(review["items"]), {"main.tex": "conflict"})
        self.assertEqual(review["count"], 1)
        omitted = {i["path"]: (i["reason"], i["source"], i["editable"])
                   for i in review["scope"] if not i["selected"]}
        self.assertEqual(omitted, {"data/table.csv": ("可选附件", "本地", True),
                                   "README.md": ("可选附件", "网页", True)})
        self.assertTrue(self.command("resolve", path="main.tex", choice="local")["firstConnection"])
        self.assertEqual(self.command("start")["state"], "watching")
        self.assertFalse(self.reopen()["firstConnection"])
        self.assertNotIn("data/table.csv", self.cloud_files())
        self.assertFalse((self.local / "README.md").exists())

    def test_conflict_while_watching(self):
        self.start()
        write(self.local, "main.tex", b"mine")
        write(self.web, "main.tex", b"theirs")
        self.publish()
        blocked = self.command("sync")
        self.assertEqual(blocked["state"], "blocked")
        item = blocked["items"][0]
        self.assertEqual(item["diff"][0]["local"], "mine")
        self.assertEqual(item["diff"][0]["remote"], "theirs")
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

    def test_custom_download_name_and_collisions(self):
        self.disconnect()
        self.session.factory = lambda folder, url, **kw: Project(
            folder, url, self.state, test_remote=self.remote)
        write(self.local, "研究 A/main.tex", b"do not touch")
        (self.local / "研究 A-1").symlink_to(self.web)
        result = self.command("preview", url=URL, folder=str(self.local), create=True, folderName=" 研究 A ")
        self.assertEqual(Path(result["folder"]), self.local / "研究 A-2")
        self.assertEqual(self.command("start")["state"], "watching")
        self.assertEqual((self.local / "研究 A-2/main.tex").read_bytes(), BASE)
        self.assertEqual((self.local / "研究 A/main.tex").read_bytes(), b"do not touch")
        self.assertTrue((self.local / "研究 A-1").is_symlink())

    def test_reject_unsafe_download_names_before_connecting(self):
        with patch.object(self.session, "factory") as factory:
            for name in ("../paper", "..", ".", ".hidden", str(self.local / "outside"),
                         "a/b", "a\\b", "x:y", "x\n", "\0", "x" * 252, "論" * 84):
                event = self.command("preview", url=URL, folder=str(self.local), create=True, folderName=name)
                self.assertIn("文件夹名称", event["message"], repr(name))
            factory.assert_not_called()
        self.assertFalse(list(self.local.iterdir()))

    def test_failed_preview_never_saves_token(self):
        with patch.object(self.project, "_tree", side_effect=LinkError("bad tree")), \
             patch.object(self.project, "save_token") as save:
            result = self.command("preview", url=URL, folder=str(self.local),
                                  remember=True, token="FAKE_RETRY_TOKEN")
            self.assertEqual(result["event"], "error")
            save.assert_not_called()
            self.assertNotIn("FAKE_RETRY_TOKEN", str(self.events))

    def test_resume_allows_known_edits_but_requires_preview_for_new_upload(self):
        first = self.command("preview", url=URL, folder=str(self.local), resume=True)
        self.assertEqual(first["event"], "preview")
        self.assertIn("尚未启动", first["message"])
        self.assertEqual(self.command("start")["state"], "watching")
        self.session.close()
        write(self.local, "main.tex", b"edited while offline")
        self.assertEqual(self.reopen(resume=True)["state"], "watching")
        self.assertEqual(self.cloud("main.tex"), b"edited while offline")
        self.session.close()
        write(self.local, "new.tex", b"private until confirmed")
        result = self.reopen(resume=True)
        self.assertEqual(result["event"], "preview")
        self.assertIn("新的本地文件", result["message"])
        self.assertEqual(actions(result["items"]), {"new.tex": "upload"})
        self.tick(200)
        self.assertNotIn("new.tex", self.cloud_files())
        self.assertEqual(self.command("start")["state"], "watching")
        self.assertEqual(self.cloud("new.tex"), b"private until confirmed")

    def test_resume_requires_review_for_changed_rules_or_deletions(self):
        self.start()
        self.session.close()
        write(self.local, ".leaflinkignore", b"private*\n")
        changed = self.reopen(resume=True)
        self.assertEqual(changed["event"], "preview")
        self.assertIn("同步规则有变", changed["message"])
        self.assertEqual(self.command("start")["state"], "watching")
        self.session.close()
        (self.local / "main.tex").unlink()
        review = self.reopen(resume=True)
        self.assertEqual(review["event"], "preview")
        self.assertIn("冲突或删除", review["message"])
        self.assertEqual(actions(review["items"]), {"main.tex": "delete_remote"})
        self.assertEqual(self.cloud("main.tex"), BASE)

    def test_new_preview_required(self):
        self.preview()
        write(self.local, "late.tex", b"new")
        self.assertEqual(self.command("files")["count"], 2)
        self.assertEqual(self.session.mode, "preview")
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
        files = self.command("files")
        self.assertTrue(next(i["selected"] for i in files["scope"] if i["path"] == "secret.tex"))
        self.assertEqual(self.session.mode, "watching")
        refreshed = self.command("sync")
        self.assertEqual(refreshed["event"], "preview")
        self.assertIn("忽略规则", refreshed["message"])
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
        for path, kind in [("read/abcdefgh", "只读"), ("123456abcdef", "邀请"),
                           ("invite/xyz", "邀请"), ("project/" + pid + "/invite/xyz", "邀请")]:
            with self.assertRaisesRegex(LinkError, "项目地址.*" + kind):
                project_id("https://www.overleaf.com/" + path)

    def test_switching_local_git_branch_requests_preview(self):
        git(self.local, "init", "-q", "-b", "writing")
        write(self.local, "main.tex", BASE)
        git(self.local, "add", "main.tex")
        git(self.local, "commit", "-qm", "starting point")
        self.start()
        git(self.local, "switch", "-qc", "notes")
        write(self.local, "main.tex", b"private notes")
        self.assertEqual(self.command("files")["event"], "files")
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
