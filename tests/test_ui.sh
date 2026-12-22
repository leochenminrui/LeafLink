#!/bin/bash
# Headless macOS test. The real Swift controllers use in-memory settings and a
# private mock Python worker. No Git, keychain helper or network call is made.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/LeafLink UI.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
mkdir -p home "示例" "论文 A/nested" "论文 B"

# Exclude only the views. Exercise the production Process, pipes, reply decoder,
# SyncModel and ProjectLibrary together without opening an app window.
sed -e '/^extension View/,$d' -e 's/UserDefaults/MemoryDefaults/g' \
    "$root/mac/LeafLink.swift" > test.swift
sed -e '/^private struct ProjectRow/,$d' -e 's/UserDefaults/MemoryDefaults/g' \
    "$root/mac/Library.swift" >> test.swift
sed 's/UserDefaults/MemoryDefaults/g' "$root/mac/Language.swift" >> test.swift
cat >> test.swift <<'SWIFT'
extension AppLanguage {
    static func reloadForTest() -> AppLanguage { AppLanguage() }
}

final class MemoryDefaults {
    static let standard = MemoryDefaults()
    static let globalDomain = "test.system"
    func persistentDomain(forName name: String) -> [String: Any]? {
        name == Self.globalDomain ? ["AppleLanguages": ["en-US"]] : nil
    }
    private(set) var stored: [String: Any] = [:]
    func string(forKey key: String) -> String? { stored[key] as? String }
    func stringArray(forKey key: String) -> [String]? { stored[key] as? [String] }
    func bool(forKey key: String) -> Bool { stored[key] as? Bool ?? false }
    func object(forKey key: String) -> Any? { stored[key] }
    func removeObject(forKey key: String) { stored.removeValue(forKey: key) }
    func set(_ value: Any?, forKey key: String) {
        guard let value else { removeObject(forKey: key); return }
        // Check each write, including transient values that might later be removed.
        precondition(!"\(key) \(value)".contains("DEMO_FAKE_"), "Credential in preferences")
        stored[key] = value
    }
}

@main @MainActor private struct Runner {
    static func wait(_ label: String, until ready: () -> Bool) async {
        for _ in 0..<500 {
            if ready() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        fatalError("Timeout waiting for \(label)")
    }

    static func settle(_ model: SyncModel) async {
        await wait("worker") { !model.busy && !model.closing }
        precondition(model.issue.isEmpty, model.issue)
        precondition(model.token.isEmpty)
        precondition(!model.history.contains { $0.text.contains("DEMO_FAKE_") })
    }

    static func connect(_ model: SyncModel, temporary: Bool) async {
        let label = temporary ? "A" : "B"
        model.customName = "Paper \(label)"
        model.folder = FileManager.default.currentDirectoryPath + "/论文 " + label
        model.address = String(repeating: temporary ? "1" : "2", count: 24)
        model.remember = !temporary
        model.autoResume = true
        model.token = " \t "
        precondition(model.canPreview == !temporary)
        model.token = "DEMO_FAKE_" + label
        model.delay = temporary ? "5" : "7"
        model.interval = temporary ? "90" : "120"
        precondition(model.canPreview)
        model.preview()
        precondition(model.token == "DEMO_FAKE_" + label)
        await settle(model)
        precondition(model.saved && model.page == .preview && model.total == 2)
        precondition(model.address.hasPrefix("https://www.overleaf.com/project/"))
        if temporary {
            precondition(model.pending == 1 && model.items.first?.diff?.first?.local?.count == 500_000)
            model.send(["cmd": "resolve", "path": "main.tex", "choice": "local"])
            await settle(model)
            precondition(model.pending == 0 && model.items.first?.choice == "local")
            precondition(model.page == .preview)
        }
        precondition(model.needsRiskConfirmation)
        model.startConfirmed()
        precondition(!model.needsRiskConfirmation)
        await settle(model)
        precondition(model.page == .active && model.status == "watching")
        precondition(model.sent == 1 && model.received == 1 && model.lastSuccess != nil)
    }

    static func checkSetup(_ library: ProjectLibrary, _ other: SyncModel) async {
        library.add()
        let draft = library.selected
        let root = FileManager.default.currentDirectoryPath
        let id = String(repeating: "3", count: 24)
        draft.token = "DEMO_FAKE_RETRY"
        precondition(draft.connectionIssue?.contains(L("本地目录")) == true)
        draft.folder = "/"
        precondition(draft.existingFolder == nil && draft.projectFolder == nil)
        draft.selectedFolder = root + "/论文 B"
        for url in ["https://www.overleaf.com/read/test", "https://www.overleaf.com/123456abc",
                    "https://www.overleaf.com/project/\(id)/invite/invitation", "https://evil.example/\(id)"] {
            draft.address = url
            precondition(!draft.canPreview && draft.connectionIssue != nil)
        }
        draft.address = "git clone https://git@git.overleaf.com/" + String(repeating: "1", count: 24)
        draft.preview()
        precondition(draft.issue.contains(other.displayName) && !draft.busy)
        draft.address = id
        draft.folder = other.folder + "/nested"
        draft.preview()
        precondition(draft.issue.contains(other.displayName) && !draft.busy)
        draft.folder = root
        draft.preview()
        precondition(draft.issue.contains(other.displayName) && !draft.busy)
        draft.folder = root + "/论文 B"
        draft.createCopy = true
        draft.selectedFolder = root
        draft.downloadName = "../invalid"
        precondition(!draft.canPreview)
        draft.createCopy = false
        precondition(draft.selectedFolder == root + "/论文 B")
        draft.createCopy = true
        precondition(draft.selectedFolder == root && draft.projectFolder == nil)
        draft.downloadName = "论文 C"
        draft.address = String(repeating: "4", count: 24)
        draft.preview()
        await wait("failed preview") { !draft.busy && !draft.closing }
        precondition(draft.page == .setup && !draft.issue.isEmpty && !draft.saved)
        precondition(draft.token == "DEMO_FAKE_RETRY" && !draft.issue.contains(draft.token))
        draft.address = id
        draft.preview()
        await settle(draft)
        let downloaded = root + "/论文 C-1"
        precondition(!draft.createCopy && draft.folder == downloaded && draft.displayName == "论文 C-1")
        precondition(draft.needsRiskConfirmation)
        draft.startConfirmed()
        await settle(draft)
        precondition(draft.existingFolder?.path == URL(fileURLWithPath: downloaded).resolvingSymlinksInPath().path && draft.page == .active)
        precondition(SyncModel(id: draft.id).folder == downloaded)
        library.remove(draft)
        await settle(draft)
    }

    static func checkLanguages(_ library: ProjectLibrary, _ a: SyncModel, _ b: SyncModel) {
        let language = AppLanguage.shared
        precondition(language.selection == .system)
        precondition(Language.system.resolved(["fr", "zh-Hans-CN", "ja"]) == .chinese)
        precondition(Language.system.resolved(["ja-JP", "en-US"]) == .japanese)
        precondition(Language.system.resolved(["en-GB", "zh"]) == .english)
        precondition(Language.system.resolved(["fr-FR"]) == .english)

        let folders = [a.folder, b.folder]
        let names = [a.customName, b.customName]
        a.customName = "声景研究" // A user-supplied name can also be a translation key.
        b.customName = "原稿 {1}"
        let file = "资料/实验  📄 {1}.tex"
        let other = "资料/实验  📄 {0}.tex"
        let collision = "文件名仅大小写不同，无法安全同步：{0} 和 {1}"
        let error = "本地文件正在变化，稍后重新比对："
        let timeout = "Git 等待超时，请检查网络。"
        let retry = "{0} {1} 秒后重试。"
        for (choice, label) in [(Language.chinese, "语言"), (.english, "Language"), (.japanese, "言語")] {
            language.selection = choice
            precondition(AppLanguage.reloadForTest().selection == choice && L("语言") == label)
            precondition(MemoryDefaults.standard.stringArray(forKey: "AppleLanguages") == [choice.rawValue])
            precondition(library.activeCount == 2 && [a.folder, b.folder] == folders)
            precondition(a.displayName == "声景研究" && b.displayName == "原稿 {1}")
            for project in [a, b] {
                precondition(project.stateTitle == L("自动同步中") && project.status == "watching")
                precondition(project.sent == 1 && project.received == 1 && project.total == 2)
            }
            let message = L(collision, file, other)
            precondition(message.contains(file) && message.contains(other))
            precondition(localizedMessage("文件名仅大小写不同，无法安全同步：\(file) 和 \(other)") == message)
            precondition(localizedRecord("上传  " + file) == L("上传") + "  " + file)
            precondition(localizedMessage(timeout + " 30 秒后重试。") == L(retry, L(timeout), 30))
            precondition(localizedMessage(error + file + " 90 秒后重试。") == L(retry, L(error + "{0}", file), 90))
        }
        language.selection = .system
        precondition(AppLanguage.reloadForTest().selection == .system)
        precondition(MemoryDefaults.standard.object(forKey: "AppleLanguages") == nil)
        precondition(L("语言") == "Language")
        a.customName = names[0]
        b.customName = names[1]
    }

    static func checkBackups() throws {
        let manager = FileManager.default
        let tmp = URL(fileURLWithPath: manager.currentDirectoryPath).resolvingSymlinksInPath()
        let root = tmp.appendingPathComponent("state/backups")
        let project = tmp.appendingPathComponent("论文 A")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let empty = try BackupEntry.list(in: root)
        precondition(empty.isEmpty)
        let data = Data("Before sync".utf8)
        for path in ["20260101-080900-11111111/网页/notes.tex", "20260102-151030-22222222/本地/章节/测试 A.tex"] {
            let file = root.appendingPathComponent(path)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        let link = tmp.appendingPathComponent("link")
        try manager.createSymbolicLink(at: link, withDestinationURL: project)
        let entries = try BackupEntry.list(in: root)
        precondition(entries.count == 2 && entries[0].path == "章节/测试 A.tex" && entries[1].side == "网页")
        precondition(entries[0].timestamp == "2026-01-02  15:10:30")
        let destination = tmp.appendingPathComponent("restored.tex")
        try entries[0].saveCopy(to: destination, projects: [project], root: root)
        let restored = try Data(contentsOf: destination)
        precondition(restored == data)
        let other = tmp.appendingPathComponent("another-paper")
        try manager.createDirectory(at: other, withIntermediateDirectories: true)
        for file in [destination, other.appendingPathComponent("new.tex"), project.appendingPathComponent("new.tex"), link.appendingPathComponent("new.tex"),
                     root.appendingPathComponent("new.tex")] {
            do {
                try entries[1].saveCopy(to: file, projects: [project, other], root: root)
                fatalError("Unsafe backup export")
            } catch {}
        }
        try manager.removeItem(at: entries[0].file)
        try manager.createSymbolicLink(at: entries[0].file, withDestinationURL: destination)
        let remaining = try BackupEntry.list(in: root)
        precondition(remaining.count == 1)
        do {
            try entries[0].saveCopy(to: tmp.appendingPathComponent("bad.tex"), projects: [project], root: root)
            fatalError("Backup link followed")
        } catch {}
    }

    static func main() async throws {
        try checkBackups()
        signal(SIGPIPE, SIG_IGN)
        let prefs = MemoryDefaults.standard
        // No demo process or credentials by default. Both first-run choices
        // reuse the blank project, and only verified projects are persisted.
        let drafts = ProjectLibrary(defaults: MemoryDefaults())
        let blank = drafts.selected
        precondition(drafts.showingWelcome && !blank.isDemo && !blank.busy)
        precondition(!drafts.hasDrafts && drafts.activeCount == 0 && drafts.statusIcon == "bolt.slash")
        drafts.add()
        precondition(!drafts.showingWelcome && drafts.selected === blank)
        blank.address = "https://DEMO_FAKE_USER@example.invalid"
        blank.token = "DEMO_FAKE_TOKEN"
        drafts.add()
        precondition(drafts.hasDrafts && drafts.projects.count == 2)
        precondition(drafts.title(for: blank) != drafts.title(for: drafts.selected))
        drafts.remove(blank)
        precondition(!drafts.hasDrafts && blank.token.isEmpty)
        drafts.updateWidth(680)
        drafts.toggleSidebar()
        precondition(drafts.compact && drafts.sidebarOverlay)
        drafts.select(drafts.selected)
        precondition(!drafts.sidebarOverlay)
        drafts.updateWidth(1120)
        precondition(!drafts.compact && drafts.showSidebar)

        let library = ProjectLibrary()
        precondition(library.showingWelcome)
        library.demo()
        precondition(!library.showingWelcome && library.projects.count == 1)
        let demo = library.selected
        await settle(demo)
        precondition(demo.isDemo && !demo.saved && !library.hasDrafts)
        precondition(!ProjectLibrary().showingWelcome)
        demo.resetDemo()
        await settle(demo)
        precondition(prefs.string(forKey: "LeafLink.demoID")?.count == 36 && !demo.needsRiskConfirmation)
        library.remove(demo)
        await settle(demo)

        let a = library.selected
        await connect(a, temporary: true)
        await checkSetup(library, a)
        library.add()
        let b = library.selected
        await connect(b, temporary: false)
        precondition(a.id != b.id && library.activeCount == 2)
        checkLanguages(library, a, b)
        b.refreshFiles()
        await settle(b)
        precondition(b.page == .active && b.status == "watching" && b.total == 3)
        b.changeTiming(delay: "3", interval: "100")
        await settle(b)
        precondition(b.status == "watching" && SyncModel(id: b.id).interval == "100")
        b.changeTiming(delay: "7", interval: "120")
        await settle(b)
        precondition(b.status == "watching" && SyncModel(id: b.id).delay == "7")
        precondition(library.statusIcon == "arrow.triangle.2.circlepath")
        a.status = "retry"
        precondition(library.activeCount == 1 && library.statusIcon == "clock.arrow.circlepath")
        b.status = "retry"
        precondition(library.activeCount == 0 && library.canPause)
        library.pauseAll()
        await settle(a)
        await settle(b)
        precondition(library.pausedCount == 2 && library.activeCount == 0 && library.statusIcon == "pause.circle")
        precondition(a.history.first?.symbol == "pause.circle")
        precondition(SyncModel(id: b.id).history.first?.symbol == "pause.circle")
        library.resumeAll()
        await settle(a)
        await settle(b)
        precondition(library.activeCount == 2)

        a.saveScope(exclusions: ["intro.tex"], inclusions: ["表格.csv"], patterns: ["old/*"])
        await settle(a)
        precondition(a.page == .preview && b.page == .active)
        precondition(library.activeCount == 1 && library.statusIcon == "doc.text.magnifyingglass")
        precondition(a.scope.first?.path == "表格.csv" && a.scope.first?.selected == true)
        precondition(a.inclusions == ["表格.csv"] && a.exclusions == ["intro.tex"])
        precondition(a.patterns == ["old/*"] && b.patterns.isEmpty)
        a.refreshScope()
        await settle(a)
        precondition(a.page == .preview && a.patterns == ["old/*"])
        a.startConfirmed()
        await settle(a)
        b.send(["cmd": "sync"])
        await settle(b)
        library.select(a)
        library.disconnectAll()
        await settle(a)
        await settle(b)

        // Rehydrate from stored records only. The demo and secrets must be absent.
        let reopened = ProjectLibrary()
        precondition(reopened.projects.map(\.id) == [b.id, a.id] && reopened.selectedID == a.id)
        let first = reopened.selected
        let second = reopened.projects[0]
        precondition(first.displayName == "Paper A" && first.folder == a.folder)
        precondition(second.displayName == "Paper B" && second.folder == b.folder)
        precondition(!first.remember && !first.autoResume && first.lastSuccess != nil)
        precondition(second.remember && second.autoResume && second.interval == "120")
        precondition(second.delay == "7" && second.lastSuccess != nil)
        precondition(first.token.isEmpty && second.token.isEmpty)
        precondition(!second.history.isEmpty && !second.needsRiskConfirmation)
        reopened.restore()
        await wait("saved project to resume") { second.status == "watching" }
        precondition(first.page == .setup && !first.busy && first.issue.isEmpty)

        precondition(!first.resumeNotice.isEmpty)
        reopened.remove(first)
        precondition(!first.saved && reopened.selectedID == b.id)
        precondition(!prefs.stored.keys.contains { $0.contains(a.id.uuidString) })
        reopened.disconnectAll()
        await settle(second)
        let single = ProjectLibrary()
        precondition(single.projects.map(\.id) == [b.id])
        single.remove(single.selected)
        precondition(single.projects.count == 1 && !single.selected.saved)
        precondition(!prefs.stored.keys.contains { $0.contains(b.id.uuidString) })
        precondition(prefs.stringArray(forKey: libraryKey) == [])
        print("Passed: onboarding, draft protection, compact sidebar, menu indicators, worker pipe, conflict preview, temporary token, scope, languages, two projects, restore, removal")
    }
}
SWIFT

# No production engine or credential helper is copied into this directory.
cat > leaflink.py <<'PYTHON'
import json, os, sys

def send(event, **fields):
    print(json.dumps(dict(event=event, **fields), ensure_ascii=False), flush=True)

assert sys.argv[1:] == ["--stdio"]
assert "DEMO_FAKE_" not in str(os.environ)
filters = {}
items = []
for raw in sys.stdin:
    req = json.loads(raw)
    command = req["cmd"]
    if command == "timing":
        assert (req["delay"], req["interval"]) in ((3,100), (7,120))
        send("timing")
        continue
    if command == "files":
        send("files", count=3, scope=[])
        continue
    if command == "demo":
        send("preview", url="demo", folder=os.path.abspath("示例"), items=[], count=0)
        continue
    if command == "preview":
        url = "https://www.overleaf.com/project/" + req["url"].split("/")[-1]
        folder = req["folder"]
        if req["create"]:
            assert folder == os.getcwd() and req["folderName"] == "论文 C"
            assert req["token"] == "DEMO_FAKE_RETRY"
            if url.endswith("4"*24):
                send("error", message="Git 等待超时，请检查网络。")
            else:
                assert url.endswith("3"*24)
                folder = os.path.abspath("论文 C-1")
                os.mkdir(folder)
                send("preview", url=url, folder=folder, count=1, items=[])
            continue
        temp = url.endswith("1"*24)
        assert folder == os.path.abspath("论文 A" if temp else "论文 B")
        assert req["remember"] is not temp and not req["create"]
        assert (req["delay"], req["interval"]) == ((5, 90) if temp else (7, 120))
        if req["resume"]:
            assert not temp and req["token"] == ""
        else:
            assert req["token"] == ("DEMO_FAKE_A" if temp else "DEMO_FAKE_B")
        send("progress", message="准备中")
        if temp:
            items = [dict(path="intro.tex", kind="upload"),
                     dict(path="main.tex", kind="conflict", diff=[
                         dict(local="测"*500000, localLine=1, remote="test", remoteLine=1, changed=True)])]
    if command in ("preview", "resolve", "scope", "review"):
        if command == "resolve":
            assert req["path"] == "main.tex" and req["choice"] == "local"
            items[1]["choice"] = req["choice"]
        if command == "scope":
            filters = {key: req[key] for key in ("inclusions", "exclusions", "patterns")}
            items = []
        send("preview", url=url, folder=folder, count=2, items=items,
             scope=[dict(path="表格.csv", source="本地", reason="可选附件",
                        selected=bool(filters), editable=True)], **filters)
        if not req.get("resume"):
            continue
    if command == "pause":
        send("state", state="paused", message="已暂停")
    elif command in ("preview", "start", "sync"):
        send("state", state="busy", message="检查中")
        send("log", message="上传 intro.tex")
        send("log", message="下载 main.tex")
        send("state", state="watching", message="测试完成", items=[])
    else:
        raise ValueError("Unknown mock command")
PYTHON

swiftc -parse-as-library -target "$(uname -m)-apple-macosx13.0" test.swift -o check
cp "$root/mac/Translations.json" .
HOME="$tmp/home" CFFIXED_USER_HOME="$tmp/home" ./check
