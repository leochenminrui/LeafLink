<img align="right" width="112" alt="LeafLink" src="docs/icon.png">

# LeafLink

**English** · [简体中文](README.zh-CN.md) · [日本語](README.ja.md)

Save `methods.tex` in VS Code while a coauthor edits `results.tex` in Overleaf. LeafLink uploads your changes and brings theirs back to the same LaTeX folder on your Mac. It also picks up edits from TeXShop, Codex, or a script.

LeafLink is an independent, open-source macOS app. It uses [Overleaf’s official Git integration](https://docs.overleaf.com/integrations-and-add-ons/git-integration-and-github-synchronization/git-integration). Your files travel directly between your Mac and Overleaf, without Dropbox or GitHub.

![LeafLink showing the Soundscapes demo with one upload, five downloads, and a file-by-file sync history](docs/leaflink.png)

LeafLink follows macOS by default. Use the globe to choose English, Simplified Chinese, or Japanese. LeafLink remembers your choice.

## Install

Download the ZIP from the [latest release](https://github.com/leochenminrui/LeafLink/releases/latest), unzip it, and move LeafLink to Applications. It runs on Apple silicon and Intel Macs with macOS 13 or later, and needs the Xcode Command Line Tools for Python and Git (`xcode-select --install`).

LeafLink is not notarized by Apple, so macOS blocks the first launch of each version you download. Try to open it once, then click **Open Anyway** under **System Settings → Privacy & Security**.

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

**Soundscapes** opens on first launch or via **Demo Project** in the sidebar. Both sides run on your Mac. No Overleaf account required.

A fresh demo shows **1 upload** (`local-notes.tex`) and **5 downloads** (including `main.tex`). The [demo test](tests/test_demo.py) checks all six transfers.

1. In **Sync**, click **Edit Locally**. Wait for the upload, then click **Edit on Overleaf** and watch **Sync History** for the download.
2. Click **Create Conflict**, then **View Diff** to compare both versions of `notes.tex`. Choose one, review the preview, and click **Start Auto-Sync**.
3. Open **Files → Optional** and try adding `observations.csv`.

With Tectonic, cached packages, and `/usr/bin/sandbox-exec`, the build script also generates a one-page PDF from the [demo source](demo.py) offline. Sync works without the PDF.

## Connect a paper

LeafLink supports `main` and `master` on Overleaf Cloud only. If your paper exists only on your Mac, create a blank Overleaf project first. Check **Integrations → Git** for Git access and make sure you can edit the project.

**If you rely on comments or tracked changes, try a copy first.** [Git pushes can displace or erase them](https://docs.overleaf.com/integrations-and-add-ons/git-integration-and-github-synchronization/git-integration#known-limitations). File backups cannot restore this review history.

1. Click **Add Project**. Under **Link Existing Folder**, select or drop the paper’s root folder. For **Download to New Folder**, select a parent folder. LeafLink creates a new subfolder.
2. In **Project URL**, paste the editor URL, Git URL, or 24-character project ID. Invitation and read-only links won’t work.
3. Generate a [Git authentication token](https://docs.overleaf.com/integrations-and-add-ons/git-integration-and-github-synchronization/git-integration/git-integration-authentication-tokens) in [Overleaf account settings](https://www.overleaf.com/user/settings). Paste it into **Git token**. A token can access other projects on your account. Keep it private and out of URLs. **Save in Keychain** stores it per project after authentication. Uncheck it for a single session.
4. Click **Preview Sync** to cache Git history without changing either copy. Review uploads, downloads, and merges. Check **Files** for private material. Compare any starter `main.tex` with yours before choosing which to keep.
5. Click **Start Auto-Sync**. Save a LaTeX comment locally and check Overleaf. Edit the same line online, click **Sync Now**, and check the local file.

## Everyday sync

- In **Connection Settings**, adjust the delay after local edits (5 seconds by default, range 2–120) and Overleaf checks (every 90 seconds, range 30–3,600). Frequent checks can trigger rate limits. LeafLink backs off after network errors or throttling.
- Connect each paper once, in a separate, non-nested folder. Sync continues after closing the window. Pause or resume projects from the menu bar leaf, or quit with ⌘Q.
- With a saved token, **Resume sync on launch** restarts previously active projects after checking for new uploads, deletions, conflicts, or rule changes requiring review. Manually paused projects stay paused.
- LeafLink uses a separate Git repository. Downloads change working files, so pause before switching branches, rebasing, or renaming files in bulk.

## Choose files

In **Files**, change the selections, click **Apply & Preview**, then review the plan and restart sync.

| Files | Default behavior |
| --- | --- |
| LaTeX sources, bibliographies, styles, images, fonts | Sync automatically, including new files |
| CSV, scripts, Markdown, `.bbl` | Select individually under **Optional** |
| Top-level `main.pdf` and `output.pdf`, PDFs matching a sibling `.tex` file’s name | Skip unless selected |
| Hidden files and output directories such as `build` and `out` | Skip |

LeafLink skips local symlinks during scanning. It stops if a remote candidate is a symlink or a link blocks a local destination.

Add exclusions in **Files** or a UTF-8 `.leaflinkignore` at the project root, one pattern per line. Patterns like `private/*` or `*-anonymous.tex` match relative paths or filenames case-sensitively. The `*` wildcard spans directories. Rules override checkboxes. LeafLink skips `.gitignore` rules and limits files to 50 MiB each. [Overleaf’s project limits](https://docs.overleaf.com/getting-started/free-and-premium-plans/plan-limits) also apply.

## Resolve conflicts and recover files

LeafLink tries to merge non-overlapping text edits. Overlapping edits, binary conflicts, and one-sided deletions pause the affected project. In **View Diff**, `−` marks local lines and `+` marks Overleaf lines. To keep both edits, merge them locally, then use **Files → Refresh** and return to **Sync**. If the conflict remains, choose **Keep Local** for the merged file. Review the preview before clicking **Start Auto-Sync**.

**Sync Now writes files.** To inspect changes first, choose **Preview Changes**. Sync pauses until you click **Start Auto-Sync**.

LeafLink backs up existing content before overwriting or deleting it. To restore a file, pause sync and open **Backups**. Find the timestamp and look under `本地` (local) or `网页` (Overleaf). Compare a copy outside the synced folder before restoring it locally and previewing again.

### What stays on your Mac

Treat `~/Library/Application Support/LeafLink/` as sensitive. It contains backups and cached Git history, including remote files excluded from sync. Excluding a file leaves existing copies on both sides intact.

**Remove from List…** stops sync and clears connection settings. It leaves your papers, backups, caches, and Keychain entries in place. Unchecking **Save in Keychain** also leaves previously saved tokens intact.

## Build and preview PDFs locally

Install Tectonic or latexmk separately and restart LeafLink. Open **Add Project → Build & PDF**, choose the folder and main `.tex` file, then click **Build**. No Overleaf connection is required. **Only build documents you trust.**

- **Tectonic** can download packages on demand.
- **latexmk** uses your local TeX distribution in PDF mode with shell escape and automatic configuration loading disabled.
- **Offline only** requires cached packages and `/usr/bin/sandbox-exec` to block network access for the compiler and its child processes. Offline builds won’t start without that tool.

PDFs and build logs stay on your Mac. If a build fails, the last successful PDF may remain visible. Open **Build Log** to inspect or copy the error.

## Source and tests

The [sync engine](leaflink.py) uses the Python standard library and system Git. Explore the [macOS app](mac/), [SwiftUI interface](mac/LeafLink.swift), [project library](mac/Library.swift), [file selection](mac/FileScope.swift), [PDF builds](mac/Typeset.swift), [language settings](mac/Language.swift), and [translations](mac/Translations.json).

Run the [tests](tests/) from the repository root. [macOS CI](.github/workflows/macos.yml) builds the app and runs the first two suites using temporary Git repositories and mock connections. The separate PDF test requires Tectonic, cached packages, and `sandbox-exec`.

```bash
/usr/bin/python3 -B -m unittest discover -s tests -v
bash tests/test_ui.sh
bash tests/test_typeset.sh
```

## License

[GNU General Public License v3.0 only](LICENSE) (`GPL-3.0-only`).
