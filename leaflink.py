#!/usr/bin/env python3
"""LeafLink: two-way LaTeX folder sync over the Overleaf Git bridge."""
import argparse
import codecs
import copy
import difflib
import fcntl
import fnmatch
import hashlib
import json
import os
from pathlib import Path
import queue
import re
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata

TEXT = set("tex bib sty cls bst bibtex bbx cbx lbx clo def cfg fd tikz pgf pgfplots ltx dtx ins ist xdy styx gnuplot".split())
TYPES = TEXT | set("png jpg jpeg pdf svg eps ps tif tiff webp otf ttf woff woff2".split())
EXTRA = set("csv tsv dat txt md py r m jl lua json xml yaml yml ipynb bbl texi c cpp h java gnu octave rnw sh sql ods xlsx docx".split())
SKIP_DIRS = {"build", "out", "output", "node_modules", "__pycache__", "venv", "dist", "target", "_minted"}
ASK = {"conflict", "delete_local", "delete_remote"}
GIT = "/usr/bin/git"
DEFAULT_STATE = Path.home() / "Library" / "Application Support" / "LeafLink"
MAX_FILE = 50 * 1024 * 1024


class LinkError(Exception):
    """An error safe to show in the app."""


class NetworkError(LinkError):
    pass


def project_id(url):
    url = re.sub(r'^git\s+clone\s+', '', url.strip())
    site = r"https://(?:(?:www|cn)\.)?overleaf\.com/"
    if re.match(site + r"read(?:/|$)", url):
        raise LinkError("项目地址是只读链接。请申请编辑权限，再粘贴编辑页地址。")
    if re.match(site + r"(?:invite|join|share|[0-9]+[a-zA-Z]|project/[^/?#]+(?:/|\?[^#]*)(?:invite|join|share))", url):
        raise LinkError("项目地址是邀请或分享链接。请先在浏览器中打开，再复制编辑页地址。")
    if re.match(site + "project/", url):
        url = re.split("[?#]", url, maxsplit=1)[0]
    prefix = r'https://(?:(?:(?:www|cn)\.)?overleaf\.com/project/|(?:git@)?git\.overleaf\.com/)'
    match = re.fullmatch(rf'(?:{prefix})?([a-fA-F0-9]{{24}})(?:\.git)?/?', url)
    if not match:
        raise LinkError("项目地址无效。请粘贴编辑页地址、Git 地址或 24 位项目 ID。请勿把令牌放进地址。")
    return match[1].lower()


def download_folder(parent, name, url):
    pid = project_id(url)
    if (not isinstance(name, str) or any(ord(c) < 32 or ord(c) == 127 for c in name)
            or any(c in name for c in "/\\:")):
        raise LinkError("文件夹名称不能以点开头，也不能包含斜杠、反斜杠、冒号或控制字符。")
    stem = normalize(name.strip()) or "Overleaf-" + pid[-8:]
    if stem.startswith("."):
        raise LinkError("文件夹名称不能以点开头，也不能包含斜杠、反斜杠、冒号或控制字符。")
    if len(stem.encode()) > 251:  # Leave room for a collision suffix up to -999.
        raise LinkError("文件夹名称过长，请缩短后再试。")
    root = Path(parent).expanduser()
    if not root.is_absolute() or not root.is_dir() or root.resolve() == Path("/"):
        raise LinkError("请选择有效的保存位置，不能使用磁盘根目录。")
    for serial in range(1000):
        dest = root / (stem if not serial else f"{stem}-{serial}")
        try:
            dest.mkdir(mode=0o700)
            return dest
        except FileExistsError:
            continue
    raise LinkError("无法建立空目录，请重新选择下载位置。")


def key(value):
    return hashlib.sha256(str(value).encode()).hexdigest()[:32]


def blob_id(data):
    # Compare bytes with a Git blob, without invoking Git for every local file.
    digest = hashlib.sha1(b"blob %d\0" % len(data))
    digest.update(data)
    return digest.hexdigest()


def normalize(name):
    return unicodedata.normalize("NFC", name)


def candidate(name):
    parts = name.split("/")
    return (all(p and not p.startswith(".") and "\\" not in p and
                not any(ord(c) < 32 for c in p) for p in parts)
            and not any(p.lower() in SKIP_DIRS or p.startswith("_minted-") for p in parts[:-1])
            and not parts[-1].startswith(("~", "#"))
            and Path(name).suffix.lower()[1:] in (TYPES | EXTRA))


def fingerprint(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def read_regular(path):
    try:
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode):
                raise LinkError("仅支持普通文件，请检查 " + str(path))
            data = stream.read(MAX_FILE + 1)
            if len(data) > MAX_FILE:
                raise LinkError("单文件超过 50 MiB，请移出同步范围或加入 .leaflinkignore：" + str(path))
            if fingerprint(info) != fingerprint(os.fstat(stream.fileno())):
                raise LinkError("读取时文件有变化，请重新同步：" + str(path))
            return data
    except FileNotFoundError:
        return None


def atomic_file(path, data):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        try:
            tmp.write(data)
            tmp.flush()
            os.fsync(tmp.fileno())
            os.replace(tmp.name, path)
        finally:
            if os.path.exists(tmp.name):
                os.unlink(tmp.name)


class Project:
    def __init__(self, folder, url, state_dir=DEFAULT_STATE, test_remote=None, token=""):
        self.id = project_id(url)
        self.url = "https://www.overleaf.com/project/" + self.id
        self.folder = Path(folder).expanduser().resolve()
        state_dir = Path(state_dir).expanduser().resolve()
        if (not folder or not self.folder.is_dir() or self.folder in {Path("/"), Path.home()}
                or state_dir == self.folder or state_dir in self.folder.parents or self.folder in state_dir.parents):
            raise LinkError("请选择一个独立的论文文件夹。")
        self.testing = test_remote is not None
        self.remote = str(Path(test_remote).resolve()) if self.testing else "https://git@git.overleaf.com/" + self.id
        self.token = token.strip() if not self.testing else ""
        if self.token and (not self.token.isascii() or len(self.token) > 2048 or re.search(r'[^!-~]', self.token)):
            raise LinkError("请检查 Git 令牌格式。")
        self.remember = True
        self.progress = lambda message: None
        self.locks = []
        self.session = state_dir / (self.id + "-" + key(self.folder))
        self.repo = self.session / "git"
        self.cache = {}
        self.chosen = {}
        self.last_changes = []
        self.review = None
        self.baseline = None
        root = self.folder.stat()
        self.directory = (root.st_dev, root.st_ino)
        state_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
        try:
            self._lock(state_dir, self.id, fcntl.LOCK_EX,
                       f"Overleaf 项目（ID 末尾 {self.id[-8:]}）已打开。请先断开原连接。")
            self._lock(state_dir, key(self.folder), fcntl.LOCK_EX,
                       f"文件夹「{self.folder.name}」已打开。请先断开原连接。")
            # Siblings may share ancestors, but another project must not own one.
            # Device and inode also identify case aliases on the same volume.
            for path in (self.folder, *self.folder.parents):
                info = root if path == self.folder else path.stat()
                mode = fcntl.LOCK_EX if path == self.folder else fcntl.LOCK_SH
                self._lock(state_dir, f"dir-{info.st_dev}-{info.st_ino}", mode,
                           f"目录「{path.name}」与已打开的项目重叠。请选择独立目录。")
            self._check_folder()
            self.session.mkdir(mode=0o700, exist_ok=True)
            (self.session / "backups").mkdir(mode=0o700, exist_ok=True)
            if not (self.repo / "HEAD").exists():
                self._git("init", "--bare", "--template=", str(self.repo), cwd=self.session)
            stored = self.session / "scope.json"
            self.filters = (json.loads(stored.read_bytes()) if stored.exists()
                            else {"exclusions": [], "inclusions": [], "patterns": []})
            self._git("config", "gc.auto", "0")
            self._git("config", "core.ignoreCase", "false")
        except Exception:
            self.close()
            raise

    def _lock(self, state_dir, name, mode, message):
        lock = (state_dir / (name + ".lock")).open("a")
        self.locks.append(lock)
        try:
            fcntl.flock(lock, mode | fcntl.LOCK_NB)
        except BlockingIOError:
            raise LinkError(message) from None

    def close(self):
        self.token = ""
        for lock in self.locks:
            lock.close()
        self.locks.clear()

    def _git(self, *args, data=None, cwd=None, network=False):
        # No project hooks, user aliases, credential stores in plaintext, or inherited Git overrides.
        env = {k: os.environ[k] for k in ("HOME", "TMPDIR", "LANG", "https_proxy", "HTTPS_PROXY",
                                        "ALL_PROXY", "NO_PROXY", "no_proxy") if k in os.environ}
        env.update(PATH="/usr/bin:/bin:/usr/sbin:/sbin", GIT_CONFIG_NOSYSTEM="1",
                   GIT_CONFIG_GLOBAL="/dev/null", GIT_TERMINAL_PROMPT="0", LC_ALL="C",
                   GIT_AUTHOR_NAME="LeafLink", GIT_AUTHOR_EMAIL="leaflink@localhost",
                   GIT_COMMITTER_NAME="LeafLink", GIT_COMMITTER_EMAIL="leaflink@localhost")
        cmd = [GIT, "-c", "core.hooksPath=/dev/null", "-c", "http.followRedirects=false",
               "-c", "credential.useHttpPath=true", "-c", "http.postBuffer=10485760",
               "-c", "credential.helper=", "-c", "http.lowSpeedLimit=100", "-c", "http.lowSpeedTime=45"]
        fds = ()
        if network and not self.testing:
            if self.token:
                # A single-use anonymous pipe keeps the token out of files, argv and environment.
                helper = self.session / "askpass"
                atomic_file(helper, b'#!/bin/sh\nexec /bin/cat "/dev/fd/$LEAFLINK_FD"\n')
                helper.chmod(0o700)
                r, w = os.pipe()
                fds = (r,)
                try:
                    os.write(w, (self.token + "\n").encode("ascii"))
                finally:
                    os.close(w)
                env.update(GIT_ASKPASS=str(helper), LEAFLINK_FD=str(r))
            else:
                cmd.extend(("-c", "credential.helper=osxkeychain"))
        try:
            result = subprocess.run(cmd + list(args), input=data or b"", pass_fds=fds,
                                    capture_output=True, cwd=cwd or self.repo, timeout=150 if network else 60, env=env)
        except subprocess.TimeoutExpired:
            raise NetworkError("Git 等待超时，请检查网络。")
        except FileNotFoundError:
            raise LinkError("找不到系统 Git，请安装 Xcode Command Line Tools。")
        finally:
            for fd in fds:
                os.close(fd)
        if result.returncode:
            err = result.stderr.decode(errors="replace").lower()
            if network:
                if "could not read password" in err or "terminal prompts disabled" in err:
                    raise LinkError("钥匙串中没有该项目的令牌，请点击「获取令牌」后粘贴 Git 令牌。")
                if "403" in err or "permission denied" in err or "access denied" in err:
                    raise LinkError("当前账户没有操作权限。请确认有编辑权限，并且项目已开通 Git。")
                if "not found" in err or "404" in err:
                    raise LinkError("找不到项目，请核对项目网址和账户，再检查 Overleaf 的 Integrations → Git。")
                if "authentication failed" in err or "401" in err:
                    raise LinkError("Git 认证失败，请重新生成并输入有效令牌。账户密码无法用于 Git。")
                if "resolve host" in err or "failed to connect" in err:
                    raise NetworkError("无法连接 git.overleaf.com，请检查网络和代理。")
                if "certificate" in err:
                    raise LinkError("Git 无法验证服务器证书，请检查网络和系统时间。")
                if "remote rejected" in err and "cannot lock ref" not in err:
                    raise LinkError("Overleaf 拒绝了此次提交，请检查写入权限、文件名、文件大小与项目配额。")
                if "rejected" in err or "non-fast-forward" in err or "cannot lock ref" in err:
                    raise NetworkError("远端刚有修改，稍后重新比对。没有强制推送。")
                if "429" in err or "rate limit" in err:
                    raise NetworkError("Overleaf 请求限流，将降低连接频率。")
                raise NetworkError("无法完成 Git 传输，请检查网络和 Overleaf 服务状态。")
            if args[0] == "credential-osxkeychain":
                raise LinkError("无法保存到 macOS 钥匙串，请解锁钥匙串后重试。")
            raise LinkError("Git 操作失败（" + args[0] + "），请检查磁盘空间和同步缓存。")
        return result.stdout

    def _fetch(self):
        self._git("fetch", "--quiet", "--no-tags", "--prune", self.remote,
                  "+refs/heads/*:refs/remotes/overleaf/*", network=True)
        branches = self._git("for-each-ref", "--format=%(refname:short) %(objectname)", "refs/remotes/overleaf").decode().splitlines()
        heads = dict(line.split() for line in branches)
        self.branch = next((b for b in ("main", "master") if "overleaf/" + b in heads), None)
        if not self.branch:
            raise LinkError("远端没有可用的 main 或 master 分支。请先在 Overleaf 创建项目并保存一个文件。")
        self.head = heads["overleaf/" + self.branch]

    def save_token(self):
        if self.token and self.remember:
            try:
                self._git("credential-osxkeychain", "store",
                          data=(f"protocol=https\nhost=git.overleaf.com\npath={self.id}\nusername=git\npassword=" + self.token + "\n\n").encode())
            finally:
                self.token = ""

    def _tree(self, ref):
        tree = {}
        if not ref:
            return tree
        for record in self._git("ls-tree", "-rz", ref).split(b"\0"):
            if not record:
                continue
            info, name = record.split(b"\t", 1)
            mode, kind, oid = info.decode().split()
            raw = name.decode("utf-8")
            path = normalize(raw)
            if candidate(path):
                if path in tree or kind != "blob" or mode not in ("100644", "100755"):
                    raise LinkError("远端包含同名文件或符号链接，请先在网页检查 " + path)
                tree[path] = (oid, raw)
        return tree

    def _check_folder(self):
        root = self.folder.lstat()
        if self.directory != (root.st_dev, root.st_ino) or not stat.S_ISDIR(root.st_mode):
            raise LinkError("论文文件夹已被替换，请重新连接。")

    def _local_branch(self):
        # Inspect only the ordinary .git directory in this folder, never execute
        # the paper's Git settings or follow gitdir paths in worktree files.
        git = self.folder / ".git"
        if git.is_symlink() or not git.is_dir():
            return None
        if any((git / f).exists() for f in ("MERGE_HEAD", "rebase-merge", "rebase-apply", "CHERRY_PICK_HEAD")):
            raise LinkError("本地 Git 正在合并或变基，请完成后再重新检查。")
        if (git / "index.lock").exists():
            raise NetworkError("本地 Git 正在更新，请稍候。")
        return read_regular(git / "HEAD")

    def scan(self):
        self._check_folder()
        rules = self.folder / ".leaflinkignore"
        if rules.is_symlink() or (rules.exists() and not rules.is_file()):
            raise LinkError(".leaflinkignore 必须是普通文件。")
        def fail(error):
            raise error
        result = {}
        for parent, dirs, files in os.walk(self.folder, onerror=fail):
            dirs[:] = [d for d in dirs if not d.startswith(".") and d.lower() not in SKIP_DIRS
                       and not d.startswith("_minted-") and not (Path(parent) / d).is_symlink()]
            for name in files:
                path = Path(parent) / name
                raw = str(path.relative_to(self.folder))
                rel = normalize(raw)
                if not candidate(rel) and rel != ".leaflinkignore":
                    continue
                try:
                    info = path.lstat()
                except FileNotFoundError:
                    raise NetworkError("文件正在保存，将重新检查。")
                if not stat.S_ISREG(info.st_mode):
                    continue
                if rel in result:
                    raise LinkError("两个本地文件名规范化后相同：" + rel)
                result[rel] = (fingerprint(info), raw)
        return result

    def _path(self, rel):
        self._check_folder()
        if not candidate(rel):
            raise LinkError("路径超出同步范围，请检查项目和同步缓存。")
        path = self.folder
        for part in rel.split("/"):
            path = path / part
            if path.is_symlink():
                raise LinkError("为避免写到项目外，已暂停同步符号链接：" + rel)
        if path.exists() and not path.is_file():
            raise LinkError("同名目录阻止同步：" + rel)
        return path

    def _local_bytes(self, rel, expected):
        path = self._path(self.local_names.get(rel, rel))
        data = read_regular(path)
        if (blob_id(data) if data is not None else None) != expected:
            raise NetworkError("本地文件正在变化，稍后重新比对：" + rel)
        return data

    def _local_id(self, rel):
        stamp, raw = self.snapshot[rel]
        if self.cache.get(rel, (None,))[0] != stamp:
            data = read_regular(self._path(raw))
            if data is None:
                raise NetworkError("本地文件刚有变化，将重新比对。")
            self.cache[rel] = (stamp, blob_id(data))
        return self.cache[rel][1]

    def _blob(self, oid):
        if not oid:
            return None
        data = self._git("cat-file", "blob", oid)
        if len(data) > MAX_FILE:
            raise LinkError("一个远端文件超过 50 MiB，请检查项目。")
        return data

    def _collect(self):
        self._check_folder()
        self.progress("正在读取远端项目…")
        self._fetch()
        self.progress("正在检查文件内容和同步规则…")
        if self.baseline is None:
            base = self.session / "base.json"
            self.baseline = json.loads(base.read_bytes()) if base.exists() else {}
        self.remote_tree = self._tree(self.head)
        self.active_branch = self._local_branch()
        self.snapshot = self.scan()
        self.local_names = {name: raw for name, (_, raw) in self.snapshot.items() if name != ".leaflinkignore"}
        patterns = []
        self.rules = None
        if ".leaflinkignore" in self.snapshot:
            rules = read_regular(self.folder / ".leaflinkignore")
            if rules is None:
                raise NetworkError("忽略规则正在更新，请重新检查。")
            self.rules = key(rules)
            patterns = [p.strip() for p in rules.decode("utf-8-sig").splitlines()
                        if p.strip() and not p.strip().startswith("#")]
        all_names = set(self.local_names) | set(self.remote_tree) | set(self.baseline)
        folded = {name.casefold() for name in all_names}
        self.versions = {}
        self.excluded = set()
        self.scope = []
        seen = {}
        for name in sorted(all_names):
            low = name.casefold()
            exclude, reason, editable = True, "", True
            if any(fnmatch.fnmatchcase(name, rule) or fnmatch.fnmatchcase(Path(name).name, rule) for rule in patterns):
                reason, editable = ".leaflinkignore 排除", False
            elif any(fnmatch.fnmatchcase(name, rule) or fnmatch.fnmatchcase(Path(name).name, rule) for rule in self.filters["patterns"]):
                reason, editable = "排除规则", False
            elif name in self.filters["exclusions"]:
                reason = "手动排除"
            elif name in self.filters["inclusions"]:
                reason, exclude = "手动纳入", False
            elif low.endswith(".pdf") and (low in ("main.pdf", "output.pdf") or low[:-4]+".tex" in folded):
                reason = "可能是编译输出"
            elif Path(low).suffix[1:] in EXTRA:
                reason = "可选附件"
            else:
                reason, exclude = "默认同步", False
            if name in self.local_names or name in self.remote_tree:
                source = "两端" if name in self.local_names and name in self.remote_tree else (
                    "本地" if name in self.local_names else "网页")
                self.scope.append(dict(path=name, reason=reason, editable=editable, selected=not exclude, source=source))
            if exclude:
                self.excluded.add(name)
                continue
            if low in seen:
                raise LinkError("文件名仅大小写不同，无法安全同步：" + name + " 和 " + seen[low])
            seen[low] = name
            base = self.baseline.get(name, (None,))[0]
            remote = self.remote_tree.get(name, (None,))[0]
            local = self._local_id(name) if name in self.local_names else None
            if name not in self.local_names and (base or remote):
                self._path(name)
            self.versions[name] = (base, local, remote)

    def save_filters(self, values):
        new = {}
        for field in ("inclusions", "exclusions", "patterns"):
            entries = values[field]
            if not isinstance(entries, list) or any(not isinstance(n, str) or not n or len(n)>4096 for n in entries):
                raise LinkError("同步范围格式有误。")
            if field != "patterns" and any(not candidate(n) for n in entries):
                raise LinkError("存在不支持的文件类型。")
            new[field] = sorted(set(entries))
        old = self.filters
        self.filters = new
        try:
            self.preview()
            atomic_file(self.session / "scope.json", json.dumps(new).encode())
        except Exception:
            self.filters = old
            raise

    def resume_key(self):
        return key((self.directory, self.active_branch, self.rules, sorted(self.filters.items())))

    def resume_problem(self):
        last = self.session / "last-start"
        if not last.exists():
            return "尚未启动过同步，请先核对文件。"
        if last.read_text() != self.resume_key():
            return "目录、分支或同步规则有变，未自动恢复。请重新核对文件。"
        if any(i["kind"] in ASK for i in self.review["items"]):
            return "存在冲突或删除，未自动恢复。请先选择保留的版本。"
        if any(i["kind"] == "upload" and self.versions[i["path"]][0] is None for i in self.review["items"]):
            return "有新的本地文件待上传，未自动恢复。请核对文件后启动同步。"
        return ""

    def can_resume(self):
        return not self.resume_problem()

    def inspect_files(self):
        # Share only the serialized Git transport. Refreshing a list must not
        # change the active branch guard, approved versions or pending edits.
        scan = copy.copy(self)
        scan.cache = self.cache.copy()
        scan._collect()
        return scan.scope

    def _merge(self, name, base, local, remote):
        if Path(name).suffix.lower()[1:] not in TEXT:
            return None
        contents = [self._local_bytes(name, local), self._blob(base), self._blob(remote)]
        if any(b"\0" in b or len(b) > 2 * 1024 * 1024 for b in contents):
            return None
        with tempfile.TemporaryDirectory(dir=self.session) as tmp:
            paths = [Path(tmp) / f for f in ("local", "base", "remote")]
            for path, data in zip(paths, contents):
                path.write_bytes(data)
            proc = subprocess.run([GIT, "merge-file", "-p", *paths], cwd=tmp, capture_output=True,
                                  env={"PATH":"/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM":"1", "GIT_CONFIG_GLOBAL":"/dev/null"})
            return proc.stdout if proc.returncode == 0 else None

    def _describe(self, item, local, remote):
        name = item["path"]
        right = self._blob(remote)
        if remote:
            file = self.session / "reviews" / remote / Path(name).name
            if not file.exists():
                atomic_file(file, right)
                file.chmod(0o400)
            item["remotePath"] = str(file)
        # Keep raw text separate from labels. Missing sides get no line numbers,
        # so a deleted file is distinguishable from a blank line or empty file.
        left = self._local_bytes(name, local) if local else None
        item["localSize"] = len(left) if local else None
        item["remoteSize"] = len(right) if remote else None
        if Path(name).suffix.lower()[1:] not in TEXT | EXTRA | {"svg", "eps", "ps"}:
            return
        limit = 512 * 1024
        contents = (left or b"", right or b"")
        if any(b"\0" in data for data in contents):
            return
        if any(len(data) > limit for data in contents):
            if local and remote:
                return  # Comparing prefixes could hide the only change.
            # Still let the author inspect the beginning of a deleted document.
            item["truncated"] = True
        try:
            # A byte cap can split a UTF-8 character. Ignore only that unfinished character.
            decoder = codecs.getincrementaldecoder("utf-8")
            a, b = [decoder().decode(data[:limit], final=len(data) <= limit).splitlines(keepends=True)
                    for data in contents]
        except UnicodeDecodeError:
            return
        rows = item["diff"] = []
        for group in difflib.SequenceMatcher(None, a, b).get_grouped_opcodes(n=2):
            for tag, i, end_i, j, end_j in group:
                for offset in range(max(end_i - i, end_j - j)):
                    if len(rows) == 120:
                        item["truncated"] = True
                        return
                    row = {"changed": tag != "equal"}
                    for side, lines, index, end in (("local", a, i + offset, end_i),
                                                    ("remote", b, j + offset, end_j)):
                        if index < end:
                            text = lines[index].rstrip("\r\n")
                            row[side + "Line"] = index + 1
                            row[side] = text[:800]
                            if len(text) > 800:
                                row[side] += "…"
                                item["truncated"] = True
                    if (row["changed"] and i + offset < end_i and j + offset < end_j
                            and a[i + offset].rstrip("\r\n") == b[j + offset].rstrip("\r\n")):
                        row["ending"] = True
                    rows.append(row)

    def preview(self):
        self._collect()
        self.merged = {}
        items = []
        for name, (base, local, remote) in self.versions.items():
            if local == remote:
                continue
            if base and not remote:
                kind = "delete_local"
            elif base and not local:
                kind = "delete_remote"
            elif remote == base:
                kind = "upload"
            elif local == base:
                kind = "download"
            else:
                merged = self._merge(name, base, local, remote) if base else None
                if merged is None:
                    kind = "conflict"
                else:
                    kind = "merge"
                    self.merged[name] = merged
            item = {"path": name, "kind": kind}
            if kind in ASK:
                self._describe(item, local, remote)
                chosen = self.chosen.get(name)
                if chosen and chosen[0] == self.versions[name]:
                    item["choice"] = chosen[1]
                else:
                    self.chosen.pop(name, None)
            items.append(item)
        self.reviewed_versions = self.versions
        self.review = {"items": items, "count": sum(bool(l or r) for _, l, r in self.versions.values()), "url": self.url,
                       "backupPath": str(self.session / "backups")}
        self.review.update(self.filters, scope=self.scope, folder=str(self.folder),
                           firstConnection=not (self.session / "last-start").exists())
        return self.review

    def resolve(self, name, choice):
        if choice not in ("local", "remote") or not self.review:
            raise LinkError("缺少冲突选择，请重新预览。")
        for item in self.review["items"]:
            if item["path"] == name and item["kind"] in ASK:
                self.chosen[name] = (self.versions[name], choice)
                item["choice"] = choice
                return
        raise LinkError("这个文件的状态已改变，请重新同步。")

    def watch_stamp(self, scan):
        # Compilation should not trigger network traffic or delay a real save.
        return {k: v for k, v in scan.items() if k not in self.excluded and (
                k in self.filters["inclusions"] or (k.lower() not in ("main.pdf", "output.pdf")
                and not (k.lower().endswith(".pdf") and k[:-4] + ".tex" in scan)))}

    def _push(self, uploads):
        self._git("read-tree", self.head)
        index = bytearray()
        for name, data in uploads.items():
            raw = self.remote_tree[name][1] if name in self.remote_tree else name
            if data is None:
                entry = "0 " + "0"*40
            else:
                entry = "100644 " + self._git("hash-object", "-w", "--stdin", data=data).decode().strip()
            index.extend((entry + "\t" + raw + "\0").encode())
        self._git("update-index", "-z", "--index-info", data=bytes(index))
        tree = self._git("write-tree").decode().strip()
        commit = self._git("commit-tree", tree, "-p", self.head,
                           "-m", "LeafLink: sync %d file(s)" % len(uploads)).decode().strip()
        # The remote must still be a parent of this commit. Never force push.
        self._git("push", "--porcelain", self.remote, commit + ":refs/heads/" + self.branch, network=True)
        self.head = commit

    def _install(self, name, data, expected, backup_dir):
        path = self._path(self.local_names.get(name, name))
        old = self._local_bytes(name, expected)
        if old is not None:
            atomic_file(backup_dir / name, old)
        path.parent.mkdir(parents=True, exist_ok=True)
        if data is None:
            self._local_bytes(name, expected)
            path.unlink()
            return
        with tempfile.NamedTemporaryFile(prefix=".leaflink-", dir=path.parent, delete=False) as handle:
            tmp = Path(handle.name)
            try:
                handle.write(data)
                handle.flush()
                os.fsync(handle.fileno())
                if old is None:
                    # Exclusive creation, even if an editor saved here since the preview.
                    os.link(tmp, path)
                else:
                    os.chmod(tmp, path.stat().st_mode & 0o777)
                    self._local_bytes(name, expected)
                    os.replace(tmp, path)
            finally:
                tmp.unlink(missing_ok=True)

    def sync(self, require_review=False, check_rules=False):
        prior = getattr(self, "reviewed_versions", None)
        branch = getattr(self, "active_branch", None)
        rules = getattr(self, "rules", None)
        items = self.preview()["items"]
        if check_rules and branch != self.active_branch:
            raise ReviewChanged("本地 Git 分支已切换，请核对文件后重新启动同步。")
        if check_rules and rules != self.rules:
            raise ReviewChanged("忽略规则已变更，请重新确认同步范围。")
        if require_review and prior != self.versions:
            raise ReviewChanged("预览之后文件有改动，请核对新的列表。")
        if unresolved(items):
            return items
        uploads, downloads = {}, {}
        for item in items:
            name = item["path"]
            _, local, remote = self.versions[name]
            direction = item.get("choice", item["kind"])
            if direction == "merge":
                result = self.merged[name]
            elif direction in ("upload", "local"):
                result = self._local_bytes(name, local)
            else:
                result = self._blob(remote)
            target = blob_id(result) if result is not None else None
            if target != remote:
                uploads[name] = result
            if target != local:
                downloads[name] = result

        if self.watch_stamp(self.scan()) != self.watch_stamp(self.snapshot) or self.active_branch != self._local_branch():
            raise NetworkError("同步期间文件有变化，将重新比对。")
        backup = self.session / "backups" / (time.strftime("%Y%m%d-%H%M%S") + "-" + str(time.time_ns())[-8:])
        if uploads:
            for name in uploads:
                remote = self.versions[name][2]
                if remote:
                    atomic_file(backup / "网页" / name, self._blob(remote))
            self.progress("正在上传 %d 个文件…" % len(uploads))
            self._push(uploads)
        if downloads:
            self.progress("正在写入 %d 个本地文件…" % len(downloads))
        for name, data in downloads.items():
            if self.active_branch != self._local_branch():
                raise LinkError("本地 Git 分支已切换，已暂停写入，请重新检查。")
            self._install(name, data, self.versions[name][1], backup / "本地")
            if data is None:
                self.snapshot.pop(name, None)
            else:
                raw = self.local_names.get(name, name)
                path = self._path(raw)
                stamp = fingerprint(path.stat())
                if read_regular(path) == data:
                    self.snapshot[name] = (stamp, raw)
        self._git("update-ref", "refs/leaflink/base", self.head)
        synced = self._tree(self.head) if uploads else self.remote_tree
        baseline = {k: v for k, v in synced.items() if k in self.versions}
        atomic_file(self.session / "base.json", json.dumps(baseline).encode())
        self.baseline = baseline
        atomic_file(self.session / "last-start", self.resume_key().encode())
        self.scope = [dict(i, source="两端") if i["selected"] else i for i in self.scope
                      if not i["selected"] or i["path"] in baseline]
        self.chosen.clear()
        self.last_changes = items
        self.review = None
        return []


class ReviewChanged(LinkError):
    pass


def unresolved(items):
    return any(i["kind"] in ASK and not i.get("choice") for i in items)


class Session:
    """The main loop serializes scans, UI decisions and Git operations."""

    def __init__(self, emit, factory=Project, clock=time.monotonic):
        self.emit, self.factory, self.clock = emit, factory, clock
        self.project = None
        self.mode = "idle"
        self.failures = 0
        self.demo = None

    def close(self):
        if self.project:
            self.project.close()
            self.project = None
        self.demo = None
        self.mode = "idle"

    def state(self, mode, message, items=None):
        self.mode = mode
        event = {"event":"state", "state":mode, "message":message, "items":items or []}
        if mode in ("watching", "blocked") and hasattr(self.project, "scope"):
            event.update(scope=self.project.scope, count=sum(i["selected"] for i in self.project.scope))
        self.emit(event)

    def progress(self, message):
        self.emit({"event":"progress", "message":message})

    def show_review(self, message=""):
        self.mode = "preview"
        self.emit(dict(self.project.review, event="preview", message=message))

    def command(self, req):
        action = req.get("cmd")
        if action in ("preview", "demo"):
            self.close()
            self.delay = min(120, max(2, int(req.get("delay", 5))))
            self.interval = min(3600, max(30, int(req.get("interval", 90))))
            if action == "demo":
                uid = req.get("uid", "")
                if not re.fullmatch("[A-Fa-f0-9-]{36}", uid):
                    raise LinkError("示例项目编号有误。")
                import demo
                self.demo = demo
                self.progress("正在准备离线示例…")
                try:
                    folder, remote = demo.create_demo(DEFAULT_STATE, uid)
                except ValueError as exc:
                    raise LinkError("示例无法载入。请检查示例目录或重置示例。") from exc
                self.project = Project(folder, key(uid)[:24], DEFAULT_STATE / "DemoSync", test_remote=remote)
                self.project.url = "demo"
            else:
                token = req.pop("token", "").strip()
                remember = bool(req.get("remember", True))
                if not remember and not token:
                    raise LinkError("本次使用需要填写 Git 令牌。")
                folder = req["folder"]
                if req.get("create"):
                    dest = download_folder(folder, req.get("folderName", ""), req["url"])
                    folder = str(dest)
                try:
                    self.project = self.factory(folder, req["url"], token=token)
                    self.project.remember = remember
                    self.project.progress = self.progress
                    self.project.preview()
                    self.project.save_token()
                except Exception:
                    if req.get("create"):
                        try:
                            dest.rmdir()
                        except OSError:
                            pass
                    raise
            if self.demo:
                self.project.progress = self.progress
                self.project.preview()
            reason = self.project.resume_problem() if req.get("resume") else ""
            self.show_review(reason)
            if (self.demo and not unresolved(self.project.review["items"])) or (req.get("resume") and not reason):
                self.run_sync()
        elif not self.project:
            raise LinkError("请先连接项目。")
        elif action == "simulate" and self.demo and self.mode == "watching":
            try:
                self.demo.simulate(self.project.folder, Path(self.project.remote), req["side"])
            except FileNotFoundError as exc:
                raise LinkError("示例缺少文件：%s。请恢复文件或重置示例。" % Path(exc.filename).name) from exc
            except ValueError as exc:
                raise LinkError("无法演示修改。请先同步笔记，或重置示例。") from exc
            self.run_sync()
        elif action == "files":
            scope = self.project.inspect_files()
            self.emit(dict(event="files", scope=scope, count=sum(i["selected"] for i in scope)))
        elif action == "timing":
            delay, interval = int(req["delay"]), int(req["interval"])
            if not 2 <= delay <= 120 or not 30 <= interval <= 3600:
                raise LinkError("保存等待应为 2–120 秒，网页检查间隔应为 30–3600 秒。")
            self.delay, self.interval = delay, interval
            if self.mode == "watching":
                self.check = self.clock() + interval
                if self.due is not None:
                    self.due = self.clock() + delay
            self.emit(dict(event="timing"))
        elif action in ("scope", "review"):
            self.mode = "preview"
            if action == "scope":
                self.project.save_filters(req)
            else:
                self.project.preview()
            self.show_review("已暂停自动同步，请核对文件清单。")
        elif action == "resolve" and self.mode in ("preview", "blocked"):
            self.project.resolve(req["path"], req["choice"])
            self.show_review("选定版本后，请确认并启动同步。")
        elif action == "pause" and self.mode != "preview":
            self.state("paused", "已暂停本地和网页端的同步。")
        elif ((action == "start" and self.mode in ("preview", "paused"))
              or (action == "sync" and self.mode in ("watching", "retry", "blocked"))):
            self.run_sync()
        else:
            raise LinkError("当前无法执行此操作，请检查连接状态。")

    def run_sync(self):
        initial = self.mode == "preview"
        self.emit({"event":"state", "state":"busy", "message":"正在比对两端版本…"})
        try:
            items = self.project.sync(require_review=initial, check_rules=True)
        except ReviewChanged as error:
            self.mode = "preview"
            self.emit(dict(self.project.review, event="preview", message=str(error)))
            return
        if items:
            self.state("blocked", "为避免覆盖修改，已暂停同步。请检查以下文件。", items)
            return
        self.failures = 0
        changes = self.project.last_changes
        labels = {"download": "下载", "upload": "上传", "merge": "自动合并",
                  "local": "采用本地版本", "remote": "采用网页版本"}
        for item in changes:
            label = labels[item.get("choice", item["kind"])]
            if (item["kind"], item.get("choice")) in {("delete_local", "remote"), ("delete_remote", "local")}:
                label = "已同步删除"
            self.emit({"event": "log", "message": label + "  " + item["path"]})
        self.stamp = self.project.watch_stamp(self.project.snapshot)
        self.due = None
        self.check = self.clock() + self.interval
        self.state("watching", "已同步 %d 个文件。" % len(changes) if changes else "检查完成，两端内容一致。")

    def tick(self):
        now = self.clock()
        if self.mode == "retry" and now >= self.check:
            self.run_sync()
        elif self.mode == "watching":
            stamp = self.project.watch_stamp(self.project.scan())
            if stamp != self.stamp:
                # Finder and iCloud can update ctime without modifying content.
                changed = any(k not in self.stamp or v[0][:4] != self.stamp[k][0][:4]
                              for k, v in stamp.items()) or stamp.keys() != self.stamp.keys()
                self.stamp = stamp
                if changed:
                    self.due = now + self.delay
            if (self.due is not None and now >= self.due) or (self.due is None and now >= self.check):
                self.run_sync()

    def step(self, request=None):
        try:
            if request is None:
                self.tick()
            else:
                self.command(request)
        except (LinkError, OSError, UnicodeError, ValueError, KeyError, TypeError) as error:
            if isinstance(error, LinkError):
                message = str(error)
            elif isinstance(error, OSError):
                message = "文件读写失败，请检查目录权限、文件名和可用空间（系统错误 %s）。" % error.errno
            else:
                message = "请检查输入、文件名与 .leaflinkignore 的 UTF-8 编码。"
            if request and request.get("cmd") in ("files", "timing"):
                self.emit(dict(event=request["cmd"], message=message))
            elif self.mode in ("idle", "preview"):
                if self.mode == "idle":
                    self.close()
                self.emit({"event":"error", "message":message})
            elif isinstance(error, NetworkError):
                self.failures = min(6, self.failures + 1)
                seconds = min(900, 30 * 2**(self.failures-1))
                if "限流" in message:
                    seconds = max(seconds, 180)
                self.check = self.clock() + seconds
                self.state("retry", message + " %d 秒后重试。" % seconds)
            else:
                self.state("blocked", message)


def stdio():
    incoming = queue.Queue()
    def read():
        try:
            for line in sys.stdin.buffer:
                try:
                    incoming.put(json.loads(line))
                except ValueError:
                    incoming.put({})
                finally:
                    del line
        finally:
            incoming.put(None)
    threading.Thread(target=read, daemon=True).start()
    session = Session(lambda event: print(json.dumps(event, ensure_ascii=True), flush=True))
    try:
        while True:
            try:
                request = incoming.get(timeout=1 if session.mode in ("watching", "retry") else None)
                if request is None:
                    return
                session.step(request)
                del request
            except queue.Empty:
                session.step()
    finally:
        session.close()


if __name__ == "__main__":
    os.umask(0o077)
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    parser = argparse.ArgumentParser(description="LeafLink · macOS Overleaf 同步引擎，请打开 LeafLink.app 连接项目。")
    parser.add_argument("--stdio", action="store_true", help="使用客户端的逐行 JSON 协议")
    if parser.parse_args().stdio:
        stdio()
    else:
        parser.print_help()
