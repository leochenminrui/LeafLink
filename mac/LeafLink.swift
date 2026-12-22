import AppKit
import SwiftUI
import UserNotifications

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

struct ComparisonLine: Decodable {
    let local: String?
    let remote: String?
    let localLine: Int?
    let remoteLine: Int?
    let changed: Bool
    let ending: Bool?
}

struct Change: Decodable, Identifiable {
    let path: String
    let kind: String
    let choice: String?
    let diff: [ComparisonLine]?
    let truncated: Bool?
    let localSize: Int?
    let remoteSize: Int?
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
    func deletes(_ version: String) -> Bool {
        (version == "remote" && kind == "delete_local") || (version == "local" && kind == "delete_remote")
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
    let firstConnection: Bool?
}

struct Activity: Codable, Identifiable {
    let id: UUID
    let time: Date
    let text: String
    let symbol: String

    init(text: String, symbol: String) {
        self.id = UUID()
        self.time = Date()
        self.text = text
        self.symbol = symbol
    }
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
    @Published var downloadParent = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path ?? ""
    @Published var downloadName = ""
    @Published var remember = true
    @Published var progress = ""
    @Published var sent = 0
    @Published var received = 0
    private var worker: Worker?
    @Published var resumeNotice = ""
    @Published var firstConnection = false
    private var returnToSync = false
    private var resuming = false
    private var requestedReview = false
    private var demoID: String {
        prefs.string(forKey: "LeafLink.demoID") ?? "00000000-0000-4000-8000-000000000002"
    }
    weak var library: ProjectLibrary?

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
            if let encoded = prefs.string(forKey: prefix+"history"),
               let records = try? JSONDecoder().decode([Activity].self, from: Data(encoded.utf8)) {
                history = Array(records.prefix(80))
            }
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

    // The parent of a new download is never itself a paper folder.
    var selectedFolder: String {
        get { createCopy ? downloadParent : folder }
        set {
            if createCopy { downloadParent = newValue } else { folder = newValue }
        }
    }
    var projectFolder: URL? {
        guard !createCopy, folder.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL
        return url.path == "/" ? nil : url
    }
    var existingFolder: URL? {
        guard let url = projectFolder?.resolvingSymlinksInPath(), url.path != "/",
              (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
        return url
    }
    func openFolder() {
        guard let url = existingFolder, NSWorkspace.shared.open(url) else {
            issue = "无法打开项目，请确认所选文件夹仍然存在。"
            return
        }
    }
    private var inputAddress: String {
        address.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^git\s+clone\s+"#, with: "", options: .regularExpression)
    }
    private static let site = #"^https://(?:(?:www|cn)\.)?overleaf\.com/"#
    private var projectID: String? {
        var value = inputAddress
        if value.range(of: Self.site + "project/", options: .regularExpression) != nil {
            value = String(value.prefix { $0 != "?" && $0 != "#" })
        }
        value = value.replacingOccurrences(of: Self.site + "project/", with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^https://(?:git@)?git\.overleaf\.com/"#, with: "", options: .regularExpression)
        guard value.range(of: #"^[a-fA-F0-9]{24}(?:\.git)?/?$"#, options: .regularExpression) != nil else { return nil }
        return value.prefix(24).lowercased()
    }
    var connectionIssue: String? {
        if isDemo { return nil }
        if !inputAddress.isEmpty {
            if inputAddress.range(of: Self.site + #"read(?:/|$)"#, options: .regularExpression) != nil {
                return L("项目地址是只读链接。请申请编辑权限，再粘贴编辑页地址。")
            }
            let invitation = #"(?:invite|join|share|[0-9]+[a-zA-Z]|project/[^/?#]+(?:/|\?[^#]*)(?:invite|join|share))"#
            if inputAddress.range(of: Self.site + invitation, options: .regularExpression) != nil {
                return L("项目地址是邀请或分享链接。请先在浏览器中打开，再复制编辑页地址。")
            }
            if projectID == nil {
                return L("项目地址无效。请粘贴编辑页地址、Git 地址或 24 位项目 ID。请勿把令牌放进地址。")
            }
        }
        var missing: [String] = []
        if inputAddress.isEmpty { missing.append(L("项目地址")) }
        if selectedFolder.isEmpty { missing.append(createCopy ? L("保存位置") : L("本地目录")) }
        if needsToken { missing.append(L("Git 令牌")) }
        if !missing.isEmpty { return L("请补充以下信息：{0}", missing.joined(separator: " · ")) }
        guard selectedFolder.hasPrefix("/"), (selectedFolder as NSString).standardizingPath != "/" else {
            return createCopy ? L("请选择有效的保存位置，不能使用磁盘根目录。") : L("请选择一个独立的论文文件夹。")
        }
        if createCopy {
            let name = downloadName.trimmingCharacters(in: .whitespaces).precomposedStringWithCanonicalMapping
            if name.hasPrefix(".") || downloadName.contains(where: { "/\\:".contains($0) })
                || downloadName.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) {
                return L("文件夹名称不能以点开头，也不能包含斜杠、反斜杠、冒号或控制字符。")
            }
            if name.utf8.count > 251 { return L("文件夹名称过长，请缩短后再试。") }
        }
        if !validTiming { return L("保存等待应为 2–120 秒，网页检查间隔应为 30–3600 秒。") }
        return nil
    }
    var canPreview: Bool {
        !busy && !closing && worker == nil && connectionIssue == nil
    }
    var pending: Int { items.filter(\.pending).count }
    var paused: Bool { status == "paused" }
    var blocked: Bool { status == "blocked" }
    var stateTitle: String {
        if busy { return page == .setup ? L("正在连接") : L("正在同步") }
        if page == .setup { return L("未连接") }
        if page == .preview { return pending > 0 ? L("需要处理") : L("预览中，未同步") }
        switch status {
        case "retry": return L("等待重试")
        case "blocked": return L("需要处理")
        case "paused": return L("已暂停")
        case "watching": return L("自动同步中")
        default: return L("未连接")
        }
    }
    var stateColor: Color {
        if busy { return ink }
        if blocked || pending > 0 || status == "retry" { return seal }
        if paused || page == .preview { return palette(0xA76418, 0xE5B266) }
        return page == .setup ? .secondary : palette(0x39765D, 0x89BEA2)
    }
    private func log(_ text: String, symbol: String = "checkmark") {
        guard !text.isEmpty else { return }
        history.insert(Activity(text: text, symbol: symbol), at: 0)
        if history.count > 80 { history.removeLast() }
    }
    private func saveHistory() {
        guard saved, let data = try? JSONEncoder().encode(history) else { return }
        prefs.set(String(decoding: data, as: UTF8.self), forKey: key+"history")
    }
    private func notifyStop() {
        guard prefs.bool(forKey: "LeafLink.notifyStops"), !isDemo, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = displayName
        content.body = L("同步已中断，请打开 LeafLink 查看原因。")
        let request = UNNotificationRequest(identifier: "LeafLink.stop.\(id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
    private func recordStop(_ reason: String) {
        log(reason, symbol: "exclamationmark.triangle")
        saveHistory()
        notifyStop()
    }
    var needsRiskConfirmation: Bool { !isDemo && !prefs.bool(forKey: key+"riskAccepted") }
    func startConfirmed() {
        guard page == .preview, pending == 0, !busy else { return }
        if saved && !isDemo { prefs.set(true, forKey: key+"riskAccepted") }
        send(["cmd": "start"])
    }
    func resetDemo() {
        guard isDemo, !busy, !closing else { return }
        prefs.set(UUID().uuidString, forKey: "LeafLink.demoID")
        history = []
        lastSuccess = nil
        sent = 0
        received = 0
        folder = ""
        scope = []
        items = []
        backupFolder = nil
        page = .setup
        status = "idle"
        if worker == nil { startDemo() }
        else { send(["cmd":"demo", "uid":demoID, "delay":2]) }
    }
    func startDemo() {
        isDemo = true
        delay = "2"
        interval = "90"
        preview()
    }
    func resumeIfNeeded() {
        guard saved && !isDemo else { return }
        if !remember {
            resumeNotice = "未恢复同步。请重新填写本次使用的 Git 令牌。"
        } else if !autoResume {
            resumeNotice = "未开启自动恢复。请预览后启动同步。"
        } else if !prefs.bool(forKey:key+"started") {
            resumeNotice = "上次未在同步。请预览后手动启动。"
        } else if needsRiskConfirmation {
            resumeNotice = "请先预览并确认 Git 推送风险，再恢复同步。"
        } else {
            preview(resume: true)
        }
    }
    func forget() {
        reset()
        saved = false
        history = []
        for field in ["riskAccepted", "history", "url", "directory", "name", "delay", "interval", "resume", "success", "started", "temporary"] {
            prefs.removeObject(forKey: key+field)
        }
    }
    func saveScope(exclusions: [String], inclusions: [String], patterns: [String]) {
        returnToSync = true
        send(["cmd":"scope", "exclusions":exclusions, "inclusions":inclusions,"patterns":patterns])
    }
    func refreshScope() { send(["cmd":"review"]) }
    func refreshFiles() { send(["cmd":"files"]) }

    func changeTiming(delay: String, interval: String) {
        guard !busy, let seconds = Int(delay), let poll = Int(interval),
              (2...120).contains(seconds), (30...3600).contains(poll) else { return }
        self.delay = delay
        self.interval = interval
        send(["cmd":"timing", "delay":seconds, "interval":poll])
    }
    func preview(resume: Bool = false) {
        guard canPreview else { return }
        if !isDemo, let projectID, let duplicate = library?.duplicateIssue(for: self, projectID: projectID) {
            issue = duplicate
            return
        }
        issue = ""
        resumeNotice = ""
        resuming = resume
        progress = isDemo ? "正在载入示例…" : "正在检查连接…"
        message = progress
        busy = true
        let instance = Worker()
        do {
            try instance.launch { [weak self, weak instance] reply in
                guard let self, let instance, self.worker === instance else { return }
                guard let reply else {
                    self.worker = nil
                    if !self.closing {
                        self.reset(keepToken: self.page == .setup)
                        self.issue = "同步进程已退出。请检查系统命令行工具、Python 3 和 Git，再重新连接。"
                        self.recordStop(self.issue)
                    }
                    self.closing = false
                    return
                }
                if !self.closing { self.handle(reply) }
            }
            worker = instance
            if isDemo {
                send(["cmd":"demo","uid":demoID,"delay":2])
            } else {
                send(["cmd":"preview","url":address.trimmingCharacters(in: .whitespacesAndNewlines),
                      "folder":selectedFolder, "folderName":createCopy ? downloadName : "",
                      "token":token, "delay":Int(delay)!, "interval":Int(interval)!,
                      "create":createCopy, "remember":remember, "resume":resume])
            }
        } catch {
            busy = false
            issue = "无法启动同步服务。请检查应用资源以及 macOS 命令行工具。"
            if resuming { recordStop(issue) }
        }
    }
    func send(_ payload: [String: Any]) {
        guard let worker, !closing else { return }
        busy = true
        issue = ""
        requestedReview = ["review", "scope", "resolve"].contains(payload["cmd"] as? String ?? "")
        do { try worker.send(payload) }
        catch {
            reset(keepToken: page == .setup)
            issue = "同步服务已断开，请重新连接。"
            recordStop(issue)
        }
    }
    private func handle(_ reply: Reply) {
        let info = reply.message ?? ""
        if let list = reply.scope { scope = list }
        if let n = reply.count { total = n }
        switch reply.event {
        case "files", "timing":
            busy = false
            issue = info
            if reply.event == "timing", info.isEmpty && saved {
                prefs.set(delay, forKey:key+"delay")
                prefs.set(interval, forKey:key+"interval")
            }
        case "preview":
            let interrupted = (resuming && !info.isEmpty) || (page == .active && !requestedReview && !paused)
            firstConnection = reply.firstConnection ?? false
            requestedReview = false
            resuming = false
            token = ""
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
                    history = []
                    for field in ["success", "history", "riskAccepted"] { prefs.removeObject(forKey:key+field) }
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
            if interrupted {
                recordStop(info.isEmpty ? "预览中，未同步" : info)
            } else if !info.isEmpty {
                log(info, symbol: "doc.text.magnifyingglass")
                saveHistory()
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
            if page == .setup { reset(keepToken: true); issue = info; return }
            let previous = status
            status = reply.state ?? "paused"
            page = .active
            if let updates = reply.items { items = ordered(updates) }
            if status == "watching" {
                lastSuccess = Date()
                if saved { prefs.set(lastSuccess, forKey:key+"success") }
            }
            if saved { prefs.set(status == "watching" || status == "retry", forKey:key+"started") }
            if history.first?.text != info || previous != status {
                let icons = ["paused":"pause.circle", "blocked":"exclamationmark.triangle", "retry":"clock.arrow.circlepath"]
                log(info, symbol: icons[status] ?? "checkmark")
                saveHistory()
            }
            if (blocked || status == "retry") && previous != status { notifyStop() }
        case "error":
            busy = false
            returnToSync = false
            message = ""
            let unexpected = resuming || page != .setup
            if saved && page != .setup { prefs.set(false, forKey: key+"started") }
            if page == .setup { reset(keepToken: true) }
            if page == .active { status = "blocked"; message = info; items = [] }
            issue = info.isEmpty ? "操作失败，请重试。" : info
            if unexpected { recordStop(issue) }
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
    func reset(keepToken: Bool = false) {
        closing = worker != nil
        worker?.stop()
        if !keepToken { token = "" }
        page = .setup
        items = []
        scope = []
        backupFolder = nil
        requestedReview = false
        returnToSync = false
        resuming = false
        status = "idle"
        sent = 0
        received = 0
        busy = false
        message = ""
        issue = ""
        progress = ""
    }
    func disconnect() {
        if saved {
            prefs.set(false, forKey:key+"started")
            log("未连接", symbol:"bolt.slash")
            saveHistory()
        }
        reset()
    }
    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = createCopy ? L("保存位置") : L("选择本地 LaTeX 项目目录")
        panel.prompt = L("选择目录")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if !selectedFolder.isEmpty { panel.directoryURL = URL(fileURLWithPath: selectedFolder) }
        if panel.runModal() == .OK, let url = panel.url { selectedFolder = url.path }
    }

}

struct BackupEntry: Identifiable {
    let file: URL
    let path: String
    let side: String
    let stamp: String
    var id: URL { file }

    var timestamp: String {
        let s = stamp.prefix(15)
        return "\(s.prefix(4))-\(s.dropFirst(4).prefix(2))-\(s.dropFirst(6).prefix(2))  " +
               "\(s.dropFirst(9).prefix(2)):\(s.dropFirst(11).prefix(2)):\(s.suffix(2))"
    }

    static func list(in root: URL) throws -> [BackupEntry] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let base = root.standardizedFileURL
        guard base.resolvingSymlinksInPath().path == base.path,
              let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: Array(keys),
                                                         options: .skipsHiddenFiles) else {
            throw CocoaError(.fileReadUnknown)
        }
        var result: [BackupEntry] = []
        for case let url as URL in files {
            let info = try url.resourceValues(forKeys: keys)
            guard info.isRegularFile == true, info.isSymbolicLink != true else { continue }
            // Foundation can enumerate /var under /private/var on macOS.
            let file = url.standardizedFileURL
            guard file.path.hasPrefix(base.path + "/") else { continue }
            let parts = Array(file.pathComponents.dropFirst(base.pathComponents.count))
            guard parts.count >= 3, ["本地", "网页"].contains(parts[1]),
                  parts[0].range(of: #"^\d{8}-\d{6}-\d{8}$"#, options: .regularExpression) != nil else { continue }
            result.append(BackupEntry(file: file, path: parts.dropFirst(2).joined(separator: "/"),
                                      side: parts[1], stamp: parts[0]))
        }
        return result.sorted { $0.stamp == $1.stamp ? $0.path < $1.path : $0.stamp > $1.stamp }
    }

    // Never overwrite a file or restore straight into a watched folder.
    func saveCopy(to destination: URL, projects: [URL], root: URL) throws {
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        for protected in projects + [root.deletingLastPathComponent()] {
            let prefix = protected.resolvingSymlinksInPath().standardizedFileURL.path.lowercased() + "/"
            guard !(parent.path.lowercased() + "/").hasPrefix(prefix) else {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        guard file.resolvingSymlinksInPath().path == file.path,
              file.path.hasPrefix(root.standardizedFileURL.path + "/"),
              try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnknown)
        }
        let target = parent.appendingPathComponent(destination.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: target)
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
                if !model.resumeNotice.isEmpty {
                    Label(localizedMessage(model.resumeNotice), systemImage: "pause.circle").foregroundStyle(seal)
                }
                Picker(L("连接方式"), selection:$model.createCopy) {
                    Text(L("连接本地已有目录")).tag(false)
                    Text(L("下载到新文件夹")).tag(true)
                }.pickerStyle(.radioGroup).horizontalRadioGroupLayout().labelsHidden().padding(.vertical, 8)
                    .accentColor(ink)
                Text(L("Overleaf 云端项目需要所有者有付费订阅，或项目已获 Git 权限。"))
                    .foregroundStyle(ink).fixedSize(horizontal: false, vertical: true)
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
                        Text(model.selectedFolder.isEmpty ? L("选择或拖入单篇论文的目录") : model.selectedFolder)
                            .lineLimit(1).truncationMode(.middle).help(model.selectedFolder)
                            .foregroundStyle(model.selectedFolder.isEmpty ? Color.secondary : Color.primary)
                        Spacer()
                        Button(L("选择…")) { model.chooseFolder() }
                    }.contentShape(Rectangle()).dropDestination(for:URL.self) { urls,_ in
                        guard let url=urls.first, url.isFileURL,
                              (try? url.resourceValues(forKeys:[.isDirectoryKey]).isDirectory)==true else { return false }
                        model.selectedFolder=url.path
                        return true
                    }
                    if model.createCopy {
                        Divider()
                        field(L("文件夹名称")) {
                            TextField(L("可选，留空时根据项目 ID 命名"), text: $model.downloadName)
                                .accessibilityLabel(L("文件夹名称")).disableAutocorrection(true)
                        }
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
                Label(L("Git 推送可能导致网页批注和修订丢失。LeafLink 备份无法恢复这些内容。"),
                      systemImage:"exclamationmark.triangle")
                    .foregroundStyle(ink).lineSpacing(3).fixedSize(horizontal:false,vertical:true)
                if !model.createCopy {
                    Text(L("本地已有论文时，可在 Overleaf 新建空白项目。网页的 main.tex 可能只是模板，请在预览时核对。"))
                        .foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal:false,vertical:true)
                }
            }.padding(.vertical,2).padding(.horizontal,1)
        }.disabled(model.busy || model.closing)
    }
}

private struct VersionButton: View {
    @ObservedObject var model: SyncModel
    let change: Change
    let version: String
    var done: () -> Void = {}
    @State private var confirmDelete = false

    private func choose() {
        model.send(["cmd": "resolve", "path": change.path, "choice": version])
        done()
    }

    var body: some View {
        let deletes = change.deletes(version)
        Button {
            if deletes { confirmDelete = true } else { choose() }
        } label: {
            HStack(spacing: 4) {
                if change.choice == version { Image(systemName: "checkmark") }
                Text(change.action(version))
            }.foregroundStyle(deletes ? seal : ink)
        }
        .disabled(model.busy || change.choice == version)
        .alert(L("确认删除剩余的版本？"), isPresented: $confirmDelete) {
            Button(L("取消"), role: .cancel) {}
            Button(L("确认删除"), role: .destructive) { choose() }
        } message: {
            Text(change.kind == "delete_local" ? L("同步时会先备份 {0}，再从本地目录删除。", change.path)
                                               : L("同步时会先备份 {0}，再从 Overleaf 删除。", change.path))
        }
    }
}

struct Comparison: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var model: SyncModel
    let change: Change
    @Environment(\.dismiss) private var dismiss

    private func header(local: Bool) -> some View {
        let size = local ? change.localSize : change.remoteSize
        let path = local ? URL(fileURLWithPath: model.folder).appendingPathComponent(change.path).path : change.remotePath
        return HStack(spacing: 8) {
            Text(local ? L("本地") : L("网页")).font(.headline)
            if let size {
                Text(size == 0 ? L("空文件") : ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if let path {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                    } label: { Label(L("在访达显示"), systemImage: "folder") }
                        .buttonStyle(.plain).font(.callout)
                        .help(local ? L("在访达显示本地文件") : L("在访达显示网页快照"))
                }
            } else {
                Text(L("已删除")).foregroundStyle(.secondary)
                Spacer()
            }
        }.padding(.horizontal, 10).frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private func cell(_ number: Int?, _ text: String?) -> some View {
        let content = text ?? ""
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(number.map(String.init) ?? "").font(.caption.monospacedDigit())
                .foregroundStyle(.secondary).frame(width: 43, alignment: .trailing)
            Text(verbatim: content.isEmpty ? " " : content)
                .font(.system(size: 13, design: .monospaced))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }.padding(.trailing, 8).frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var contents: some View {
        if let lines = change.diff, !lines.isEmpty {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(lines.indices, id: \.self) { i in
                        let row = lines[i]
                        if i > 0, let line = row.localLine, let prev = lines[i-1].localLine, line > prev + 1 {
                            Text("···").foregroundStyle(.secondary).padding(.vertical, 3)
                        }
                        HStack(alignment: .top, spacing: 0) {
                            cell(row.localLine, row.local)
                            cell(row.remoteLine, row.remote)
                        }
                        .padding(.vertical, 4)
                        .background(row.changed ? ink.opacity(0.065) : .clear)
                        if row.ending == true {
                            Text(L("换行符不同")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }.overlay { hairline.frame(width: 1).allowsHitTesting(false) }
        } else {
            Text(change.diff == nil ? L("无法预览此文件，请在访达中查看。") : L("空文件"))
                .foregroundStyle(.secondary)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text(verbatim: change.path).font(.headline).lineLimit(1).truncationMode(.middle).help(change.path)
                Spacer()
                if change.truncated == true {
                    Text(L("仅显示部分内容")).font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 0) { header(local: true); header(local: false) }
            contents.frame(maxWidth: .infinity, maxHeight: .infinity).ruled()
            Text(change.kind == "conflict"
                 ? L("要保留双方修改，请在本地合并并保存，再回到「同步」页点「刷新预览」或「预览改动」。")
                 : L("保留剩余版本会在另一端恢复文件。选择删除时，会先备份再删除。"))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(L("完成")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                VersionButton(model: model, change: change, version: "local") { dismiss() }
                VersionButton(model: model, change: change, version: "remote") { dismiss() }
            }.buttonStyle(PaperButton())
        }
        .padding(20).frame(width: 648, height: 460).background(paper).foregroundStyle(ink)
    }
}

struct ChangeRow: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var model: SyncModel
    let change: Change
    @Binding var comparison: Change?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: change.symbol).foregroundStyle(change.color).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: change.path).lineLimit(1).truncationMode(.middle).help(change.path)
                if change.needsChoice { Text(change.description).foregroundStyle(.secondary).font(.caption) }
            }
            Spacer(minLength: 2)
            if change.needsChoice {
                Button(L("查看差异")) { comparison = change }.disabled(model.busy)
                VersionButton(model: model, change: change, version: "local")
                VersionButton(model: model, change: change, version: "remote")
            } else {
                Text(change.description).foregroundStyle(.secondary).font(.callout)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .frame(height: change.needsChoice ? 52 : 42)
        .buttonStyle(PaperButton())
        .background(change.pending ? seal.opacity(0.04) : .clear)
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
        }.sheet(item: $comparison) { Comparison(model: model, change: $0) }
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
                            Image(systemName: up ? "arrow.up.right" : down ? "arrow.down.left" : record.symbol)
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
                            Text(record.time.formatted(date: Calendar.current.isDateInToday(record.time) ? .omitted : .numeric, time: .standard))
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

private struct BackupBrowser: View {
    @ObservedObject private var language = AppLanguage.shared
    @Environment(\.dismiss) private var dismiss
    let root: URL
    let projects: [URL]
    @State private var entries: [BackupEntry]?
    @State private var search = ""
    @State private var selected: URL?
    @State private var issue = ""
    @State private var saved: URL?

    private func save(_ entry: BackupEntry) {
        let panel = NSSavePanel()
        panel.title = L("另存备份副本")
        panel.message = L("请在同步目录外选择新文件名。已有文件不会被覆盖。")
        panel.nameFieldStringValue = entry.stamp.prefix(15) + "-" + entry.file.lastPathComponent
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        saved = nil
        do {
            try entry.saveCopy(to: destination, projects: projects, root: root)
            saved = destination
            issue = ""
        } catch {
            issue = "无法另存。请选择同步和备份目录外的新文件名，并检查读写权限。"
        }
    }

    private func list(_ rows: [BackupEntry]) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(rows) { entry in
                    Button {
                        selected = entry.id
                        saved = nil
                        issue = ""
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: selected == entry.id ? "checkmark.circle.fill" : "circle")
                            Text(verbatim: entry.path).lineLimit(1).truncationMode(.middle).help(entry.path)
                            Spacer(minLength: 8)
                            Text(L(entry.side)).foregroundStyle(.secondary)
                            Text(entry.timestamp).monospacedDigit()
                        }
                        .padding(10).contentShape(Rectangle())
                        .background(selected == entry.id ? ink.opacity(0.07) : .clear)
                    }.buttonStyle(.plain)
                    Divider()
                }
            }
        }
    }

    var body: some View {
        let filtered = (entries ?? []).filter { search.isEmpty || $0.path.localizedCaseInsensitiveContains(search) }
        let current = filtered.first { $0.id == selected }
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 16) {
                Text(L("查看备份")).paperTitle(22)
                Spacer()
                TextField(L("搜索文件名"), text: $search).frame(width: 240)
            }
            Text(L("将备份另存到同步目录外。要恢复原文件，请先暂停同步，再比对、替换本地文件并重新预览。"))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Group {
                if entries == nil { ProgressView().controlSize(.small) }
                else if entries?.isEmpty == true {
                    Text(issue.isEmpty ? L("还没有备份。覆盖或删除文件前，应用会先备份原文件。") : L(issue))
                        .foregroundStyle(.secondary)
                } else if filtered.isEmpty {
                    Text(L("试试更换关键词或筛选条件。")).foregroundStyle(.secondary)
                } else { list(filtered) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).ruled()
            if !issue.isEmpty && entries?.isEmpty != true { Text(L(issue)).foregroundStyle(seal) }
            if let saved {
                Button(L("副本已保存，点击在访达中查看。")) {
                    NSWorkspace.shared.activateFileViewerSelecting([saved])
                }.buttonStyle(.link)
            }
            HStack {
                Button(L("完成")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(L("在访达显示")) {
                    if let current { NSWorkspace.shared.activateFileViewerSelecting([current.file]) }
                }.disabled(current == nil)
                Button(L("另存副本…")) { if let current { save(current) } }
                    .buttonStyle(PaperButton(primary: true)).disabled(current == nil)
            }.buttonStyle(PaperButton())
        }
        .padding(20).frame(width: 648, height: 460).background(paper).foregroundStyle(ink)
        .task {
            do {
                let directory = root
                entries = try await Task.detached(priority: .userInitiated) { try BackupEntry.list(in: directory) }.value
            } catch {
                entries = []
                issue = "无法读取备份，请检查目录权限。"
            }
        }
    }
}

struct Project: View {
    @State private var showBackups = false
    @State private var showOmissions = false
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
                if let folder = model.backupFolder {
                    Button(L("查看备份")) { showBackups = true }
                        .sheet(isPresented: $showBackups) {
                            let projects = model.library?.projects ?? [model]
                            BackupBrowser(root: folder, projects: projects.compactMap(\.projectFolder))
                        }
                }
                Button(L("打开目录")) { model.openFolder() }.disabled(model.projectFolder == nil)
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
            if model.page == .preview {
                let skipped = model.scope.filter { !$0.selected }
                if !skipped.isEmpty {
                    Button { showOmissions = true } label: {
                        Label(L("另有 {0} 个文件不会同步", skipped.count), systemImage: "list.bullet")
                    }
                    .buttonStyle(.link)
                    .sheet(isPresented: $showOmissions) {
                        VStack(alignment: .leading, spacing: 16) {
                            Text(L("另有 {0} 个文件不会同步", skipped.count)).font(.title2)
                            Text(L("请在「文件」页检查可添加的附件和排除规则。缺少数据文件可能导致编译失败。"))
                                .fixedSize(horizontal: false, vertical: true)
                            List(skipped) { file in
                                HStack {
                                    Text(verbatim: file.path).textSelection(.enabled)
                                    Spacer()
                                    Text(L(file.reason)).foregroundStyle(.secondary)
                                }
                            }
                            HStack {
                                Spacer()
                                Button(L("返回预览")) { showOmissions = false }.keyboardShortcut(.cancelAction)
                            }
                        }.padding(24).frame(width: 540, height: 390)
                    }
                }
                if model.firstConnection && model.items.contains(where: { $0.path == "main.tex" && $0.pending }) {
                    Text(L("新建的空白项目也有 main.tex，网页版本可能只是模板。请对照内容后选择。"))
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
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
        Button(model.paused || model.blocked ? L("预览改动") : L("暂停并预览")) { model.refreshScope() }.disabled(model.busy)
        if !model.paused && !model.blocked {
            Button(L("立即同步")) {
                model.send(["cmd": "sync"])
            }.buttonStyle(PaperButton(primary: true)).keyboardShortcut("r", modifiers: .command).disabled(model.busy)
        }
    }
}

private struct ConnectionSettings: View {
    @ObservedObject var model: SyncModel
    @Environment(\.dismiss) private var dismiss
    @State private var delay: String
    @State private var interval: String
    @State private var resume: Bool
    @State private var confirmDisconnect = false

    init(model: SyncModel) {
        self.model = model
        _delay = State(initialValue: model.delay)
        _interval = State(initialValue: model.interval)
        _resume = State(initialValue: model.autoResume)
    }

    var body: some View {
        let valid = (2...120).contains(Int(delay) ?? 0) && (30...3600).contains(Int(interval) ?? 0)
        VStack(alignment: .leading, spacing: 18) {
            Text(L("连接设置")).paperTitle(24)
            Text(verbatim: model.address).textSelection(.enabled)
            Text(verbatim: model.folder).textSelection(.enabled).foregroundStyle(.secondary)
            Divider()
            timeField(L("保存后等待"), value: $delay, range: 2...120)
            timeField(L("检查网页间隔"), value: $interval, range: 30...3600)
            if !valid {
                Text(L("保存等待应为 2–120 秒，网页检查间隔应为 30–3600 秒。")).foregroundStyle(seal)
            }
            Toggle(L("打开应用时恢复同步"), isOn: $resume).disabled(!model.remember)
            Divider()
            HStack {
                Button(L("断开并修改连接…")) { confirmDisconnect = true }.disabled(model.busy)
                Spacer()
                Button(L("返回")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("保存设置")) {
                    model.autoResume = resume && model.remember
                    model.changeTiming(delay: delay, interval: interval)
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(!valid || model.busy)
            }
        }
        .padding(26).frame(width: 510).background(paper)
        .onChange(of: model.page) { if $0 == .setup { dismiss() } }
        .alert(L("断开当前连接？"), isPresented: $confirmDisconnect) {
            Button(L("取消"), role: .cancel) {}
            Button(L("断开连接"), role: .destructive) { dismiss(); model.disconnect() }
        } message: {
            Text(L("同步将停止。可以修改地址、目录或令牌，再预览并启动。文件和记录会保留。"))
        }
    }
}

struct MainWindow: View {
    @State private var showSettings = false
    @State private var confirmRisk = false
    @State private var confirmDemoReset = false
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var model: SyncModel

    private var footerHint: String {
        if model.page == .setup {
            if model.busy { return localizedMessage(model.progress) }
            if model.closing { return L("正在断开连接…") }
            if let reason = model.connectionIssue { return reason }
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
                if model.isDemo {
                    Button(L("重置示例")) { confirmDemoReset = true }.disabled(model.busy || model.closing)
                        .alert(L("重置示例？"), isPresented: $confirmDemoReset) {
                            Button(L("取消"), role: .cancel) {}
                            Button(L("重置示例")) { model.resetDemo() }
                        } message: {
                            Text(L("将新建一份离线示例。原示例目录和其中的修改会保留。"))
                        }
                } else if model.page != .setup {
                    Button(L("连接设置")) { showSettings = true }
                        .sheet(isPresented: $showSettings) { ConnectionSettings(model: model) }
                }
                if model.page == .setup && (model.busy || model.closing) {
                    ProgressView().controlSize(.small)
                }
                Text(footerHint).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(2).help(footerHint).layoutPriority(-1)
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
                    Button(L("取消预览")) { model.disconnect() }
                        .help(L("断开连接并返回设置，不会写入论文。")).disabled(model.busy)
                    Button(L("启动自动同步")) {
                        if model.needsRiskConfirmation { confirmRisk = true }
                        else { model.startConfirmed() }
                    }
                    .buttonStyle(PaperButton(primary: true))
                    .disabled(model.pending > 0 || model.busy)
                    .alert(L("确认开始双向同步？"), isPresented: $confirmRisk) {
                        Button(L("取消"), role: .cancel) {}
                        Button(L("启动自动同步")) { model.startConfirmed() }
                    } message: {
                        Text(L("Git 推送可能导致网页批注和修订丢失。LeafLink 备份无法恢复这些内容。"))
                    }
                case .active:
                    ActiveActions(model: model).fixedSize()
                }
            }
            .buttonStyle(PaperButton())
            .padding(.vertical, 16).padding(.horizontal, 36)
            .background(paper)
        }
        .frame(minWidth: 680, minHeight: 530)
        .toggleStyle(PaperCheckmark())
        .tint(accent)
    }
}
