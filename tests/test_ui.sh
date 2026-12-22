#!/bin/bash
# Headless macOS test. The real Swift controllers use in-memory settings and a
# private mock Python worker. No Git, keychain helper or network call is made.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/LeafLink UI.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
mkdir -p home "示例" "论文 A" "论文 B"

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
        precondition(model.token.isEmpty)
        await settle(model)
        precondition(model.saved && model.page == .preview && model.total == 2)
        precondition(model.address.hasPrefix("https://www.overleaf.com/project/"))
        if temporary {
            precondition(model.pending == 1 && model.items.first?.diff?.count == 500_000)
            model.send(["cmd": "resolve", "path": "main.tex", "choice": "local"])
            await settle(model)
            precondition(model.pending == 0 && model.items.first?.choice == "local")
            precondition(model.page == .preview)
        }
        model.send(["cmd": "start"])
        await settle(model)
        precondition(model.page == .active && model.status == "watching")
        precondition(model.sent == 1 && model.received == 1 && model.lastSuccess != nil)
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
        a.customName = names[0]
        b.customName = names[1]
    }

    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        let prefs = MemoryDefaults.standard
        let library = ProjectLibrary()
        let demo = library.selected
        await settle(demo)
        precondition(demo.isDemo && !demo.saved)
        library.remove(demo)
        await settle(demo)

        let a = library.selected
        await connect(a, temporary: true)
        library.add()
        let b = library.selected
        await connect(b, temporary: false)
        precondition(a.id != b.id && library.activeCount == 2)
        checkLanguages(library, a, b)
        library.pauseAll()
        await settle(a)
        await settle(b)
        precondition(library.pausedCount == 2)
        library.resumeAll()
        await settle(a)
        await settle(b)
        precondition(library.activeCount == 2)

        a.saveScope(exclusions: ["intro.tex"], inclusions: ["表格.csv"], patterns: ["old/*"])
        await settle(a)
        precondition(a.page == .preview && b.page == .active)
        precondition(a.scope.first?.path == "表格.csv" && a.scope.first?.selected == true)
        precondition(a.inclusions == ["表格.csv"] && a.exclusions == ["intro.tex"])
        precondition(a.patterns == ["old/*"] && b.patterns.isEmpty)
        a.refreshScope()
        await settle(a)
        precondition(a.page == .preview && a.patterns == ["old/*"])
        a.send(["cmd": "start"])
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
        reopened.restore()
        await wait("saved project to resume") { second.status == "watching" }
        precondition(first.page == .setup && !first.busy && first.issue.isEmpty)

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
        print("Passed: worker pipe, conflict preview, temporary token, scope, languages, two projects, restore, removal")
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
    if command == "demo":
        send("preview", url="demo", folder=os.path.abspath("示例"), items=[], count=0)
        continue
    if command == "preview":
        url = "https://www.overleaf.com/project/" + req["url"].split("/")[-1]
        folder = req["folder"]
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
                     dict(path="main.tex", kind="conflict", diff="测"*500000)]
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
