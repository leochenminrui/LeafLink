<img align="right" width="112" alt="LeafLink" src="docs/icon.png">

# LeafLink

[English](README.md) · **简体中文** · [日本語](README.ja.md)

LeafLink 让 Mac 上的 LaTeX 目录与 Overleaf 项目自动双向同步。用 VS Code、TeXShop 或 Codex 保存的修改会自动上传，合作者在网页上的改动也会定期同步到本地。

LeafLink 是独立开发的开源应用，通过 [Overleaf 官方 Git 接口](https://docs.overleaf.com/integrations-and-add-ons/git-integration-and-github-synchronization/git-integration)直连项目。同步过程无需 Dropbox 或 GitHub。

![LeafLink 离线示例的同步记录，上传一个文件并下载五个文件](docs/leaflink.zh-CN.png)

界面支持简体中文、英语和日语。默认跟随系统语言，点击地球图标即可切换，重启后保留选择。

## 下载安装

从[最新版本](https://github.com/leochenminrui/LeafLink/releases/latest)下载 ZIP，解压后将 LeafLink 移到「应用程序」。支持 Apple 芯片和 Intel Mac，需要 macOS 13 或更高版本，以及提供 Python 和 Git 的 Xcode 命令行工具（`xcode-select --install`）。

LeafLink 未经 Apple 公证，每次下载新版本后，macOS 都会阻止首次打开。先尝试打开一次，再到「系统设置 → 隐私与安全性」点「仍要打开」。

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

首次启动时会打开「声景研究」，以后也可以在侧栏点「示例项目」。**两端都在本机，无需 Overleaf 账号。**

全新示例会上传 1 个文件 `local-notes.tex`，下载 `main.tex` 等 5 个文件。[运行示例的测试](tests/test_demo.py)会核对这六项传输。

1. 在「同步」页点「本地修改」，上传完成后再点「网页修改」，观察下载记录。
2. 点「制造冲突」，打开「查看差异」比较 `notes.tex` 的两个版本。选择要保留的版本，核对预览，再点「启动自动同步」。
3. 打开「文件」查看默认排除的 `observations.csv`，试着将它加入同步。

构建时，若系统能找到 Tectonic、所需宏包已缓存且 `/usr/bin/sandbox-exec` 可用，脚本会在禁止联网的环境中从[示例源码](demo.py)生成一页 PDF。未能生成 PDF 时，仍可完整体验示例同步。

## 连接自己的论文

先在 Overleaf 项目左侧打开 **Integrations → Git**，确认 Git 功能可用，且你有项目编辑权限。如果论文只在本地，请先在 Overleaf 新建空白项目。目前支持 Overleaf 云端的 `main` 和 `master` 分支，暂不支持自建服务器。

**正在使用网页批注或修订时，请先用项目副本试同步。** Git 推送可能使批注和修订错位或丢失，文件备份无法恢复这些信息。[Overleaf 对 Git 的限制说明](https://docs.overleaf.com/integrations-and-add-ons/git-integration-and-github-synchronization/git-integration#known-limitations)

1. **添加项目。** 本地已有论文时，点「连接本地已有目录」，选择或拖入单篇论文的根目录。论文只在网页时，选「下载到新文件夹」，指定保存位置，应用会新建独立子目录。
2. **填入项目地址。** 可以使用编辑页网址、Git 地址或 24 位项目 ID。请勿使用邀请链接或只读分享链接。
3. **填写 Git 令牌。** 在 [Overleaf 账户设置](https://www.overleaf.com/user/settings)生成 [Git 令牌](https://docs.overleaf.com/integrations-and-add-ons/git-integration-and-github-synchronization/git-integration/git-integration-authentication-tokens)，填入令牌框。请勿把令牌写进网址或分享给他人。「存入 Mac 钥匙串」会在验证后按项目保存令牌。临时使用时请取消勾选。
4. **预览同步。** 此时会读取远端并建立本机 Git 缓存，论文内容保持不变。核对上传、下载、合并计划和「文件」页的同步范围。如果空白项目自带的 `main.tex` 与本地稿不同，先比较差异再选版本。
5. **启动自动同步。** 在本地加一行注释，保存后检查网页。再从网页修改该行，点「立即同步」检查本地。

## 日常使用

- 默认在本地停止修改 **5 秒**后发起同步，每 **90 秒**检查网页端。可在「连接设置」中分别调整为 2–120 秒、30–3600 秒。频繁检查可能触发限流，网络异常或限流时会延长重试间隔。
- 多篇论文可以并行同步。请为每篇选择独立目录，避免嵌套或重复连接同一项目。关闭窗口后同步仍会继续。用菜单栏的叶子图标暂停或恢复，按 ⌘Q 退出应用并停止监听。
- 保存令牌并启用「打开应用时恢复同步」后，下次启动会检查上次运行中的项目。若有新文件待上传、冲突、删除或规则变化，需重新核对预览。主动暂停的项目不会自行启动。
- **移除项目会停止同步并清除连接设置，保留本地文件、网页项目、缓存、备份及钥匙串条目。** 取消勾选「存入 Mac 钥匙串」也不会清除已有令牌。
- LeafLink 使用独立 Git 仓库，本地原有仓库可继续使用。下载会改动工作区文件，切换分支、变基或批量重命名前请先暂停同步。

## 选择同步文件

在「文件」中勾选要同步的文件，点「应用并预览」，确认后重新启动同步。**过滤规则决定哪些文件参与同步，不会删除两端已有副本，也不会清除本机 Git 缓存中的远端内容。**

| 文件类型 | 默认处理 |
| --- | --- |
| LaTeX 源码、文献库、样式、图片、字体 | 自动同步，包括符合规则的新文件 |
| CSV、代码、Markdown、`.bbl` 等附件 | 可手动勾选 |
| 根目录的 `main.pdf`、`output.pdf` 及同目录下与 TeX 文件同名的 PDF | 默认跳过，可手动勾选 |
| 隐藏文件、`build` 和 `out` 等输出目录 | 跳过 |

扫描本地目录时会跳过符号链接。如果远端待同步文件是符号链接，或本地目标路径包含符号链接，应用会暂停同步。

可在界面添加排除规则，或在论文根目录创建 UTF-8 编码的 `.leaflinkignore`，每行写一条规则，如 `private/*` 或 `*-anonymous.tex`。规则匹配相对路径或文件名，区分大小写，`*` 可跨目录。排除规则优先于勾选，已有的 `.gitignore` 不会自动生效。单个文件上限为 50 MiB，还需遵守 [Overleaf 项目限制](https://docs.overleaf.com/getting-started/free-and-premium-plans/plan-limits)。

## 处理冲突与恢复备份

同一文本文件的不同位置有改动时，LeafLink 会尝试自动合并。遇到重叠修改、图片冲突或单边删除，当前项目会暂停。点「查看差异」比较，`−` 代表本地，`+` 代表网页。要保留双方修改，可先在本地手动合并，再点「文件」里的「刷新」，回到「同步」页。若仍提示冲突，请对合并好的文件选择「保留本地」，核对预览后再点「启动自动同步」。

**「立即同步」会实际写入文件。** 只想查看差异时，点「预览改动」。预览期间同步会暂停，确认后再点「启动自动同步」。

覆盖或删除文件前，应用会备份已有内容。恢复时先暂停同步，点「查看备份」，按时间查找「本地」或「网页」目录。将旧版复制到同步目录外比对，确认后再写回本地并重新预览。备份和同步缓存位于 `~/Library/Application Support/LeafLink/`。

## 在本机编译与预览 PDF

无需连接 Overleaf。点「添加项目」后切到「编译与 PDF」，选择论文目录和主 `.tex` 文件，点「编译」。编译器需要另行安装，安装后请重启应用。只编译来源可信的文档。

- **Tectonic** 支持按需下载宏包。勾选「仅离线」后，需要本机已有完整的宏包缓存。
- **latexmk** 使用本地 TeX 发行版的 PDF 模式，禁用 shell escape 和配置文件自动加载。
- **仅离线** 通过 `/usr/bin/sandbox-exec` 阻止编译器及其子进程联网。系统缺少这项工具时，离线编译不会启动。

PDF 和编译日志只留在本机。编译失败时仍可查看上次生成的 PDF，点「编译日志」可查看或复制完整信息。

## 源码与测试

[同步引擎](leaflink.py)使用 Python 标准库和系统 Git。[Mac 界面](mac/LeafLink.swift)、[项目管理](mac/Library.swift)、[文件筛选](mac/FileScope.swift)和[编译预览](mac/Typeset.swift)使用 Swift。语言切换逻辑见 [Language.swift](mac/Language.swift)。

在仓库根目录运行以下命令。同步测试使用临时 Git 仓库和本机模拟服务，界面测试使用模拟连接。编译测试需要 Tectonic、已缓存的宏包和系统网络沙箱。

```bash
/usr/bin/python3 -B -m unittest discover -s tests -v
bash tests/test_ui.sh
bash tests/test_typeset.sh
```

## 许可证

[GNU GPL v3.0](LICENSE)（仅限版本 3）。
