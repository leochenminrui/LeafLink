<img align="right" width="112" alt="LeafLink" src="docs/icon.png">

# LeafLink

[English](README.md) · **简体中文** · [日本語](README.ja.md)

LeafLink 让 Mac 上的 LaTeX 目录与 Overleaf 项目自动双向同步。用 VS Code、TeXShop 或 Codex 保存的修改会自动上传，合作者在网页上的改动也会定期同步到本地。

LeafLink 是独立开发的开源应用，直连 Overleaf，无需 Dropbox 或 GitHub。

**连接前请确认 [Overleaf 的 Git 使用条件](https://docs.overleaf.com/integrations-and-add-ons/git-integration-and-github-synchronization/git-integration#repository-not-found-errors)。** 项目所有者需要有付费订阅或已获 Git 功能授权，你需要有项目编辑权限。离线示例和本地编译无需 Overleaf 账号。

![LeafLink 离线示例的同步记录，上传一个文件并下载五个文件](docs/leaflink.zh-CN.png)

界面默认跟随 macOS。点击地球图标可切换简体中文、英语和日语，重启后保留选择。部分系统菜单会在重新打开 LeafLink 后更新。

## 下载安装

可在[版本页面](https://github.com/leochenminrui/LeafLink/releases)查找适配 Apple 芯片和 Intel 的通用 ZIP。若暂无安装包，请按下方步骤从源码构建。下载版使用临时签名，未经 Apple 公证。

## 从源码安装

需要 macOS 13 或更高版本，以及 Xcode 命令行工具。若缺少命令行工具，先运行 `xcode-select --install`，安装完成后再执行下列命令。

```bash
git clone https://github.com/leochenminrui/LeafLink.git
cd LeafLink
bash mac/build.sh
open build/LeafLink.app
```

[构建脚本](mac/build.sh)会为当前 Mac 编译应用并在本机签名。已有应用不会被覆盖。再次构建时，可用 `bash mac/build.sh build/LeafLink-next.app` 指定新位置。

## 不登录也能试同步

首次启动可选「连接我的论文」或「先看示例」。示例「声景研究」的两端都在本机运行。以后可以从侧栏的「示例项目」再次打开。

全新示例会上传 1 个文件 `local-notes.tex`，下载 `main.tex` 等 5 个文件。[运行示例的测试](tests/test_demo.py)会核对这六项传输。

1. 在「同步」页点「本地修改」，上传完成后再点「网页修改」，观察下载记录。
2. 点「制造冲突」，打开「查看差异」比较 `notes.tex` 的两个版本。选择要保留的版本，核对预览，再点「启动自动同步」。
3. 到「文件」页的「可添加」中勾选 `observations.csv`，试着将它加入同步。

「重置示例」会新建一份示例，保留旧目录和文件。

构建时，若系统能找到 Tectonic、所需宏包已缓存且 `/usr/bin/sandbox-exec` 可用，脚本会在禁止联网的环境中从[示例源码](demo.py)生成一页 PDF。未能生成 PDF 时，仍可完整体验示例同步。

## 连接自己的论文

先在 Overleaf 项目左侧打开 **Integrations → Git**，确认 Git 功能可用，且你有项目编辑权限。如果论文只在本地，请先在 Overleaf 新建空白项目。目前支持 Overleaf 云端的 `main` 和 `master` 分支，暂不支持自建服务器。

**正在使用网页批注或修订时，请先用项目副本试同步。** Git 推送可能使批注和修订错位或丢失，文件备份无法恢复这些信息。[Overleaf 对 Git 的限制说明](https://docs.overleaf.com/integrations-and-add-ons/git-integration-and-github-synchronization/git-integration#known-limitations)

1. 首次打开时点「连接我的论文」，以后点「添加项目」。已有本地论文时，选「连接本地已有目录」，选择或拖入论文根目录。论文只在网页时，选「下载到新文件夹」，指定保存位置，也可填写「文件夹名称」。切换方式会分别保留已选路径，下载时会新建独立子目录。
2. 在「项目地址」中填入编辑页网址、Git 地址或 24 位项目 ID。收到邀请时，先在浏览器打开，再复制编辑页地址。只读链接无法用于同步。
3. 首次连接需在 [Overleaf 账户设置](https://www.overleaf.com/user/settings)生成 [Git 令牌](https://docs.overleaf.com/integrations-and-add-ons/git-integration-and-github-synchronization/git-integration/git-integration-authentication-tokens)，填入令牌框。令牌也能访问账号中的其他项目，请勿分享或写进网址。勾选「存入 Mac 钥匙串」后，预览成功时会按项目保存令牌。临时使用时请取消勾选。
4. 点「预览同步」建立本机 Git 缓存，两端论文内容保持不变。核对上传、下载和合并计划，若出现「另有 … 个文件不会同步」，点开检查有无遗漏的数据或附件。空白项目的 `main.tex` 可能只是模板，请先比较再选版本。
5. 点「启动自动同步」，首次启动时需确认批注和修订风险。试着在本地加一行注释，保存后检查网页。再从网页修改该行，点「立即同步」检查本地。

连接失败时可按提示修改信息后重试。预览成功后才会清空令牌框并保存新项目设置。若新项目尚未完成预览，退出前会提醒你放弃设置或继续编辑。

## 日常使用

- 默认在本地停止修改 5 秒后同步，每 90 秒检查网页。在「连接设置」中可保持连接，分别调整为 2–120 秒、30–3600 秒。若要更改项目地址、目录或令牌，点「断开并修改连接…」并确认。频繁检查可能触发限流，网络异常或限流时会延长重试间隔。
- 多篇论文可并行同步。请为每篇选择独立目录，避免嵌套或重复连接同一项目。窗口较窄时，按 ⌃⌘S 打开侧栏。关窗后仍会同步，可从菜单栏查看状态、暂停或恢复。按 ⌘Q 退出应用。
- 「打开应用时恢复同步」默认关闭。保存令牌并启用后，应用会检查上次运行中的项目。若有本地新文件待上传、冲突、删除，或目录、分支、规则有变，需重新核对预览。主动暂停的项目不会自行启动。
- 按 `⌘,` 打开「设置…」，可开启「登录时打开 LeafLink」和「同步意外停止时通知」。通知默认关闭，需要 macOS 授权。
- 每个已保存项目在本机保留最近 80 条同步记录，其中可能包含文件名。断开连接或退出应用后仍可保留。换用其他项目地址或目录后，记录会重置。
- 「从列表移除…」会停止同步并清除连接设置和同步记录，保留本地文件、网页项目、缓存、备份及钥匙串条目。取消勾选「存入 Mac 钥匙串」也不会清除已有令牌。
- LeafLink 使用独立 Git 仓库，本地原有仓库可继续使用。下载会改动工作区文件，切换分支、变基或批量重命名前请先暂停同步。

## 选择同步文件

在「文件」页点「刷新」只更新清单，不会中断同步。修改勾选后点「应用并预览」会暂停同步。请到「同步」页核对计划，再点「启动自动同步」。排除文件会保留两端已有副本，本机 Git 缓存仍包含被排除的网页文件。

| 文件类型 | 默认处理 |
| --- | --- |
| LaTeX 源码、文献库、样式、图片、字体 | 自动同步，包括符合规则的新文件 |
| CSV、代码、Markdown、`.bbl` 等附件 | 可手动勾选 |
| 根目录的 `main.pdf`、`output.pdf` 及同目录下与 TeX 文件同名的 PDF | 默认跳过，可手动勾选 |
| 隐藏文件、`build` 和 `out` 等输出目录 | 跳过 |

扫描本地目录时会跳过符号链接。如果远端待同步文件是符号链接，或本地目标路径包含符号链接，应用会暂停同步。

可在界面添加排除规则，或在论文根目录创建 UTF-8 编码的 `.leaflinkignore`，每行写一条规则，如 `private/*` 或 `*-anonymous.tex`。规则匹配相对路径或文件名，区分大小写，`*` 可跨目录。排除规则优先于勾选，已有的 `.gitignore` 不会自动生效。单个文件上限为 50 MiB，还需遵守 [Overleaf 项目限制](https://docs.overleaf.com/getting-started/free-and-premium-plans/plan-limits)。

## 处理冲突与恢复备份

同一文本文件的不同位置有改动时，LeafLink 会尝试自动合并。遇到重叠修改、图片冲突或单边删除，当前项目会暂停。点「查看差异」并排比较本地和网页文本，直接选择要保留的版本。若一端已删除文件，保留剩余版本会在另一端恢复。遇到图片或只显示部分内容时，点「在访达显示」查看完整文件。

要保留双方修改，请先在本地手动合并并保存，再到「同步」页点「预览改动」。若已在预览中，点「刷新预览」。仍有冲突时，对合并好的文件选「保留本地」，核对后点「启动自动同步」。

**「立即同步」会实际写入文件。** 只想先查看差异时，点「暂停并预览」。核对后点「启动自动同步」执行计划，也可点「取消预览」断开连接，两端论文内容保持不变。

覆盖或删除文件前，应用会备份已有内容。恢复时先暂停同步，点「查看备份」，搜索文件名，核对来源和时间。选中版本后点「另存副本…」，在同步和备份目录外用新文件名保存。比对确认后再替换本地文件并重新预览。备份和同步缓存位于 `~/Library/Application Support/LeafLink/`。

## 在本机编译与预览 PDF

无需连接 Overleaf。点「添加项目」后切到「编译与 PDF」，选择论文目录和主 `.tex` 文件，点「编译」。编译器需要另行安装，安装后请重启应用。只编译来源可信的文档。

- **Tectonic** 支持按需下载宏包。勾选「仅离线」后，需要本机已有完整的宏包缓存。
- **latexmk** 使用本地 TeX 发行版的 PDF 模式，禁用 shell escape 和配置文件自动加载。
- **仅离线** 通过 `/usr/bin/sandbox-exec` 阻止编译器及其子进程联网。系统缺少这项工具时，离线编译不会启动。

编译期间会显示最新一行日志，点「编译日志」可查看完整信息。编译失败时，预览区可能仍显示上次生成的 PDF。PDF 和日志只留在本机。

## 源码与测试

[同步引擎](leaflink.py)使用 Python 标准库和系统 Git。[Mac 界面](mac/LeafLink.swift)、[项目管理](mac/Library.swift)、[文件筛选](mac/FileScope.swift)和[编译预览](mac/Typeset.swift)使用 Swift。语言切换逻辑见 [Language.swift](mac/Language.swift)。

在仓库根目录运行以下命令。同步测试使用临时 Git 仓库和本机模拟服务，界面测试使用模拟连接。编译测试需要 Tectonic、已缓存的宏包和系统网络沙箱。

```bash
/usr/bin/python3 -B -m unittest discover -s tests -v
bash tests/test_ui.sh
bash tests/test_typeset.sh
```

[更新记录](CHANGELOG.md)列出了各版本改动。[发布指南](docs/RELEASING.md)介绍了[版本准备脚本](scripts/prepare_release.py)和 [macOS 打包流程](mac/package.sh)。

## 许可证

[GNU GPL v3.0](LICENSE)（仅限版本 3）。
