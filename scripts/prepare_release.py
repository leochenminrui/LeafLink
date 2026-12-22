#!/usr/bin/env python3
"""Prepare a LeafLink release. See docs/RELEASING.md.

  version            print the version in mac/Info.plist
  prepare --bump B   bump the version (patch, minor, major, or none for the first release) and move
                     the Unreleased changelog entries under it; print the new version
  notes              print the release notes of the current version, or a preview from Unreleased
  check              used by the Release workflow: decide whether to release now

prepare edits mac/Info.plist and CHANGELOG.md. Nothing here builds, tags or publishes.
"""
import argparse
import datetime
import json
from pathlib import Path
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
PLIST = "mac/Info.plist"
CHANGELOG = "CHANGELOG.md"
REPO = "leochenminrui/LeafLink"

# One entry per language part of CHANGELOG.md, in file order.
LANGUAGES = [
    {
        "part": "# English",
        "unreleased": "## Unreleased",
        "changes": "## What's changed",
        "install": """## Install

- Download the ZIP below, unzip it, and move LeafLink to Applications. It runs on Apple silicon and Intel Macs with macOS 13 or later.
- Python and Git come from the Xcode Command Line Tools. If needed, run `xcode-select --install`.
- LeafLink is not notarized by Apple, so macOS blocks the first launch of each new version. Try to open it once, then click **Open Anyway** under **System Settings → Privacy & Security**.
- After an update, macOS may ask again for access to your folders.""",
    },
    {
        "part": "# 简体中文",
        "unreleased": "## 未发布",
        "changes": "## 更新内容",
        "install": """## 安装

- 下载下方的 ZIP，解压后将 LeafLink 移到「应用程序」。支持 Apple 芯片和 Intel Mac，需要 macOS 13 或更高版本。
- Python 和 Git 由 Xcode 命令行工具提供。若缺少，请先运行 `xcode-select --install`。
- LeafLink 未经 Apple 公证，macOS 会阻止每个新版本的首次打开。先尝试打开一次，再到「系统设置 → 隐私与安全性」点「仍要打开」。
- 更新后，macOS 可能会再次请求文件夹访问权限。""",
    },
    {
        "part": "# 日本語",
        "unreleased": "## 未リリース",
        "changes": "## 変更点",
        "install": """## インストール

- 下の ZIP をダウンロードして展開し、LeafLink を「アプリケーション」に移動します。Apple シリコンと Intel の Mac に対応し、macOS 13 以降が必要です。
- Python と Git は Xcode Command Line Tools に含まれています。未導入の場合は `xcode-select --install` を実行してください。
- LeafLink は Apple の公証を受けていないため、新しい版の初回起動は macOS にブロックされます。一度開こうとしてから、「システム設定」→「プライバシーとセキュリティ」で「このまま開く」をクリックしてください。
- 更新後、フォルダへのアクセス許可を再度求められることがあります。""",
    },
]


def plist_value(plist, key):
    found = re.findall(rf"<key>{key}</key>\s*<string>([^<]*)</string>", plist)
    if len(found) != 1:
        raise SystemExit(f"Expected one {key} in {PLIST}, found {len(found)}")
    return found[0]


def version_in(plist):
    version = plist_value(plist, "CFBundleShortVersionString")
    if not re.fullmatch(r"\d+\.\d+\.\d+", version):
        raise SystemExit(f"The version in {PLIST} must be X.Y.Z, got {version!r}")
    return version


def set_plist_value(plist, key, value):
    return re.sub(rf"(<key>{key}</key>\s*<string>)[^<]*", rf"\g<1>{value}", plist)


def next_version(version, bump):
    major, minor, patch = (int(x) for x in version.split("."))
    return {
        "none": version,
        "patch": f"{major}.{minor}.{patch + 1}",
        "minor": f"{major}.{minor + 1}.0",
        "major": f"{major + 1}.0.0",
    }[bump]


def is_prepared(changelog, version):
    """Whether any language part has a dated section for this version."""
    return re.search(rf"^## {re.escape(version)}(?: |$)", changelog, re.M) is not None


def find_section(changelog, language, head):
    """(start, end) of the text below a `## ` heading inside one language part."""
    lines = [(m.start(), m.end(), m.group()) for m in re.finditer(r"^#{1,2} .*$", changelog, re.M)]
    part, found = None, []
    for i, (_, end, text) in enumerate(lines):
        if text.startswith("# "):
            part = text.strip()
        elif part == language["part"] and re.fullmatch(head, text.strip()):
            found.append((end, lines[i + 1][0] if i + 1 < len(lines) else len(changelog)))
    if len(found) != 1:
        raise SystemExit(f"Expected one {head!r} under {language['part']!r} in {CHANGELOG}, found {len(found)}")
    return found[0]


def entries(changelog, language, version=None):
    head = rf"## {re.escape(version)} - \d{{4}}-\d\d-\d\d" if version else re.escape(language["unreleased"])
    start, end = find_section(changelog, language, head)
    body = changelog[start:end].strip()
    if not re.search(r"^- \S", body, re.M):
        raise SystemExit(f"{version or 'Unreleased'} has no entries under {language['part']!r} in {CHANGELOG}")
    return body


def prepare(root, bump, today=None):
    today = today or datetime.date.today().isoformat()
    plist = (root / PLIST).read_text(encoding="utf-8")
    changelog = (root / CHANGELOG).read_text(encoding="utf-8")
    old = version_in(plist)
    new = next_version(old, bump)
    if is_prepared(changelog, new):
        raise SystemExit(f"{CHANGELOG} already has a section for {new}. Use --bump patch, minor or major.")
    for language in LANGUAGES:
        body = entries(changelog, language)
        start, end = find_section(changelog, language, re.escape(language["unreleased"]))
        changelog = f"{changelog[:start]}\n\n## {new} - {today}\n\n{body}\n\n{changelog[end:]}"
    if bump != "none":
        plist = set_plist_value(plist, "CFBundleShortVersionString", new)
        # A plain counter: macOS needs it to grow with every release.
        plist = set_plist_value(plist, "CFBundleVersion", int(plist_value(plist, "CFBundleVersion")) + 1)
    (root / PLIST).write_text(plist, encoding="utf-8")
    (root / CHANGELOG).write_text(changelog.rstrip() + "\n", encoding="utf-8")
    return new


def notes(root):
    changelog = (root / CHANGELOG).read_text(encoding="utf-8")
    version = version_in((root / PLIST).read_text(encoding="utf-8"))
    section = version if is_prepared(changelog, version) else None
    parts = [f"{x['changes']}\n\n{entries(changelog, x, section)}\n\n{x['install']}" for x in LANGUAGES]

    def key(v):
        return [int(n) for n in v.split(".")]
    older = [v for v in re.findall(r"^## (\d+\.\d+\.\d+) ", changelog, re.M) if key(v) < key(version)]
    link = f"compare/v{max(older, key=key)}...v{version}" if older else f"commits/v{version}"
    return "\n\n---\n\n".join(parts) + f"\n\n**Full Changelog**: https://github.com/{REPO}/{link}\n"


# The release decision. Reads git and the GitHub API; never changes anything.

def run(*cmd):
    return subprocess.run(cmd, check=True, stdout=subprocess.PIPE, text=True).stdout.strip()


def prepared_commits(version):
    """Commits on main, oldest first, from the one that prepared this version."""
    oldest = None
    for sha in run("git", "log", "--first-parent", "--format=%H", "--", PLIST, CHANGELOG).split():
        try:
            same = version_in(run("git", "show", f"{sha}:{PLIST}")) == version
            same = same and is_prepared(run("git", "show", f"{sha}:{CHANGELOG}"), version)
        except subprocess.CalledProcessError:  # A file did not exist yet.
            same = False
        if not same:
            break
        oldest = sha
    if not oldest:
        raise SystemExit(f"No commit on main prepares {version}")
    return [oldest] + run("git", "rev-list", "--first-parent", "--reverse", f"{oldest}..HEAD").split()


def ci_state(repo, sha):
    """(status, conclusion) of the newest CI run for a push of this commit to main, or None."""
    runs = json.loads(run("gh", "api", f"repos/{repo}/actions/workflows/macos.yml/runs"
                                       f"?head_sha={sha}&event=push&branch=main&per_page=1"))["workflow_runs"]
    return (runs[0]["status"], runs[0]["conclusion"]) if runs else None


def find_release(repo, commits):
    """The first commit CI ran on: a push of several commits runs CI only on the last one."""
    for sha in commits:
        ci = ci_state(repo, sha)
        if ci:
            return sha, ci
    return commits[0], None


def is_published(repo, tag):
    # List instead of asking for one tag: a failed request then never looks like "not released".
    return tag in run("gh", "api", f"repos/{repo}/releases?per_page=100", "--paginate",
                      "--jq", ".[] | select(.draft | not) | .tag_name").splitlines()


def tag_commit(tag):
    lines = run("git", "ls-remote", "origin", f"refs/tags/{tag}", f"refs/tags/{tag}^{{}}").splitlines()
    return lines[-1].split()[0] if lines else None


def merged_to_main(repo, sha):
    pulls = json.loads(run("gh", "api", f"repos/{repo}/commits/{sha}/pulls"))
    return any(pr.get("merged_at") and pr["base"]["ref"] == "main"
               and pr["merge_commit_sha"] == sha for pr in pulls)


def decide(tag, sha, ci, tag_sha=None):
    """(action, message) for a version that is prepared and not published."""
    if tag_sha and tag_sha != sha:
        return "error", f"Tag {tag} exists at {tag_sha}, not at the release commit {sha}. Resolve this by hand."
    if ci is None:
        return "error", f"CI has not run on main for the release commit {sha}."
    if ci[0] != "completed":
        return "skip", f"CI is still testing the release commit {sha}. {tag} follows when it passes."
    if ci[1] != "success":
        return "error", (f"CI for the release commit {sha} concluded {ci[1]}. Re-run it, or fix the problem "
                         "and release the next version.")
    return "release", f"Releasing {tag} from {sha}."


def check(root, repo, dry_run):
    version = version_in((root / PLIST).read_text(encoding="utf-8"))
    tag, sha = f"v{version}", ""
    if dry_run:
        sha = run("git", "rev-parse", "HEAD")
        action, message = "release", f"Dry run: building {version} from {sha}. Nothing will be published."
    elif not is_prepared((root / CHANGELOG).read_text(encoding="utf-8"), version):
        action, message = "skip", f"{CHANGELOG} has no section for {version}. Nothing to release."
    elif is_published(repo, tag):
        action, message = "skip", f"{tag} is already published. Nothing to release."
    else:
        sha, ci = find_release(repo, prepared_commits(version))
        action, message = decide(tag, sha, ci, tag_commit(tag))
        if action == "release" and not merged_to_main(repo, sha):
            action, message = "skip", f"{sha} was not merged through a pull request into main."
    print(f"::{'error' if action == 'error' else 'notice'}::{message}", file=sys.stderr)
    if action != "error":
        print(f"release={'true' if action == 'release' else 'false'}\nsha={sha}\nversion={version}\ntag={tag}")
    return action != "error"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("version")
    commands.add_parser("prepare").add_argument("--bump", choices=["none", "patch", "minor", "major"], required=True)
    commands.add_parser("notes")
    checker = commands.add_parser("check")
    checker.add_argument("--repo", required=True)
    checker.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)
    if args.command == "version":
        print(version_in((ROOT / PLIST).read_text(encoding="utf-8")))
    elif args.command == "prepare":
        print(prepare(ROOT, args.bump))
    elif args.command == "notes":
        sys.stdout.write(notes(ROOT))
    elif not check(ROOT, args.repo, args.dry_run):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
