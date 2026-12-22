<img align="right" width="112" alt="LeafLink" src="docs/icon.png">

# LeafLink

**English** · [简体中文](README.zh-CN.md) · [日本語](README.ja.md)

Save `methods.tex` in VS Code while a coauthor edits `results.tex` in Overleaf. LeafLink uploads your changes and brings theirs back to the same LaTeX folder on your Mac. It also picks up edits from TeXShop, Codex, or a script.

LeafLink is an independent, open-source macOS app. Files travel directly between your Mac and Overleaf, without Dropbox or GitHub.

**Before you connect**, check [Overleaf’s Git requirements](https://docs.overleaf.com/integrations-and-add-ons/git-integration-and-github-synchronization/git-integration#repository-not-found-errors). The project owner needs a paid subscription or separate access to Git integration. You need edit permission. The offline demo and local PDF builds work without an account.

![LeafLink showing the Soundscapes demo with one upload, five downloads, and a file-by-file sync history](docs/leaflink.png)

LeafLink follows macOS by default. Use the globe to choose English, Simplified Chinese, or Japanese. Your choice persists. Reopen LeafLink to update any remaining macOS menus.

## Install

Check [Releases](https://github.com/leochenminrui/LeafLink/releases) for a universal Mac ZIP. If none is available, build from source below. Downloaded builds are ad hoc signed and have no Apple notarization.

## Install from source

Requires macOS 13 or later and the Xcode Command Line Tools. If needed, install them first with `xcode-select --install`.

```bash
git clone https://github.com/leochenminrui/LeafLink.git
cd LeafLink
bash mac/build.sh
open build/LeafLink.app
```

The [build script](mac/build.sh) compiles and signs the app locally without overwriting existing builds. For a second build, run `bash mac/build.sh build/LeafLink-next.app`.

## Try the offline demo

On first launch, choose **Connect My Paper** or **Try the Demo**. The **Soundscapes** demo runs both sides on your Mac. Reopen it from **Demo Project** in the sidebar.

A fresh demo shows **1 upload** (`local-notes.tex`) and **5 downloads** (including `main.tex`). The [demo test](tests/test_demo.py) checks all six transfers.

1. In **Sync**, click **Edit Locally**. Wait for the upload, then click **Edit on Overleaf** and watch **Sync History** for the download.
2. Click **Create Conflict**, then **View Diff** to compare both versions of `notes.tex`. Choose one, review the preview, and click **Start Auto-Sync**.
3. Open **Files → Optional** and try adding `observations.csv`.

**Reset Demo** creates a fresh example in a new folder and keeps the old files.

With Tectonic, cached packages, and `/usr/bin/sandbox-exec`, the build script also generates a one-page PDF from the [demo source](demo.py) offline. Sync works without the PDF.

## Connect a paper

LeafLink supports `main` and `master` on Overleaf Cloud only. If your paper exists only on your Mac, create a blank Overleaf project first. Check **Integrations → Git** for Git access and make sure you can edit the project.

**If you rely on comments or tracked changes, try a copy first.** [Git pushes can displace or erase them](https://docs.overleaf.com/integrations-and-add-ons/git-integration-and-github-synchronization/git-integration#known-limitations). File backups cannot restore this review history.

1. Choose **Connect My Paper** on first launch or **Add Project** later. For **Link Existing Folder**, select or drop the paper’s root folder. For **Download to New Folder**, select a parent folder and optionally enter a **Folder name**. LeafLink remembers each location while you switch modes and creates a fresh subfolder for downloads.
2. In **Project URL**, paste the editor URL, Git URL, or 24-character project ID. Open invitations in a browser first and copy the editor URL. Read-only links won’t work.
3. On first connection, generate a [Git authentication token](https://docs.overleaf.com/integrations-and-add-ons/git-integration-and-github-synchronization/git-integration/git-integration-authentication-tokens) in [Overleaf account settings](https://www.overleaf.com/user/settings) and enter it in **Git token**. It can access other projects on your account. Keep it private and out of URLs. **Save in Keychain** stores it per project after a successful preview. Uncheck it for a single session.
4. Click **Preview Sync**. LeafLink caches Git history without changing either copy. Review transfers and merges. If **Files outside sync** appears, click it to check for missing data or attachments. If the blank project includes a template `main.tex`, compare it with yours before choosing one.
5. Click **Start Auto-Sync** and acknowledge the risk to comments and tracked changes the first time. Save a LaTeX comment locally and check Overleaf. Edit that line online, click **Sync Now**, and check the local file.

If the connection fails, follow the prompt and retry. The token field clears after a successful preview. Until then, new project settings are temporary. LeafLink warns before quitting with an unfinished setup.

## Everyday sync

- In **Connection Settings**, adjust the delay after local edits (5 seconds, range 2–120) and the Overleaf polling interval (90 seconds, range 30–3,600) while connected. To change the URL, folder, or token, choose **Disconnect & Edit…** and confirm. Frequent checks can trigger rate limits. LeafLink backs off on retries.
- Connect each paper once, in a separate, non-nested folder. In a narrow window, press ⌃⌘S to open the sidebar. Closing the window keeps sync running. Check project status or pause and resume from the menu bar. Quit with ⌘Q.
- **Resume sync on launch** is off by default. With a saved token, it checks previously active projects. New local files, conflicts, deletions, or changes to the folder, branch, or rules require review. Manually paused projects stay paused.
- Open **Settings…** with `⌘,` to configure launch at login and notifications for unexpected stops. Notifications are off by default and require macOS permission.
- LeafLink uses a separate Git repository. Downloads change working files, so pause before switching branches, rebasing, or renaming files in bulk.

## Choose files

**Files → Refresh** reloads the list without interrupting sync. Changing selections and clicking **Apply & Preview** pauses sync. Review the plan in **Sync** and click **Start Auto-Sync** to resume.

| Files | Default behavior |
| --- | --- |
| LaTeX sources, bibliographies, styles, images, fonts | Sync automatically, including new files |
| CSV, scripts, Markdown, `.bbl` | Select individually under **Optional** |
| Top-level `main.pdf` and `output.pdf`, PDFs matching a sibling `.tex` file’s name | Skip unless selected |
| Hidden files and output directories such as `build` and `out` | Skip |

LeafLink skips local symlinks during scanning. It stops if a remote candidate is a symlink or a link blocks a local destination.

Add exclusions in **Files** or a UTF-8 `.leaflinkignore` at the project root, one pattern per line. Patterns like `private/*` or `*-anonymous.tex` match relative paths or filenames case-sensitively. The `*` wildcard spans directories. Rules override checkboxes. LeafLink skips `.gitignore` rules and limits files to 50 MiB each. [Overleaf’s project limits](https://docs.overleaf.com/getting-started/free-and-premium-plans/plan-limits) also apply.

## Resolve conflicts and recover files

LeafLink tries to merge non-overlapping text edits. Overlapping edits, binary conflicts, and one-sided deletions pause the affected project. Open **View Diff** to compare local and Overleaf text side by side and choose which version to keep. If one side deleted a file, keeping the remaining copy restores it on the other side. Use **Show in Finder** for binary files or a full copy of a partial preview.

To keep both edits, merge and save locally. In **Sync**, click **Preview Changes** or **Refresh Preview** if already previewing. If the conflict remains, choose **Keep Local** for the merged file. Review the plan before clicking **Start Auto-Sync**.

**Sync Now writes files.** To review first, choose **Pause & Preview**. **Start Auto-Sync** applies the plan. **Cancel Preview** disconnects without applying any changes to your paper.

LeafLink backs up files before replacing or deleting them. To restore a file, pause sync and open **Backups**. Search by filename, check the source and time, then select a version and click **Save a Copy…**. Choose a new filename outside the project and backup folders. Compare the copy before replacing the local file, then preview again.

### What stays on your Mac

Treat `~/Library/Application Support/LeafLink/` as sensitive. It contains backups and cached Git history, including remote files excluded from sync. Excluding a file leaves existing copies on both sides intact.

LeafLink stores the latest 80 sync history entries per saved project on this Mac. They can include filenames. Disconnecting or quitting preserves them. Connecting a different address or folder resets the history.

**Remove from List…** stops sync and clears connection settings and history. It leaves your papers, backups, caches, and Keychain entries in place. Unchecking **Save in Keychain** also leaves saved tokens intact.

## Build and preview PDFs locally

Install Tectonic or latexmk separately and restart LeafLink. Open **Add Project → Build & PDF**, choose the folder and main `.tex` file, then click **Build**. No Overleaf connection is required. **Only build documents you trust.**

- **Tectonic** can download packages on demand.
- **latexmk** uses your local TeX distribution in PDF mode with shell escape and automatic configuration loading disabled.
- **Offline only** requires cached packages and `/usr/bin/sandbox-exec` to block network access for the compiler and its child processes. Offline builds won’t start without that tool.

The latest log line appears during a build. Open **Build Log** for details. A failed build may leave the last successful PDF on screen. PDFs and logs stay on your Mac.

## Source and tests

The [sync engine](leaflink.py) uses the Python standard library and system Git. Explore the [macOS app](mac/), [SwiftUI interface](mac/LeafLink.swift), [project library](mac/Library.swift), [file selection](mac/FileScope.swift), [PDF builds](mac/Typeset.swift), [language settings](mac/Language.swift), and [translations](mac/Translations.json).

Run the [tests](tests/) from the repository root. [macOS CI](.github/workflows/macos.yml) builds the app and runs the first two suites using temporary Git repositories and mock connections. The separate PDF test requires Tectonic, cached packages, and `sandbox-exec`.

```bash
/usr/bin/python3 -B -m unittest discover -s tests -v
bash tests/test_ui.sh
bash tests/test_typeset.sh
```

See the [changelog](CHANGELOG.md) and [release guide](docs/RELEASING.md) for the [release script](scripts/prepare_release.py) and [macOS packaging steps](mac/package.sh).

## License

[GNU General Public License v3.0 only](LICENSE) (`GPL-3.0-only`).
