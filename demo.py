"""Local-only LeafLink playground. Its “server” is an ordinary bare Git repo."""

import hashlib
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile
import time

_NAME = "声景研究"
_MAIN = r"""\documentclass[11pt]{article}
\usepackage[paperwidth=202mm,paperheight=128mm,margin=13mm]{geometry}
\usepackage{xcolor}
\pagestyle{empty}
\setlength{\parindent}{0pt}
\definecolor{pine}{HTML}{00796C}
\definecolor{ink}{HTML}{173C40}
\definecolor{slate}{HTML}{4E686D}
\definecolor{mist}{HTML}{D0E6E0}
\input{local-notes}
\input{web-notes}
\input{notes}
\begin{document}
\color{ink}
{\sffamily\small\bfseries\color{pine} FIELD NOTES\quad /\quad ACOUSTIC ECOLOGY
\hfill 01\quad LEAFLINK LAB}\par
{\color{pine}\rule{\linewidth}{1.3pt}}\par
\vspace{12pt}
{\fontsize{26}{31}\selectfont\bfseries Urban soundscapes at dawn}\par
\vspace{4pt}
{\large\color{slate} A comparison of three listening sites between 06:00 and 07:00.}\par
\vspace{19pt}
\begin{minipage}[t]{0.43\linewidth}
  \input{sections/method}
\end{minipage}\hfill
\begin{minipage}[t]{0.49\linewidth}
  \input{sections/results}
\end{minipage}\par
\vfill
{\color{mist}\rule{\linewidth}{1pt}}\par
{\sffamily\small\color{slate} Local\enspace \LocalNote\hfill Web\enspace \WebNote\hfill Review\enspace \ReviewNote}\par
\vspace{4pt}
{\small\itshape\color{slate} Demonstration with simulated data. No field measurements were collected.}
\end{document}
"""
_REMOTE = {
    "main.tex": _MAIN,
    "sections/method.tex": r"""{\sffamily\bfseries\color{pine} Study design}\par
\vspace{7pt}
\raggedright
We modelled twelve five-minute sound levels at each site. To compare a quiet park with two busier streets, we used the median at each location.\par
\vspace{8pt}
The station was the loudest site. Its median exceeded the park value by $63-42=21$ dB.
""",
    "sections/results.tex": r"""{\sffamily\bfseries\color{pine} Median sound level\hfill dB(A)}\par
\vspace{10pt}
\newcommand{\barrow}[3]{%
  \makebox[48pt][l]{\sffamily #1}%
  {\color{pine}\rule{#2pt}{8pt}}\hfill\textbf{#3}\par\vspace{10pt}}
\barrow{Park}{108}{42}
\barrow{Plaza}{131}{51}
\barrow{Station}{162}{63}
{\small\color{slate} Bars start at zero. Each median represents one hour of simulated observations.}
""",
    "web-notes.tex": "\\def\\WebNote{checked}\n",
    "notes.tex": "\\def\\ReviewNote{first draft}\n",
}
_LOCAL = {
    "local-notes.tex": "\\def\\LocalNote{ready}\n",
    "observations.csv": "site,median_dbA\nPark,42\nPlaza,51\nStation,63\n",
}


def _git(repo, *args, data=b"", index=None):
    env = dict(PATH="/usr/bin:/bin", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null",
               GIT_TERMINAL_PROMPT="0", GIT_ALLOW_PROTOCOL="file", LC_ALL="C",
               GIT_AUTHOR_NAME="LeafLink Demo", GIT_AUTHOR_EMAIL="demo@localhost",
               GIT_COMMITTER_NAME="LeafLink Demo", GIT_COMMITTER_EMAIL="demo@localhost")
    if index:
        env["GIT_INDEX_FILE"] = str(index)
    proc = subprocess.run(["/usr/bin/git", "-c", "core.hooksPath=/dev/null", *args],
                          cwd=repo, input=data, capture_output=True, env=env, timeout=30)
    if proc.returncode:
        raise ValueError("本机演示仓库状态已改变，请重试或创建新的示例。")
    return proc.stdout


def _publish(repo, files, parent=None):
    with tempfile.TemporaryDirectory(dir=repo.parent) as staging:
        index = Path(staging) / "index"
        _git(repo, "read-tree", parent or "--empty", index=index)
        for name, contents in files.items():
            oid = _git(repo, "hash-object", "-w", "--stdin", data=contents).decode().strip()
            _git(repo, "update-index", "--add", "--cacheinfo", "100644", oid, name, index=index)
        tree = _git(repo, "write-tree", index=index).decode().strip()
        parents = ["-p", parent] if parent else []
        commit = _git(repo, "commit-tree", tree, *parents, "-m", "LeafLink demo edit").decode().strip()
        _git(repo, "update-ref", "refs/heads/main", commit, parent or "0" * 40)


def _cache_preview(folder):
    source = Path(__file__).with_name("sample.pdf")
    if not source.is_file():
        return
    def key(text):
        return hashlib.sha256(text.encode()).hexdigest()[:32]
    folder_key = key(str(folder.resolve()))
    cache = Path.home() / "Library/Caches/LeafLink/Typeset" / folder_key / key("main.tex")
    cache.mkdir(parents=True, exist_ok=True, mode=0o700)
    try:
        with (cache / "main.pdf").open("xb") as output:
            output.write(source.read_bytes())
    except FileExistsError:
        pass


def create_demo(base: Path, uid: str):
    """Seed a fresh local and remote once. Never reset a user's playground."""
    if not re.fullmatch(r"[a-zA-Z0-9_-]{1,100}", uid):
        raise ValueError("无效的演示项目编号。")
    root = Path(base).resolve() / "Demos" / uid
    folder, repo = root / _NAME, root / "Overleaf.git"
    if root.parent.is_symlink() or root.is_symlink():
        raise ValueError("演示项目路径不能是符号链接。")
    if not root.exists():
        root.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        with tempfile.TemporaryDirectory(dir=root.parent) as tmp:
            stage = Path(tmp) / "demo"
            (stage / _NAME).mkdir(parents=True, mode=0o700)
            for name, contents in _LOCAL.items():
                (stage / _NAME / name).write_text(contents, encoding="utf-8")
            _git(stage, "init", "--bare", "--template=", "-b", "main", "Overleaf.git")
            _publish(stage / "Overleaf.git", {k: v.encode() for k, v in _REMOTE.items()})
            stage.rename(root)
        try:
            _cache_preview(folder)
        except OSError:
            pass  # Preview cache is optional. Manual local compilation remains available.
    if (folder.is_symlink() or repo.is_symlink() or not folder.is_dir()
            or not (repo / "HEAD").is_file()):
        raise ValueError("演示文件夹已移动，请创建新的示例。")
    return folder, repo


def simulate(folder: Path, bare_path: Path, side: str):
    """Append one override, preserving all prior text and concurrent Git edits."""
    folder, repo = Path(folder), Path(bare_path)
    if (folder.is_symlink() or repo.is_symlink() or folder.parent != repo.parent
            or folder.name != _NAME or repo.name != "Overleaf.git"):
        raise ValueError("请在本机演示项目中使用此操作。")
    names = {"local": ("local-notes.tex", "LocalNote"), "remote": ("web-notes.tex", "WebNote"),
             "conflict": ("notes.tex", "ReviewNote")}
    if side not in names:
        raise ValueError("未知的演示操作。")
    name, macro = names[side]
    stamp = time.strftime("%H:%M:%S")
    def extra(author):
        return ("\n\\def\\" + macro + "{" + author + " " + stamp + "}\n").encode()

    if side != "local":
        head = _git(repo, "rev-parse", "--verify", "refs/heads/main").decode().strip()
        if not _git(repo, "ls-tree", "--name-only", head, "--", name).strip():
            raise FileNotFoundError(2, "Missing demo file", name)
        old = _git(repo, "show", head + ":" + name)
        if side == "remote":
            _publish(repo, {name: old + extra("edit")}, head)
            return
    with os.fdopen(os.open(folder / name, os.O_APPEND | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK), "a+b") as f:
        info = os.fstat(f.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError("请检查演示项目中的笔记文件。")
        if side == "conflict":
            f.seek(0)
            if f.read() != old:
                raise ValueError("请先同步 notes.tex 中的已有改动，再模拟新冲突。")
            _publish(repo, {name: old + extra("web")}, head)
        f.write(extra("local" if side == "conflict" else "edit"))


if __name__ == "__main__":
    # Materialize only the bundled TeX source in a new build directory.
    import argparse
    parser = argparse.ArgumentParser(description="Export the offline demo for typesetting.")
    parser.add_argument("--export-tex", type=Path, required=True)
    target = parser.parse_args().export_tex
    target.mkdir(mode=0o700)
    for name, text in {**_REMOTE, **_LOCAL}.items():
        if name.endswith(".tex"):
            path = target / name
            path.parent.mkdir(exist_ok=True)
            with path.open("x", encoding="utf-8") as source:
                source.write(text)
