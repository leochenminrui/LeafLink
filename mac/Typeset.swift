import AppKit
import SwiftUI
import CryptoKit
import PDFKit

// Shared by the file list and the offline typesetting option.
struct PaperCheckmark: ToggleStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 11) {
                Rectangle()
                    .strokeBorder(Color.primary.opacity(configuration.isOn ? 0.62 : 0.36), lineWidth: 0.8)
                    .frame(width: 14, height: 14)
                    .overlay {
                        if configuration.isOn {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .medium))
                        }
                    }
                configuration.label
            }
            .frame(minHeight: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.68)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.checkbox)
        }
    }
}

private struct TypesetButton: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(scheme == .dark ? Color.black : Color.white)
            .padding(.horizontal, 16).frame(minWidth: 82, minHeight: 30)
            .background(scheme == .dark ? Color(white: 0.89) : Color(white: 0.16))
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.32)
    }
}

private func typesetID(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
}

// A build gets a fresh directory. Interrupted or failed builds never replace the last PDF.
private final class TypesetJob {
    let process = Process()
    let temp: URL
    let stem: String
    let stream: URL
    var cancelled = false

    init(source: URL, compiler: URL, cache: URL, offline: Bool) throws {
        temp = cache.appendingPathComponent(UUID().uuidString, isDirectory: true)
        stem = source.deletingPathExtension().lastPathComponent
        stream = temp.appendingPathComponent("output.txt")
        let fm = FileManager.default
        process.executableURL = compiler
        process.currentDirectoryURL = source.deletingLastPathComponent()
        let name = "./" + source.lastPathComponent
        if compiler.lastPathComponent == "tectonic" {
            process.arguments = (offline ? ["--only-cached"] : []) + ["--untrusted", "--color", "never", "--keep-logs", "--outdir", temp.path, name]
        } else {
            process.arguments = ["-norc", "-pdf", "-no-shell-escape", "-interaction=nonstopmode",
                                 "-file-line-error", "-halt-on-error", "-outdir=" + temp.path, name]
        }
        if offline {
            // Tectonic may fetch its initial bundle index even with --only-cached.
            let sandbox = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            guard fm.isExecutableFile(atPath: sandbox.path) else {
                throw NSError(domain: "LeafLink.Typeset", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "本机缺少网络沙箱，为保持离线，未启动编译器。"
                ])
            }
            process.executableURL = sandbox
            process.arguments = ["-p", "(version 1) (allow default) (deny network*)", compiler.path]
                + (process.arguments ?? [])
        }
        var env = ProcessInfo.processInfo.environment.filter {
            ["HOME", "TMPDIR", "LANG", "USER", "LOGNAME", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY"].contains($0.key)
        }
        env["PATH"] = "/Library/TeX/texbin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["openin_any"] = "p"
        env["openout_any"] = "p"
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        try fm.createDirectory(at: temp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data().write(to: stream)
        let handle = try FileHandle(forWritingTo: stream)
        defer { try? handle.close() }
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
    }

    func wait(progress: @escaping @MainActor (String) -> Void,
              complete: @escaping @MainActor (Int32, String, Data?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            // Sample only the tail. Keep the full stream for the final log, even
            // when a compiler produces thousands of lines in a short burst.
            if let reader = try? FileHandle(forReadingFrom: stream) {
                defer { try? reader.close() }
                var seen: UInt64 = 0
                while process.isRunning {
                    if let size = try? reader.seekToEnd(), size != seen {
                        seen = size
                        try? reader.seek(toOffset: size > 8192 ? size - 8192 : 0)
                        if let bytes = try? reader.read(upToCount: 8192),
                           let last = String(decoding: bytes, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).last {
                            let line = String(last.suffix(512))
                            DispatchQueue.main.async { progress(line) }
                        }
                    }
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
            process.waitUntilExit()
            let code = process.terminationStatus
            let tex = temp.appendingPathComponent(stem + ".log")
            let log = [stream, tex].compactMap { file -> String? in
                guard let bytes = try? Data(contentsOf: file) else { return nil }
                return String(decoding: bytes, as: UTF8.self)
            }.joined(separator: "\n\n")
            let pdf = code == 0 ? try? Data(contentsOf: temp.appendingPathComponent(stem + ".pdf")) : nil
            try? FileManager.default.removeItem(at: temp)
            DispatchQueue.main.async { complete(code, log, pdf) }
        }
    }

    func cancel() {
        cancelled = true
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        if pid > 1 && getpgid(pid) == pid { kill(-pid, SIGTERM) }
        else { process.terminate() }
    }
}

@MainActor final class TypesetModel: ObservableObject {
    @Published private(set) var files: [String] = []
    @Published private(set) var selected = ""
    @Published private(set) var document: PDFDocument?
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published private(set) var error = ""
    @Published private(set) var log = ""
    @Published private(set) var latestLine = ""
    @Published var showLog = false
    @Published var compiler = ""
    @Published var offline = false
    private var root: URL?
    private var job: TypesetJob?
    private let defaults: UserDefaults
    private let cache: URL
    private var projectKey: String { typesetID(root?.path ?? "") }
    private var fileKey: String { "Typeset.root." + projectKey }
    private var output: URL { cache.appendingPathComponent(projectKey + "/" + typesetID(selected)) }
    var pdfURL: URL {
        let stem = (selected as NSString).lastPathComponent as NSString
        return output.appendingPathComponent(stem.deletingPathExtension + ".pdf")
    }
    let engines: [URL]
    private static let installed: [URL] = ["tectonic", "latexmk"].compactMap { tool in
        ["/opt/homebrew/bin/", "/usr/local/bin/", "/Library/TeX/texbin/", "/usr/bin/"]
            .map { URL(fileURLWithPath: $0 + tool) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    init(cache: URL? = nil, defaults: UserDefaults = .standard, engines: [URL]? = nil) {
        self.defaults = defaults
        self.engines = engines ?? Self.installed
        self.cache = cache ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LeafLink/Typeset")
        compiler = self.engines.first?.lastPathComponent ?? ""
    }

    func load(_ folder: String) {
        let current = folder.isEmpty ? nil : URL(fileURLWithPath: (folder as NSString).standardizingPath, isDirectory: true).resolvingSymlinksInPath()
        if current != root {
            cancel()
            job = nil
            busy = false
            root = current
            selected = ""
            files = []
            document = nil
            status = ""
            log = ""
            latestLine = ""
            error = ""
            showLog = false
        }
        guard !busy, let current else { return }
        let found = Self.findRoots(current)
        files = found
        let saved = defaults.string(forKey: fileKey) ?? ""
        let preferred = found.contains(saved) ? saved : found.first ?? ""
        if preferred != selected {
            select(preferred, remember: false)
        }
    }

    private static func findRoots(_ root: URL) -> [String] {
        let fields: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey]
        guard let walker = FileManager.default.enumerator(atPath: root.path) else { return [] }
        var files: [(String, Int)] = []
        for case let relative as String in walker {
            let url = root.appendingPathComponent(relative)
            guard let info = try? url.resourceValues(forKeys: Set(fields)) else { continue }
            if info.isSymbolicLink == true || url.lastPathComponent.hasPrefix(".") || (info.isDirectory == true &&
               ["out", "output", "build", "node_modules", "dist", "venv"].contains(url.lastPathComponent.lowercased())) {
                walker.skipDescendants()
                continue
            }
            guard info.isRegularFile == true, url.pathExtension.lowercased() == "tex" else { continue }
            var rank = relative.contains("/") ? 4 : 2
            if relative.lowercased() == "main.tex" { rank -= 1 }
            if let file = try? FileHandle(forReadingFrom: url) {
                defer { try? file.close() }
                if let bytes = try? file.read(upToCount: 65536),
                   String(decoding: bytes, as: UTF8.self).range(of: #"(?m)^\s*\\documentclass\b"#,
                                                               options: .regularExpression) != nil { rank -= 8 }
            }
            files.append((relative, rank))
        }
        return files.sorted { a, b in
            a.1 == b.1 ? a.0.localizedStandardCompare(b.0) == .orderedAscending : a.1 < b.1
        }.map { $0.0 }
    }

    func select(_ name: String, remember: Bool = true) {
        guard !busy, files.contains(name) || name.isEmpty else { return }
        selected = name
        if remember && !name.isEmpty { defaults.set(name, forKey: fileKey) }
        error = ""
        log = ""
        showLog = false
        document = nil
        status = ""
        guard !name.isEmpty, let bytes = try? Data(contentsOf: pdfURL),
              let saved = PDFDocument(data: bytes) else { return }
        document = saved
        let date = try? pdfURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        status = date.map { "上次生成 " + formatter.string(from: $0) } ?? ""
    }

    func build() {
        guard !busy, let root, !selected.isEmpty,
              let tool = engines.first(where: { $0.lastPathComponent == compiler }) else { return }
        let source = root.appendingPathComponent(selected)
        guard source.resolvingSymlinksInPath().path == source.path,
              (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            error = "主文件已移动，请刷新后重新选择。"
            return
        }
        error = ""
        showLog = false
        log = ""
        do {
            let offlineTectonic = offline && tool.lastPathComponent == "tectonic"
            let run = try TypesetJob(source: source, compiler: tool, cache: output, offline: offline)
            job = run
            busy = true
            status = "正在编译…"
            run.wait(progress: { [weak self] line in
                guard let self, self.job === run, !run.cancelled else { return }
                self.latestLine = line
            }) { [weak self] code, text, pdf in
                guard let self, self.job === run else { return }
                self.job = nil
                self.busy = false
                self.latestLine = ""
                self.log = text
                if run.cancelled {
                    self.status = "已取消"
                    return
                }
                guard code == 0, let pdf, let doc = PDFDocument(data: pdf), doc.pageCount > 0 else {
                    self.status = self.document == nil ? "编译失败" : "仍显示上次成功的 PDF"
                    self.error = Self.diagnose(text, offlineTectonic: offlineTectonic)
                    return
                }
                do {
                    try pdf.write(to: self.pdfURL, options: .atomic)
                    self.document = doc
                    self.status = "已生成 " + Date().formatted(.dateTime.locale(Locale(identifier: "en_GB")).hour().minute().second())
                } catch {
                    self.status = "保存失败"
                    self.error = error.localizedDescription
                }
            }
        } catch {
            self.status = "未启动"
            self.error = error.localizedDescription
        }
    }

    func cancel() { job?.cancel() }

    private static func diagnose(_ log: String, offlineTectonic: Bool) -> String {
        if log.contains("sandbox-exec:") {
            return "系统未能启用网络沙箱，已停止离线编译。"
        }
        let lines = log.split(whereSeparator: \.isNewline)
        // Tectonic also mentions its format file during successful initialization.
        // Prefer a source location over generic engine errors and cache hints.
        let source = lines.first(where: {
            $0.contains(".tex:") && !$0.hasPrefix("warning:") && !$0.hasPrefix("note:") &&
                $0.range(of: #"\.tex:\d+:"#, options: .regularExpression) != nil
        })
        if source == nil && offlineTectonic && (log.contains("bundle isn't cached") || lines.contains(where: {
            $0.contains("tectonic-format-latex.tex") &&
                $0.range(of: #"(?i)not found|can't find|could not open|failed to open|not cached"#,
                         options: .regularExpression) != nil
        })) {
            return "Tectonic 离线缓存不完整。请先在允许联网时准备所需的宏包。"
        }
        let candidate = source ?? lines.first { $0.hasPrefix("error:") || $0.hasPrefix("!") }
        guard let candidate else { return "未生成可预览的 PDF，请检查主文件及编译日志。" }
        return String(candidate.replacingOccurrences(of: "error: ", with: "").prefix(250))
    }

    // Keep diagnostics in their original language. Only the guidance comes from LeafLink.
    var displayedError: String {
        if error.localizedCaseInsensitiveContains("Undefined control sequence") {
            return L("找不到命令，请检查拼写和宏包。{0}", error)
        }
        if error.localizedCaseInsensitiveContains("Missing $") {
            return L("请检查数学公式的分隔符。{0}", error)
        }
        if error.localizedCaseInsensitiveContains("not found") {
            return L("请核对文件路径或宏包。{0}", error)
        }
        if error.localizedCaseInsensitiveContains("network") {
            return L("请检查网络和宏包缓存。{0}", error)
        }
        return localizedMessage(error)
    }
}

private struct TypesetCanvas: NSViewRepresentable {
    let document: PDFDocument
    let view: PDFView

    func makeNSView(context: Context) -> PDFView {
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .clear
        view.pageBreakMargins = NSEdgeInsets(top: 14, left: 24, bottom: 14, right: 24)
        view.pageShadowsEnabled = false
        view.displaysPageBreaks = true
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        guard view.document !== document else { return }
        let previous = view.currentPage.flatMap { view.document?.index(for: $0) } ?? 0
        view.document = document
        view.autoScales = true
        if previous > 0, previous < document.pageCount, let page = document.page(at: previous) {
            view.go(to: page)
        }
    }
}

@MainActor struct TypesetView: View {
    @ObservedObject private var language = AppLanguage.shared
    let folder: String
    @StateObject private var model = TypesetModel()
    @State private var preview = PDFView()

    private var line: some View { Color.primary.opacity(0.16).frame(height: 0.7) }

    private var tools: some View {
        HStack(spacing: 16) {
            Menu {
                Picker(L("主文件"), selection: Binding(get: { model.selected }, set: { model.select($0) })) {
                    ForEach(model.files, id: \.self) { Text(verbatim: $0).tag($0) }
                }.pickerStyle(.inline)
            } label: {
                HStack(spacing: 8) {
                    Text(verbatim: model.files.isEmpty ? L("未找到 .tex") : model.selected)
                        .font(.system(size: 13, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.system(size: 9)).foregroundStyle(Color.primary.opacity(0.67))
                }
                .frame(minHeight: 30, alignment: .leading)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .frame(minWidth: 100, maxWidth: 232, minHeight: 30, alignment: .leading)
            .overlay(alignment: .bottom) { line }
            .accessibilityLabel(L("主文件")).accessibilityValue(model.selected)
            .help(model.selected.isEmpty ? L("主文件") : model.selected)
            .disabled(model.busy || model.files.isEmpty)

            Button { model.load(folder) } label: {
                Image(systemName: "arrow.clockwise").frame(width: 24, height: 30).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .help(L("刷新主文件列表")).accessibilityLabel(L("刷新主文件列表")).disabled(model.busy)
            Spacer(minLength: 0)
            if model.engines.count > 1 {
                Picker(L("编译器"), selection: $model.compiler) {
                    ForEach(model.engines, id: \.path) { Text($0.lastPathComponent).tag($0.lastPathComponent) }
                }.labelsHidden().pickerStyle(.menu).buttonStyle(.borderless).fixedSize().disabled(model.busy)
            } else if !model.compiler.isEmpty {
                Text(model.compiler == "tectonic" ? "Tectonic" : model.compiler)
                    .font(.callout).foregroundStyle(Color.primary.opacity(0.67)).fixedSize()
            }
            if !model.engines.isEmpty {
                Toggle(L("仅离线"), isOn: $model.offline)
                    .toggleStyle(PaperCheckmark()).font(.callout).fixedSize().disabled(model.busy)
                    .help(L("禁止编译器及其子进程联网，仅使用本机宏包"))
            }
            if model.busy {
                ProgressView().controlSize(.small)
                Button(L("取消"), action: model.cancel).buttonStyle(TypesetButton())
            } else {
                Button(L("编译"), action: model.build)
                    .buttonStyle(TypesetButton())
                    .disabled(model.compiler.isEmpty || model.selected.isEmpty)
            }
        }.padding(.horizontal, 24).padding(.vertical, 14)
    }

    private var footer: some View {
        HStack(spacing: 16) {
            Text(localizedMessage(model.status)).lineLimit(1).help(localizedMessage(model.status))
                .monospacedDigit().foregroundStyle(Color.primary.opacity(0.67))
                .fixedSize(horizontal: model.busy, vertical: false)
            if model.busy && !model.latestLine.isEmpty {
                Text(verbatim: model.latestLine).font(.system(.caption, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle).help(model.latestLine)
            }
            Spacer(minLength: 0)
            if let doc = model.document, !model.showLog {
                Text(doc.pageCount == 1 ? L("1 页") : L("{0} 页", doc.pageCount))
                    .monospacedDigit().foregroundStyle(Color.primary.opacity(0.67)).fixedSize()
                HStack(spacing: 3) {
                    zoomButton("minus", L("缩小")) { preview.zoomOut(nil) }
                    zoomButton("arrow.up.left.and.arrow.down.right", L("适应窗口")) { preview.autoScales = true }
                    zoomButton("plus", L("放大")) { preview.zoomIn(nil) }
                }
                Button(L("在访达显示")) { NSWorkspace.shared.activateFileViewerSelecting([model.pdfURL]) }
                    .fixedSize()
            }
            if !model.log.isEmpty {
                Button(model.showLog ? L("返回预览") : L("编译日志")) { model.showLog.toggle() }.fixedSize()
                if model.showLog {
                    Button(L("复制完整日志")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.log, forType: .string)
                    }.fixedSize()
                }
            }
        }
        .buttonStyle(.plain).font(.callout)
        .padding(.horizontal, 24).frame(minHeight: 46)
    }

    private func zoomButton(_ image: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: image).font(.system(size: 12, weight: .regular))
                .frame(width: 27, height: 28).contentShape(Rectangle())
        }.help(title).accessibilityLabel(title)
    }

    var body: some View {
        VStack(spacing: 0) {
            tools
            line
            if !model.error.isEmpty {
                HStack(spacing: 12) {
                    Rectangle().fill(Color(red: 0.76, green: 0.26, blue: 0.18)).frame(width: 2, height: 20)
                    Text(verbatim: model.displayedError).lineLimit(3).lineSpacing(3).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !model.log.isEmpty && !model.showLog {
                        Button(L("查看日志")) { model.showLog = true }.buttonStyle(.plain).fixedSize()
                    }
                }.font(.callout).padding(.horizontal, 24).padding(.vertical, 12)
                line
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            line
            footer
        }
        .tint(.primary)
        .task(id: folder) {
            model.load(folder)
            // An initial sync may still be downloading main.tex when this view opens.
            guard !folder.isEmpty, !model.files.contains("main.tex") else { return }
            let main = URL(fileURLWithPath: folder).appendingPathComponent("main.tex")
            for delay in [1, 2, 4, 8] {
                do { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000) }
                catch { return }
                if FileManager.default.fileExists(atPath: main.path) {
                    model.load(folder)
                    return
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in model.cancel() }
    }

    @ViewBuilder private var content: some View {
        if model.showLog && !model.log.isEmpty {
            ScrollView {
                Text(verbatim: model.log).font(.system(.callout, design: .monospaced))
                    .lineSpacing(4).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(24)
            }
        } else if let doc = model.document {
            TypesetCanvas(document: doc, view: preview)
                .background(Color.primary.opacity(0.045))
        } else {
            VStack(spacing: 12) {
                Text(model.files.isEmpty ? L("没有可编译的主文件") : model.busy ? L("正在生成 PDF") : L("本地 PDF 预览"))
                    .font(.system(size: 21, weight: .regular, design: .serif))
                Text(message).font(.callout).foregroundStyle(Color.primary.opacity(0.67)).lineSpacing(5)
                    .multilineTextAlignment(.center).frame(maxWidth: 396)
                    .textSelection(.enabled)
            }.padding(20)
        }
    }

    private var message: String {
        if model.files.isEmpty { return L("将 .tex 文件放入项目目录，或等待首次同步完成后刷新列表。") }
        if model.engines.isEmpty { return L("未找到 Tectonic 或 latexmk。可在终端执行 brew install tectonic，再重新启动应用。") }
        if model.busy { return model.offline ? L("正在使用本机缓存的宏包。") : L("首次编译可能需要联网获取宏包。") }
        if !model.error.isEmpty { return L("请查看上方提示，修改文件并重新编译。") }
        return L("选择主文件，点击「编译」。首次使用可能需要下载宏包。\n请只编译可信的论文。PDF 和日志保存在本机，不会上传。")
    }
}
