import AppKit
import SwiftUI

// Keep the paper and ink contrast when the Mac switches appearance.
private func palette(_ light: UInt32, _ dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        func channel(_ bits: Int) -> CGFloat { CGFloat((rgb >> bits) & 255) / 255 }
        return NSColor(srgbRed: channel(16), green: channel(8), blue: channel(0), alpha: 1)
    })
}

let paper = palette(0xFEFDF9, 0x20211F)
let sidebarPaper = palette(0xF5F4EF, 0x252623)
let ink = palette(0x262722, 0xF1F0E9)
let hairline = palette(0xE3E1D9, 0x41443F)
let seal = palette(0xC9422D, 0xF78870)
let accent = ink

struct Change: Decodable, Identifiable {
    let path: String
    let kind: String
    let choice: String?
    let diff: String?
    let remotePath: String?
    var id: String { path }
    var needsChoice: Bool { ["conflict", "delete_local", "delete_remote"].contains(kind) }
    var pending: Bool { needsChoice && choice == nil }
    var description: String {
        switch kind {
        case "upload": return L("上传")
        case "download": return L("下载")
        case "merge": return L("自动合并")
        case "delete_local": return L("网页已删除")
        case "delete_remote": return L("本地已删除")
        default: return L("版本不同")
        }
    }
    var symbol: String {
        switch kind {
        case "upload": return "arrow.up.circle.fill"
        case "download": return "arrow.down.circle.fill"
        case "merge": return "arrow.triangle.merge"
        default: return pending ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
        }
    }
    var color: Color {
        if pending { return seal }
        if kind == "download" { return ink.opacity(0.78) }
        if kind == "merge" { return .purple }
        return accent
    }
    func action(_ version: String) -> String {
        if version == "local" { return kind == "delete_remote" ? L("删除网页版") : L("保留本地") }
        return kind == "delete_local" ? L("删除本地版") : L("保留网页")
    }
}

struct Reply: Decodable {
    let event: String
    let items: [Change]?
    let message: String?
    let state: String?
    let count: Int?
    let url: String?
    let backupPath: String?
    let scope: [ScopeEntry]?
    let exclusions: [String]?
    let inclusions: [String]?
    let patterns: [String]?
    let folder: String?
}

struct Activity: Identifiable {
    let id = UUID()
    let time = Date()
    let text: String
}

// The engine owns Git and its credentials. No secrets enter argv, defaults or logs.
final class Worker {
    let task = Process()
    private let input = Pipe()
    private let output = Pipe()

    func launch(receive: @escaping @MainActor (Reply?) -> Void) throws {
        guard let file = Bundle.main.url(forResource: "leaflink", withExtension: "py") else {
            throw CocoaError(.fileNoSuchFile)
        }
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = ["-I", "-u", file.path, "--stdio"]
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        try task.run()
        let handle = output.fileHandleForReading
        let process = task
        DispatchQueue.global(qos: .utility).async {
            defer {
                try? handle.close()
                process.waitUntilExit()
                DispatchQueue.main.async { receive(nil) }
            }
            var buffer = Data()
            let decoder = JSONDecoder()
            while true {
                let bytes = handle.availableData
                guard !bytes.isEmpty else { return }
                buffer.append(bytes)
                while let end = buffer.firstIndex(of: 10) {
                    let line = buffer.prefix(upTo: end)
                    if let event = try? decoder.decode(Reply.self, from: line) {
                        DispatchQueue.main.async { receive(event) }
                    } else {
                        if process.isRunning { process.terminate() }
                        return
                    }
                    buffer.removeSubrange(...end)
                }
            }
        }
    }

    func send(_ data: [String: Any]) throws {
        var bytes = try JSONSerialization.data(withJSONObject: data)
        bytes.append(10)
        try input.fileHandleForWriting.write(contentsOf: bytes)
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        if task.isRunning { task.terminate() }
    }
}

struct ScopeEntry: Decodable, Identifiable {
    let path: String
    let reason: String
    let source: String
    let selected: Bool
    let editable: Bool
    var id: String { path }
}

@MainActor final class SyncModel: ObservableObject, Identifiable {
    enum Page { case setup, preview, active }
    let id: UUID
    private var key: String { "workspace.\(id.uuidString)." }
    private let prefs = UserDefaults.standard
    @Published var page = Page.setup
    @Published var folder = ""
    @Published var address = ""
    @Published var token = ""
    @Published var delay = "5"
    @Published var interval = "90"
    @Published var items: [Change] = []
    @Published var total = 0
    @Published var backupFolder: URL?
    @Published var status = "idle"
    @Published var message = ""
    @Published var issue = ""
    @Published var busy = false
    @Published var closing = false
    @Published var history: [Activity] = []
    @Published var scope: [ScopeEntry] = []
    @Published var exclusions: [String] = []
    @Published var inclusions: [String] = []
    @Published var patterns: [String] = []
    @Published var saved = false
    @Published var isDemo = false
    @Published var customName = "" {
        didSet { if saved { prefs.set(customName, forKey: key + "name") } }
    }
    @Published var autoResume = false {
        didSet { if saved { prefs.set(autoResume, forKey: key + "resume") } }
    }
    @Published var lastSuccess: Date?
    @Published var createCopy = false
    @Published var remember = true
    @Published var progress = ""
    @Published var sent = 0
    @Published var received = 0
    private var worker: Worker?
    private var returnToSync = false

    init(id: UUID = UUID()) {
        self.id = id
        let prefix = "workspace.\(id.uuidString)."
        if let source = prefs.string(forKey: prefix+"url"), let dir = prefs.string(forKey: prefix+"directory") {
            address = source
            folder = dir
            delay = prefs.string(forKey: prefix+"delay") ?? "5"
            interval = prefs.string(forKey: prefix+"interval") ?? "90"
            customName = prefs.string(forKey: prefix+"name") ?? ""
            lastSuccess = prefs.object(forKey: prefix+"success") as? Date
            autoResume = prefs.bool(forKey: prefix+"resume")
            remember = !prefs.bool(forKey: prefix+"temporary")
            saved = true
        }
    }

    var displayName: String {
        let name = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        if isDemo { return L("声景研究") }
        if folder.isEmpty || createCopy { return L("新项目") }
        return URL(fileURLWithPath: folder).lastPathComponent
    }
    var validTiming: Bool { (2...120).contains(Int(delay) ?? 0) && (30...3600).contains(Int(interval) ?? 0) }
    var needsToken: Bool {
        !isDemo && !remember && token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var canPreview: Bool {
        (isDemo || (!folder.isEmpty && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            && !needsToken && validTiming && !busy && !closing && worker == nil
    }
    var pending: Int { items.filter(\.pending).count }
    var paused: Bool { status == "paused" }
    var blocked: Bool { status == "blocked" }
    var stateTitle: String {
        if busy { return page == .setup ? L("正在连接") : L("正在同步") }
        if page == .setup { return L("未连接") }
        if page == .preview { return pending > 0 ? L("需要处理") : L("同步预览") }
        switch status {
        case "retry": return L("等待重试")
        case "blocked": return L("需要处理")
        case "paused": return L("已暂停")
        default: return L("自动同步中")
        }
    }
    var stateColor: Color {
        if busy { return ink }
        if blocked || pending > 0 || status == "retry" { return seal }
        return paused || page == .setup ? .secondary : seal
    }
    private func log(_ text: String) {
        guard !text.isEmpty else { return }
        history.insert(Activity(text: text), at: 0)
        if history.count > 150 { history.removeLast() }
    }
    func startDemo() {
        isDemo = true
        delay = "2"
        interval = "90"
        preview()
    }
    func resumeIfNeeded() {
        if saved && autoResume && remember && prefs.bool(forKey:key+"started") && !isDemo {
            preview(resume: true)
        }
    }
    func forget() {
        reset()
        saved = false
        for field in ["url", "directory", "name", "delay", "interval", "resume", "success", "started", "temporary"] {
            prefs.removeObject(forKey: key+field)
        }
    }
    func saveScope(exclusions: [String], inclusions: [String], patterns: [String]) {
        returnToSync = true
        send(["cmd":"scope", "exclusions":exclusions, "inclusions":inclusions,"patterns":patterns])
    }
    func refreshScope() { send(["cmd":"review"]) }
    func preview(resume: Bool = false) {
        guard canPreview else { return }
        issue = ""
        progress = isDemo ? "正在载入示例…" : "正在检查连接…"
        message = progress
        busy = true
        defer { token = "" }
        let instance = Worker()
        do {
            try instance.launch { [weak self, weak instance] reply in
                guard let self, let instance, self.worker === instance else { return }
                guard let reply else {
                    self.worker = nil
                    if !self.closing {
                        self.reset()
                        self.issue = "同步进程已退出。请检查系统命令行工具、Python 3 和 Git，再重新连接。"
                    }
                    self.closing = false
                    return
                }
                if !self.closing { self.handle(reply) }
            }
            worker = instance
            if isDemo {
                send(["cmd":"demo","uid":"00000000-0000-4000-8000-000000000002","delay":2])
            } else {
                send(["cmd":"preview","url":address.trimmingCharacters(in: .whitespacesAndNewlines),
                      "folder":folder, "token":token, "delay":Int(delay)!, "interval":Int(interval)!,
                      "create":createCopy, "remember":remember, "resume":resume])
            }
        } catch {
            busy = false
            issue = "无法启动同步服务。请检查应用资源以及 macOS 命令行工具。"
        }
    }
    func send(_ payload: [String: Any]) {
        guard let worker, !closing else { return }
        busy = true
        issue = ""
        do { try worker.send(payload) }
        catch {
            reset()
            issue = "同步服务已断开，请重新连接。"
        }
    }
    private func handle(_ reply: Reply) {
        let info = reply.message ?? ""
        if let list = reply.scope { scope = list }
        if let n = reply.count { total = n }
        switch reply.event {
        case "preview":
            page = .preview
            busy = false
            status = "preview"
            issue = ""
            message = info
            items = ordered(reply.items ?? [])
            exclusions = reply.exclusions ?? []
            inclusions = reply.inclusions ?? []
            patterns = reply.patterns ?? []
            if let dir = reply.folder { folder = dir; createCopy = false }
            if let path = reply.backupPath { backupFolder = URL(fileURLWithPath: path) }
            if let url = reply.url, url.range(of: #"^https://www\.overleaf\.com/project/[a-zA-Z0-9]+$"#,
                                             options: .regularExpression) != nil {
                if url != prefs.string(forKey:key+"url") || folder != prefs.string(forKey:key+"directory") {
                    lastSuccess = nil
                    prefs.removeObject(forKey:key+"success")
                }
                address = url
                saved = true
                for (k, v) in ["url":url, "directory":folder, "name":customName, "delay":delay, "interval":interval] {
                    prefs.set(v, forKey:key+k)
                }
                prefs.set(!remember, forKey:key+"temporary")
                prefs.set(autoResume && remember, forKey:key+"resume")
                prefs.set(false, forKey:key+"started")
            }
            if returnToSync {
                returnToSync = false
                NotificationCenter.default.post(name:Notification.Name("LeafLink.previewReady"), object:id)
            }
        case "progress": busy = true; progress = info
        case "state":
            busy = reply.state == "busy"
            message = info
            if busy { progress = info; return }
            if page == .setup { reset(); issue = info; return }
            status = reply.state ?? "paused"
            page = .active
            if let updates = reply.items { items = ordered(updates) }
            if status == "watching" {
                lastSuccess = Date()
                if saved { prefs.set(lastSuccess, forKey:key+"success") }
            }
            if saved { prefs.set(status == "watching" || status == "retry", forKey:key+"started") }
            if history.first?.text != info { log(info) }
        case "error":
            busy = false
            returnToSync = false
            message = ""
            if page == .setup { reset() }
            if page == .active { status = "blocked"; message = info; items = [] }
            issue = info.isEmpty ? "操作失败，请重试。" : info
        case "log":
            if info.hasPrefix("上传") || info.hasPrefix("采用本地") || info.hasPrefix("自动合并") { sent += 1 }
            if info.hasPrefix("下载") || info.hasPrefix("采用网页") || info.hasPrefix("自动合并") { received += 1 }
            log(info)
        default: break
        }
    }
    private func ordered(_ changes: [Change]) -> [Change] {
        changes.filter(\.needsChoice) + changes.filter { !$0.needsChoice }
    }
    func reset() {
        closing = worker != nil
        worker?.stop()
        token = ""
        page = .setup
        items = []
        scope = []
        backupFolder = nil
        history = []
        status = "idle"
        sent = 0
        received = 0
        busy = false
        message = ""
        issue = ""
        progress = ""
    }
    func disconnect() {
        if saved { prefs.set(false, forKey:key+"started") }
        reset()
    }
    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = L("选择本地 LaTeX 项目目录")
        panel.prompt = L("选择目录")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if !folder.isEmpty { panel.directoryURL = URL(fileURLWithPath: folder) }
        if panel.runModal() == .OK, let url = panel.url { folder = url.path }
    }

    func showBackups() {
        guard let folder = backupFolder else { return }
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: folder.path, isDirectory: &directory),
           directory.boolValue {
            NSWorkspace.shared.open(folder)
        } else {
            issue = "还没有备份。覆盖或删除文件前，应用会先备份原文件。"
        }
    }
}

struct PaperButton: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13))
            .padding(.horizontal, 14)
            .frame(minHeight: 30)
            .foregroundStyle(primary ? paper : ink)
            .background(primary ? ink : Color.clear, in: RoundedRectangle(cornerRadius: 3))
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(ink.opacity(primary ? 0 : 0.23), lineWidth: 0.75))
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.38 : configuration.isPressed ? 0.62 : 1)
    }
}

extension View {
    func ruled() -> some View {
        overlay(alignment: .top) { Rectangle().fill(hairline).frame(height: 0.65) }
            .overlay(alignment: .bottom) { Rectangle().fill(hairline).frame(height: 0.65) }
    }

    func paperTitle(_ size: CGFloat) -> some View {
        font(.system(size: size, weight: .regular, design: .serif)).tracking(0.5).foregroundStyle(ink)
    }
}

struct Setup: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var model: SyncModel

    private func field<Content: View>(_ title: String,
                                       @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 14) {
            Text(title)
                .foregroundStyle(ink)
                .frame(width: 142, alignment: .leading)
            content()
        }
        .controlSize(.large)
        .padding(.vertical, 14)
    }

    private func timeField(_ name: String, value: Binding<String>, range: ClosedRange<Int>) -> some View {
        let valid = range.contains(Int(value.wrappedValue) ?? 0)
        return HStack(spacing: 7) {
            Text(name)
            TextField("", text: value)
                .accessibilityLabel(name)
                .multilineTextAlignment(.trailing)
                .foregroundStyle(valid ? Color.primary : .red)
                .frame(width: 59)
            Text(L("秒")).foregroundStyle(.secondary)
            Stepper(name, value: Binding(
                get: { min(range.upperBound, max(range.lowerBound, Int(value.wrappedValue) ?? range.lowerBound)) },
                set: { value.wrappedValue = String($0) }), in: range)
                .labelsHidden()
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 15) {
                HStack(spacing: 12) {
                    VStack(alignment:.leading,spacing:9) {
                        Text(L("连接 Overleaf 项目")).paperTitle(28)
                        Text(L("通过官方 Git 接口双向同步，确认预览前不会改动论文。")).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Link(destination: URL(string: "https://www.overleaf.com/project")!) { Text(L("打开 Overleaf ↗")).foregroundStyle(ink) }
                }
                Picker(L("连接方式"), selection:$model.createCopy) {
                    Text(L("连接本地已有目录")).tag(false)
                    Text(L("下载到新文件夹")).tag(true)
                }.pickerStyle(.radioGroup).horizontalRadioGroupLayout().labelsHidden().padding(.vertical, 8)
                    .accentColor(ink)
                .onChange(of:model.createCopy) { mode in
                    if mode {
                        model.folder = FileManager.default.urls(for:.downloadsDirectory,in:.userDomainMask).first?.path ?? ""
                    } else { model.folder = "" }
                }
                VStack(spacing:0) {
                    field(L("项目地址")) {
                        TextField(L("粘贴项目网址、Git 地址或项目 ID"),text:$model.address).accessibilityLabel(L("项目地址"))
                            .disableAutocorrection(true)
                        Button(L("粘贴")) {
                            if let str = NSPasteboard.general.string(forType:.string) {
                                model.address = str.trimmingCharacters(in:.whitespacesAndNewlines)
                            }
                        }
                    }
                    Divider()
                    field(model.createCopy ? L("保存位置") : L("本地目录")) {
                        Text(model.folder.isEmpty ? L("选择或拖入单篇论文的目录") : model.folder)
                            .lineLimit(1).truncationMode(.middle).help(model.folder)
                            .foregroundStyle(model.folder.isEmpty ? Color.secondary : Color.primary)
                        Spacer()
                        Button(L("选择…")) { model.chooseFolder() }
                    }.contentShape(Rectangle()).dropDestination(for:URL.self) { urls,_ in
                        guard let url=urls.first, url.isFileURL,
                              (try? url.resourceValues(forKeys:[.isDirectoryKey]).isDirectory)==true else { return false }
                        model.folder=url.path
                        return true
                    }
                    if model.createCopy {
                        Text(L("自动新建独立子目录，已有同名目录会保留。"))
                            .frame(maxWidth:.infinity,alignment:.leading).foregroundStyle(.secondary)
                            .padding(.leading,156).padding(.bottom,12)
                    }
                    Divider()
                    field(L("Git 令牌")) {
                        SecureField(model.remember ? L("首次连接时输入，已存入钥匙串可留空") : L("粘贴令牌，仅在本次连接中使用"),text:$model.token)
                            .accessibilityLabel(L("Git 令牌"))
                        Link(destination: URL(string: "https://www.overleaf.com/user/settings")!) { Text(L("获取令牌 ↗")).foregroundStyle(ink) }
                    }
                    HStack(spacing:22) {
                        Toggle(L("存入 Mac 钥匙串"), isOn:$model.remember)
                            .onChange(of:model.remember) { if !$0 { model.autoResume=false } }
                        Toggle(L("打开应用时恢复同步"),isOn:$model.autoResume).disabled(!model.remember)
                        Spacer()
                    }.padding(.leading,156).padding(.bottom,14)
                }.textFieldStyle(.plain).buttonStyle(PaperButton()).ruled()
                DisclosureGroup(L("同步频率    ·    保存后 {0} 秒上传，每 {1} 秒检查网页", model.delay, model.interval)) {
                    HStack {
                        timeField(L("保存后等待"),value:$model.delay,range:2...120)
                        Spacer()
                        timeField(L("检查网页间隔"),value:$model.interval,range:30...3600)
                    }.padding(.top,8)
                }.padding(.vertical, 5)
                Label(L("本地已有论文时，请先在 Overleaf 创建空白项目。网页批注和修订可能受 Git 推送影响，建议先用副本试同步。"),systemImage:"info.circle")
                    .foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal:false,vertical:true)
            }.padding(.vertical,2).padding(.horizontal,1)
        }.disabled(model.busy || model.closing)
    }
}

struct Comparison: View {
    @ObservedObject private var language = AppLanguage.shared
    let change: Change
    let folder: String
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(change.path).font(.headline).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 14) {
                Text(L("− 本地")).foregroundStyle(seal)
                Text(L("+ 网页")).foregroundStyle(accent)
                Spacer()
                Text(L("最多展示 120 行差异")).foregroundStyle(.secondary)
            }.font(.callout)
            ScrollView([.horizontal, .vertical]) {
                if let diff = change.diff, !diff.isEmpty {
                    let lines = diff.components(separatedBy: "\n")
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(lines.indices, id: \.self) { i in
                            let line = (i == 0 || i == 120) ? L(lines[i]) : lines[i]
                            Text(verbatim: line.isEmpty ? " " : line)
                                .foregroundStyle(line.hasPrefix("-") ? seal :
                                    line.hasPrefix("+") ? accent : Color.primary)
                        }
                    }.font(.system(.body, design: .monospaced)).textSelection(.enabled).padding(14)
                } else {
                    Text(L("没有可显示的文本差异。请在访达中检查文件。")).foregroundStyle(.secondary).padding(14)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).ruled()
            HStack {
                let local = URL(fileURLWithPath: folder).appendingPathComponent(change.path)
                if change.kind != "delete_remote" {
                    Button(L("在访达显示本地文件")) { NSWorkspace.shared.activateFileViewerSelecting([local]) }
                }
                if let path = change.remotePath {
                    Button(L("在访达显示网页快照")) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                    }
                }
                Spacer()
                Button(L("完成")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 680, height: 460)
    }
}

struct ChangeRow: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var model: SyncModel
    let change: Change
    @Binding var comparison: Change?
    @State private var confirmDelete = false

    private func resolve(_ version: String) {
        model.send(["cmd": "resolve", "path": change.path, "choice": version])
    }

    private func decision(_ version: String) -> some View {
        let deletes = (version == "remote" && change.kind == "delete_local")
            || (version == "local" && change.kind == "delete_remote")
        return Button {
            if deletes { confirmDelete = true } else { resolve(version) }
        } label: {
            HStack(spacing: 4) {
                if change.choice == version { Image(systemName: "checkmark") }
                Text(change.action(version))
            }.foregroundStyle(deletes ? seal : .primary)
        }
        .disabled(model.busy || change.choice == version)
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: change.symbol).foregroundStyle(change.color).frame(width: 18)
            Text(verbatim: change.path).lineLimit(1).truncationMode(.middle).help(change.path)
            Spacer(minLength: 6)
            Text(change.description).foregroundStyle(.secondary).font(.callout)
            if change.needsChoice {
                Button(L("查看差异")) { comparison = change }
                decision("local")
                decision("remote")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .frame(height: 42)
        .buttonStyle(PaperButton())
        .background(change.pending ? seal.opacity(0.04) : .clear)
        .alert(L("确认删除剩余的版本？"), isPresented: $confirmDelete) {
            Button(L("取消"), role: .cancel) {}
            Button(L("确认删除"), role: .destructive) {
                resolve(change.kind == "delete_local" ? "remote" : "local")
            }
        } message: {
            Text(change.kind == "delete_local" ? L("同步时将从本地目录删除 {0}。", change.path) : L("同步时将从 Overleaf 删除 {0}。", change.path))
        }
    }
}

struct Inspect: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var model: SyncModel
    @State private var comparison: Change?

    private var heading: String {
        if model.pending > 0 { return L("{0} 个文件需要选择", model.pending) }
        if model.blocked && model.items.isEmpty { return L("同步已暂停") }
        return model.items.isEmpty ? L("两端内容一致") : L("{0} 项待同步", model.items.count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(heading).font(.headline)
                Spacer()
                if model.page == .preview {
                    Button(L("刷新预览")) { model.refreshScope() }.disabled(model.busy)
                    Text(L("共检查 {0} 个文件", model.total)).foregroundStyle(.secondary)
                }
            }
            if model.items.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: model.blocked ? "exclamationmark.triangle" : "checkmark.circle")
                        .font(.system(size: 30)).foregroundStyle(model.blocked ? seal : ink)
                    Text(model.blocked ? localizedMessage(model.message) : L("启动自动同步后，后续修改将双向更新。"))
                        .foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity).ruled()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.items) { change in
                            ChangeRow(model: model, change: change, comparison: $comparison)
                            Divider()
                        }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity).ruled()
            }
        }.sheet(item: $comparison) { Comparison(change: $0, folder: model.folder) }
    }
}

struct Monitor: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var model: SyncModel

    private func metric(_ title: String, _ number: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 15) {
            Text(String(number)).paperTitle(36).monospacedDigit()
            Text(title).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func demoButton(_ label: String, _ side: String) -> some View {
        Button(label) { model.send(["cmd":"simulate", "side":side]) }
            .buttonStyle(.plain).foregroundStyle(ink)
            .disabled(model.busy || model.status != "watching")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                metric(L("同步范围"), model.total)
                metric(L("本次已上传"), model.sent)
                metric(L("本次已下载"), model.received)
            }
            .padding(.vertical, 16).ruled()
            if model.isDemo {
                HStack(spacing: 19) {
                    Text(L("试一试")).foregroundStyle(.secondary)
                    Spacer()
                    demoButton(L("本地修改"), "local")
                    Divider().frame(height: 11)
                    demoButton(L("网页修改"), "remote")
                    Divider().frame(height: 11)
                    demoButton(L("制造冲突"), "conflict")
                }.padding(.vertical, 16)
            }
            HStack {
                Text(L("同步记录")).font(.system(size: 14, weight: .medium)).tracking(0.4)
                Spacer()
                if let date = model.lastSuccess {
                    Text(L("最近检查  ") + date.formatted(date: .omitted, time: .standard))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }.padding(.top, 18).padding(.bottom, 12)
            Rectangle().fill(hairline).frame(height: 0.7)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.history) { record in
                        let up = record.text.hasPrefix("上传")
                        let down = record.text.hasPrefix("下载")
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Image(systemName: up ? "arrow.up.right" : down ? "arrow.down.left" : "checkmark")
                                .font(.system(size: 11, weight: .medium)).frame(width: 14)
                                .foregroundStyle(ink.opacity(0.62))
                            if (up || down), let gap = record.text.range(of: "  ") {
                                Text(L(String(record.text[..<gap.lowerBound])))
                                    .font(.callout).foregroundStyle(.secondary)
                                    .frame(width: 90, alignment: .leading)
                                Text(verbatim: String(record.text[gap.upperBound...])).textSelection(.enabled)
                            } else {
                                Text(verbatim: localizedRecord(record.text)).textSelection(.enabled)
                            }
                            Spacer(minLength: 6)
                            Text(record.time.formatted(date: .omitted, time: .standard))
                                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 9)
                        Rectangle().fill(hairline.opacity(0.68)).frame(height: 0.55)
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct Project: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var model: SyncModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.displayName)
                        .paperTitle(30).lineLimit(1).truncationMode(.middle)
                    Text(model.isDemo ? L("离线示例  ·  两端都在本机，不会上传到 Overleaf") : model.folder).foregroundStyle(.secondary).lineLimit(1)
                        .truncationMode(.middle).help(model.folder).textSelection(.enabled)
                }
                Spacer()
                if model.backupFolder != nil && model.page == .active {
                    Button(L("查看备份")) { model.showBackups() }
                }
                Button(L("打开目录")) { NSWorkspace.shared.open(URL(fileURLWithPath: model.folder)) }
                if let url = URL(string: model.address), url.scheme == "https", url.host == "www.overleaf.com" {
                    Link(destination: url) {
                        Label("Overleaf", systemImage: "arrow.up.right.square")
                    }
                }
            }.buttonStyle(PaperButton())
            HStack(spacing: 10) {
                if model.busy {
                    ProgressView().controlSize(.small)
                } else {
                    Circle().fill(model.stateColor).frame(width: 7, height: 7)
                }
                Text(model.stateTitle).fontWeight(.medium)
                Divider().frame(height: 15)
                if model.busy { Text(localizedMessage(model.progress)) } else if model.page == .preview && model.message.isEmpty {
                    Text(L("此时不会修改论文。确认后将按下方列表同步。"))
                } else {
                    Text(localizedMessage(model.message)).lineLimit(3).help(localizedMessage(model.message)).textSelection(.enabled)
                }
                Spacer(minLength: 0)
            }
            .font(.callout)
            .foregroundStyle(ink.opacity(0.81))
            if model.page == .preview || model.blocked {
                Inspect(model: model)
            } else {
                Monitor(model: model)
            }
        }
    }
}

struct ActiveActions: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var model: SyncModel
    var body: some View {
        if !model.blocked {
            Button(model.paused ? L("恢复同步") : L("暂停同步")) {
                model.send(["cmd": model.paused ? "start" : "pause"])
            }.disabled(model.busy)
        }
        Button(L("预览改动")) { model.refreshScope() }.disabled(model.busy)
        if !model.paused && !model.blocked {
            Button(L("立即同步")) {
                model.send(["cmd": "sync"])
            }.buttonStyle(PaperButton(primary: true)).keyboardShortcut("r", modifiers: .command).disabled(model.busy)
        }
    }
}

struct MainWindow: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var model: SyncModel

    private var footerHint: String {
        if model.page == .setup {
            if model.busy { return localizedMessage(model.progress) }
            if model.closing { return L("正在断开连接…") }
            if model.needsToken { return L("本次使用需要填写 Git 令牌。") }
            if !model.validTiming { return L("保存等待应为 2–120 秒，网页检查间隔应为 30–3600 秒。") }
            return L("先预览文件差异，再决定是否同步。")
        }
        if model.page == .preview {
            return model.pending > 0 ? L("请选择要保留的版本，再启动同步。") : L("启动后会自动处理本地和网页端的修改。")
        }
        if model.blocked {
            return model.pending > 0 ? L("选好后请核对预览，再启动同步。") : L("请根据提示处理后预览改动。")
        }
        return model.paused ? L("当前不会自动同步。") : (model.isDemo ? L("试试修改文件，再切到「编译与 PDF」。") : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if model.page == .setup {
                    if model.isDemo {
                        VStack(spacing:14) { Text(L("声景研究 · 离线示例")).font(.title2); if !model.busy { Button(L("重新加载示例")) { model.startDemo() }.disabled(model.closing) } }.frame(maxWidth:.infinity,maxHeight:.infinity)
                    } else { Setup(model: model) }
                } else {
                    Project(model: model)
                }
            }.padding(.horizontal, 36).padding(.top, 30).padding(.bottom, 12)
            if !model.issue.isEmpty {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.circle.fill")
                    Text(localizedMessage(model.issue)).lineLimit(4).help(localizedMessage(model.issue)).textSelection(.enabled)
                    Spacer()
                    Button { model.issue = "" } label: {
                        Image(systemName: "xmark")
                    }.buttonStyle(.plain).help(L("关闭提示"))
                }.foregroundStyle(seal).padding(.horizontal, 26).padding(.bottom, 15)
            }
            Divider()
            HStack(spacing: 12) {
                if model.page != .setup {
                    if !model.isDemo { Button(L("连接设置")) { model.disconnect() }.disabled(model.busy) }
                }
                if model.page == .setup && (model.busy || model.closing) {
                    ProgressView().controlSize(.small)
                }
                if model.page == .active && !model.isDemo && model.remember && !model.blocked {
                    Toggle(L("下次打开时恢复"),isOn:$model.autoResume)
                }
                Text(footerHint).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(2).help(footerHint)
                Spacer(minLength: 2)
                switch model.page {
                case .setup:
                    if model.busy {
                        Button(L("取消")) { model.reset() }
                    } else if !model.isDemo {
                        Button(L("预览同步")) { model.preview() }
                            .buttonStyle(PaperButton(primary: true)).keyboardShortcut(.defaultAction)
                            .disabled(!model.canPreview)
                    }
                case .preview:
                    Button(L("启动自动同步")) { model.send(["cmd": "start"]) }
                        .buttonStyle(PaperButton(primary: true))
                        .disabled(model.pending > 0 || model.busy)
                case .active:
                    ActiveActions(model: model)
                }
            }
            .buttonStyle(PaperButton())
            .padding(.vertical, 16).padding(.horizontal, 36)
            .background(paper)
        }
        .frame(minWidth: 700, minHeight: 530)
        .toggleStyle(PaperCheckmark())
        .tint(accent)
    }
}
