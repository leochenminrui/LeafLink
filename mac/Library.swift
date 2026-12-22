import AppKit
import Combine
import ServiceManagement
import UserNotifications
import SwiftUI

enum WorkspaceTab: String, CaseIterable {
    case sync = "同步", files = "文件", typeset = "编译与 PDF"
}

private let welcomeKey = "LeafLink.completedWelcome"
private let libraryKey = "LeafLink.library.projectIDs"
private let selectionKey = "LeafLink.library.selectedID"

// The most urgent inactive project wins over running projects in the menu bar.
private enum ProjectIndicator: Int {
    case attention, retry, paused, preview, disconnected, connecting, running

    var icon: String {
        switch self {
        case .attention: return "exclamationmark.triangle"
        case .retry: return "clock.arrow.circlepath"
        case .paused: return "pause.circle"
        case .preview: return "doc.text.magnifyingglass"
        case .disconnected: return "bolt.slash"
        case .connecting: return "ellipsis.circle"
        case .running: return "arrow.triangle.2.circlepath"
        }
    }
}

private extension SyncModel {
    var indicator: ProjectIndicator {
        if !issue.isEmpty || blocked || pending > 0 { return .attention }
        if status == "retry" { return .retry }
        if paused { return .paused }
        if page == .preview { return .preview }
        if page == .setup { return busy ? .connecting : .disconnected }
        return status == "watching" ? .running : .disconnected
    }

    var indicatorTitle: String {
        switch indicator {
        case .attention: return L("需要处理")
        case .retry: return L("等待重试")
        case .paused: return L("已暂停")
        case .preview: return L("预览中，未同步")
        case .disconnected: return L("未连接")
        case .connecting: return L("正在连接")
        case .running: return stateTitle
        }
    }

    var isBlankDraft: Bool {
        !saved && !isDemo && folder.isEmpty && address.isEmpty && token.isEmpty && customName.isEmpty
            && !createCopy && downloadName.isEmpty && delay == "5" && interval == "90" && remember
    }
}

// Each project owns its own worker. Sidebar, menu bar and detail panes share these
// exact models; changing the selected project never stops an existing session.
@MainActor final class ProjectLibrary: ObservableObject {
    @Published private(set) var projects: [SyncModel]
    @Published private(set) var selectedID: UUID
    @Published var tab: WorkspaceTab = .sync
    @Published private(set) var showingWelcome: Bool
    @Published var showSidebar = true
    @Published var sidebarOverlay = false
    @Published private(set) var compact = false
    @Published var showGuide = false
    @Published private(set) var shuttingDown = false

    private var subscriptions: [UUID: AnyCancellable] = [:]
    private var pendingPause: Set<UUID> = []
    private var hasLaunched = false
    private var refreshQueued = false
    private var savedIDs: [String] = []
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let ids = defaults.stringArray(forKey: libraryKey) ?? []
        var seen = Set<UUID>()
        var loaded = [SyncModel]()
        for raw in ids {
            guard let id = UUID(uuidString: raw), seen.insert(id).inserted else { continue }
            let project = SyncModel(id: id)
            if project.saved { loaded.append(project) }
        }
        showingWelcome = loaded.isEmpty && !defaults.bool(forKey: welcomeKey)
        if loaded.isEmpty { loaded.append(SyncModel()) }
        else { defaults.set(true, forKey: welcomeKey) }
        let previous = defaults.string(forKey: selectionKey)
        projects = loaded
        selectedID = loaded.first(where: { $0.id.uuidString == previous })?.id ?? loaded[0].id
        savedIDs = ids
        for project in projects { observe(project) }
        persist()
    }

    var selected: SyncModel { projects.first { $0.id == selectedID } ?? projects[0] }
    var activeCount: Int { projects.filter { $0.indicator == .running }.count }
    var pausedCount: Int { projects.filter { $0.paused }.count }
    var canPause: Bool {
        projects.contains { $0.page == .active && !$0.paused && !$0.blocked }
    }
    var hasDrafts: Bool {
        projects.contains { !$0.saved && !$0.isDemo && !$0.isBlankDraft }
    }
    var statusIcon: String {
        projects.map(\.indicator).min { $0.rawValue < $1.rawValue }?.icon ?? ProjectIndicator.disconnected.icon
    }

    var activityLabel: String {
        let running = activeCount
        if projects.count == 1 && running == 0 { return selected.indicatorTitle }
        let stopped = projects.count - running
        if stopped > 0 { return L("{0} 个同步中 · {1} 个未同步", running, stopped) }
        return running == 1 ? L("1 个项目同步中") : L("{0} 个项目同步中", running)
    }

    // Distinguish address-only drafts without exposing any portion of their URL.
    func title(for project: SyncModel) -> String {
        guard !project.saved && !project.isDemo && projects.count > 1 else { return project.displayName }
        let drafts = projects.reversed().filter {
            !$0.isDemo && !$0.saved && $0.customName.isEmpty && ($0.folder.isEmpty || $0.createCopy)
        }
        if drafts.count > 1, let index = drafts.firstIndex(where: { $0.id == project.id }) {
            return L("新项目 {0}", index + 1)
        }
        return project.displayName
    }
    var isWriting: Bool { projects.contains { $0.busy && $0.page != .setup } }

    func restore() {
        guard !hasLaunched else { return }
        hasLaunched = true
        for model in projects where model.saved && !model.isDemo { model.resumeIfNeeded() }
    }

    private func observe(_ project: SyncModel) {
        project.library = self
        subscriptions[project.id] = project.objectWillChange.sink { [weak self] in
            guard let self, !self.refreshQueued else { return }
            self.refreshQueued = true
            // Wait for the new published values, and combine events from one sync.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.refreshQueued = false
                self.persist()
                self.drainPauses()
                self.objectWillChange.send()
            }
        }
    }

    // Show the sidebar name when possible. The worker still enforces locks
    // across processes and aliases, even if two connections race each other.
    func duplicateIssue(for draft: SyncModel, projectID: String) -> String? {
        let open = projects.filter { $0 !== draft && !$0.isDemo && $0.page != .setup }
        if let other = open.first(where: { $0.address == "https://www.overleaf.com/project/" + projectID }) {
            return "项目地址已由「\(other.displayName)」使用。请先断开该项目。"
        }
        let candidate = URL(fileURLWithPath: draft.selectedFolder, isDirectory: true).resolvingSymlinksInPath().pathComponents
        for other in open {
            guard let path = other.projectFolder?.resolvingSymlinksInPath().pathComponents else { continue }
            // A download may share a parent with another paper, but cannot be inside one.
            if candidate.starts(with: path) || (!draft.createCopy && path.starts(with: candidate)) {
                return "目录与「\(other.displayName)」重叠。请选择独立目录，或先断开该项目。"
            }
        }
        return nil
    }

    private func persist() {
        // The model stores its own verified settings. Never serialize a draft,
        // a demo path, or anything from an authentication field here.
        let ids = projects.filter { $0.saved && !$0.isDemo }.map { $0.id.uuidString }
        if ids != savedIDs {
            defaults.set(ids, forKey: libraryKey)
            savedIDs = ids
        }
        if ids.isEmpty { defaults.removeObject(forKey: selectionKey) }
        let preferred = selectedID.uuidString
        if ids.contains(preferred), defaults.string(forKey: selectionKey) != preferred {
            defaults.set(preferred, forKey: selectionKey)
        }
    }

    func updateWidth(_ width: CGFloat) {
        let narrow = width < 1009
        guard narrow != compact else { return }
        sidebarOverlay = false
        compact = narrow
    }

    func toggleSidebar() {
        if compact { sidebarOverlay.toggle() } else { showSidebar.toggle() }
    }

    func select(_ project: SyncModel) {
        guard projects.contains(where: { $0.id == project.id }) else { return }
        if showingWelcome {
            showingWelcome = false
            defaults.set(true, forKey: welcomeKey)
        }
        sidebarOverlay = false
        selectedID = project.id
        tab = .sync
        persist()
    }

    func step(_ delta: Int) {
        let current = projects.firstIndex { $0.id == selectedID } ?? 0
        select(projects[(current + delta + projects.count) % projects.count])
    }

    func add() {
        if let blank = projects.first(where: {
            $0.isBlankDraft && !$0.busy && $0.page == .setup
        }) {
            select(blank)
            return
        }
        let model = SyncModel()
        observe(model)
        projects.insert(model, at: 0)
        select(model)
    }

    func demo() {
        if let existing = projects.first(where: { $0.isDemo }) {
            select(existing)
            if existing.page == .setup && existing.canPreview { existing.startDemo() }
            return
        }
        if showingWelcome && selected.isBlankDraft {
            selected.startDemo()
            select(selected)
            return
        }
        let sample = SyncModel()
        sample.startDemo()
        observe(sample)
        projects.append(sample)
        select(sample)
    }

    func remove(_ project: SyncModel) {
        guard !project.busy, let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        subscriptions.removeValue(forKey: project.id)
        pendingPause.remove(project.id)
        if projects.count == 1 {
            let blank = SyncModel()
            observe(blank)
            projects.append(blank)
        }
        projects.remove(at: index)
        if selectedID == project.id { select(projects[min(index, projects.count - 1)]) }
        project.forget()
        persist()
    }

    func pauseAll() {
        pendingPause.formUnion(projects.filter {
            ($0.page == .active || ($0.busy && $0.page == .preview)) && !$0.blocked && !$0.paused
        }.map(\.id))
        drainPauses()
    }

    private func drainPauses() {
        for model in projects where pendingPause.contains(model.id) && !model.busy {
            pendingPause.remove(model.id)
            if model.page == .active && !model.blocked && !model.paused {
                model.send(["cmd": "pause"])
            }
        }
    }

    func resumeAll() {
        pendingPause.removeAll()
        for model in projects where model.page == .active && model.paused && !model.busy {
            model.send(["cmd": "start"])
        }
    }

    func finishThenQuit() {
        shuttingDown = true
        Task { @MainActor in
            // Stop each worker when idle without marking it as manually paused.
            while self.isWriting {
                for model in self.projects where model.page == .active && !model.busy {
                    model.reset()
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }

    func disconnectAll() {
        persist()
        for model in projects { model.reset() }
    }
}

private struct ProjectRow: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var model: SyncModel
    let selected: Bool
    let select: () -> Void
    @State private var rename = false
    @State private var name = ""
    @State private var remove = false
    @State private var hovered = false
    @EnvironmentObject private var library: ProjectLibrary

    private var needsAttention: Bool {
        model.indicator == .attention || model.indicator == .retry
    }

    private var detail: String {
        let folder = model.folder.isEmpty ? model.displayName : model.folder
        if let date = model.lastSuccess {
            let style = Date.FormatStyle(date: .abbreviated, time: .shortened).locale(language.selection.locale)
            return folder + "\n" + L("上次同步 {0}", date.formatted(style))
        }
        return folder
    }

    @ViewBuilder private var options: some View {
        Button(L("重命名…")) {
            name = library.title(for: model)
            rename = true
        }
        if model.page == .active && !model.blocked {
            Button(model.paused ? L("恢复同步") : L("暂停同步")) {
                model.send(["cmd": model.paused ? "start" : "pause"])
            }.disabled(model.busy)
        }
        if model.projectFolder != nil {
            Button(L("在访达中打开")) { model.openFolder() }
        }
        Divider()
        Button(L("从列表移除…"), role: .destructive) { remove = true }.disabled(model.busy)
    }

    var body: some View {
        HStack(spacing: 2) {
            Button(action: select) {
                HStack(spacing: 12) {
                    Image(systemName: model.indicator.icon)
                        .font(.system(size: 17, weight: .light))
                        .foregroundStyle(needsAttention ? seal : ink.opacity(selected ? 0.92 : 0.66))
                        .frame(width: 18)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: library.title(for: model))
                            .font(.system(size: 14, weight: selected ? .medium : .regular))
                            .lineLimit(1).truncationMode(.middle)
                        HStack(spacing: 8) {
                            if model.isDemo && !needsAttention {
                                Text(L("演示")).fixedSize()
                                Rectangle().fill(hairline).frame(width: 1, height: 10)
                            }
                            Text(model.indicatorTitle)
                                .foregroundStyle(needsAttention ? seal : ink.opacity(0.65))
                                .lineLimit(1)
                        }
                        .font(.system(size: 11.5))
                        .foregroundStyle(ink.opacity(0.65))
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 12).frame(minHeight: 64)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(detail)
            Menu { options } label: {
                Image(systemName: "ellipsis")
            }
            .menuIndicator(.hidden).menuStyle(.borderlessButton)
            .frame(width: 28, height: 34).padding(.trailing, 6)
            .opacity(selected || hovered ? 1 : 0.62)
            .help(L("管理项目")).accessibilityLabel(L("管理项目"))
        }
        .background(ink.opacity(selected ? 0.052 : hovered ? 0.032 : 0))
        .overlay(alignment: .leading) {
            if selected {
                Rectangle().fill(seal).frame(width: 2, height: 22).allowsHitTesting(false)
            }
        }
        .onHover { hovered = $0 }
        .contextMenu { options }
        .alert(L("重命名项目"), isPresented: $rename) {
            TextField(L("项目名称"), text: $name)
            Button(L("取消"), role: .cancel) {}
            Button(L("保存")) { model.customName = name.trimmingCharacters(in: .whitespacesAndNewlines) }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text(L("只更改 LeafLink 中显示的名称。"))
        }
        .alert(L("从列表移除“{0}”？", library.title(for: model)), isPresented: $remove) {
            Button(L("取消"), role: .cancel) {}
            Button(L("移除"), role: .destructive) { library.remove(model) }
        } message: {
            Text(L("将停止此项目的同步并移除连接设置。本地文件和 Overleaf 上的项目都会保留。"))
        }
    }
}

private struct LibrarySidebar: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var library: ProjectLibrary
    @State private var search = ""
    @State private var addingHovered = false

    private var matches: [SyncModel] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? library.projects : library.projects.filter {
            $0.displayName.localizedCaseInsensitiveContains(term) || $0.folder.localizedCaseInsensitiveContains(term)
        }
    }

    private var addProject: some View {
        Button {
            search = ""
            library.add()
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "plus").font(.system(size: 14, weight: .light))
                Text(L("添加项目")).font(.system(size: 13))
                Spacer(minLength: 4)
                Text("⌘N").font(.system(size: 11)).foregroundStyle(ink.opacity(0.56))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 13).frame(height: 41)
            .background(ink.opacity(addingHovered ? 0.045 : 0))
            .overlay { Rectangle().strokeBorder(addingHovered ? ink.opacity(0.42) : ink.opacity(0.24), lineWidth: 0.75) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { addingHovered = $0 }
        .help(L("添加项目") + "  ⌘N")
    }

    private func shortcut(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 16, weight: .light)).frame(width: 18)
                Text(title)
            }
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 38, height: 38)
                    .accessibilityHidden(true)
                Text("LeafLink").font(.custom("Baskerville", size: 26)).tracking(0.25)
            }
            .padding(.horizontal, 20).padding(.vertical, 25)

            addProject.padding(.horizontal, 22)
            if library.projects.count > 5 || !search.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(ink.opacity(0.58))
                    TextField(L("搜索项目"), text: $search).textFieldStyle(.plain)
                }
                .frame(height: 34)
                .overlay(alignment: .bottom) { Rectangle().fill(hairline).frame(height: 0.75) }
                .padding(.horizontal, 22).padding(.top, 12)
            }
            HStack {
                Text(L("我的项目")).tracking(0.65)
                Spacer()
                Text("\(library.projects.count)").monospacedDigit()
            }.font(.system(size: 11.5)).foregroundStyle(ink.opacity(0.64)).padding(.horizontal, 24)
                .padding(.top, 29).padding(.bottom, 12)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(matches) { project in
                            ProjectRow(model: project, selected: project.id == library.selectedID) {
                                library.select(project)
                            }.id(project.id)
                        }
                        if matches.isEmpty {
                            Text(L("没有匹配的项目")).font(.callout).foregroundStyle(.secondary).padding()
                        }
                    }.padding(.horizontal, 12)
                }
                .onChange(of: library.selectedID) { id in
                    search = ""
                    DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                shortcut(L("示例项目"), icon: "play.rectangle") { search = ""; library.demo() }
                shortcut(L("快速入门"), icon: "questionmark.circle") { library.showGuide = true }
            }
            .foregroundStyle(ink.opacity(0.82))
            .padding(.horizontal, 24).padding(.vertical, 16)
            Rectangle().fill(hairline).frame(height: 0.75).padding(.horizontal, 22)
            HStack(spacing: 10) {
                Image(systemName: library.statusIcon).font(.system(size: 14))
                Text(library.activityLabel)
                    .font(.callout).foregroundStyle(ink.opacity(0.69)).lineLimit(1)
                Spacer(minLength: 2)
                if library.canPause {
                    Button { library.pauseAll() } label: {
                        Image(systemName: "pause.circle").frame(width: 32, height: 34).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(L("全部暂停")).accessibilityLabel(L("全部暂停"))
                } else if library.pausedCount > 0 {
                    Button { library.resumeAll() } label: {
                        Image(systemName: "play.circle").frame(width: 32, height: 34).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(L("恢复已暂停的项目")).accessibilityLabel(L("恢复已暂停的项目"))
                }
            }
            .font(.system(size: 18, weight: .light))
            .padding(.leading, 25).padding(.trailing, 17).frame(height: 58)
        }
        .frame(width: 248)
        .foregroundStyle(ink)
        .background(sidebarPaper)
        .environmentObject(library)
    }
}

private struct WorkspaceBar: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var library: ProjectLibrary
    @ObservedObject var model: SyncModel
    @State private var launchError = ""
    @State private var hoveredTab: WorkspaceTab?

    private var hasFolder: Bool { model.projectFolder != nil }

    private func openEditor() {
        guard let folder = model.existingFolder else {
            launchError = L("无法打开项目，请确认所选文件夹仍然存在。")
            return
        }
        let workspace = NSWorkspace.shared
        guard let editor = ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"]
            .compactMap({ workspace.urlForApplication(withBundleIdentifier: $0) }).first else {
            launchError = L("未找到 VS Code。可以在访达中打开项目，再使用其他编辑器。")
            return
        }
        workspace.open([folder], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if error != nil {
                DispatchQueue.main.async { launchError = L("无法打开项目，请确认所选文件夹仍然存在。") }
            }
        }
    }

    private var tabs: some View {
        HStack(spacing: 4) {
            ForEach(Array(WorkspaceTab.allCases.enumerated()), id: \.element) { index, tab in
                let selected = library.tab == tab
                Button {
                    library.tab = tab
                } label: {
                    Text(L(tab.rawValue))
                        .font(.system(size: 14)).tracking(0.35)
                        .foregroundStyle(ink.opacity(selected || hoveredTab == tab ? 1 : 0.62))
                        .frame(height: 60)
                        .overlay(alignment: .bottom) {
                            if selected { Rectangle().fill(ink).frame(height: 1.5) }
                        }
                        .padding(.horizontal, 17)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { hoveredTab = tab }
                    else if hoveredTab == tab { hoveredTab = nil }
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(L(tab.rawValue) + "  ⌘\(index + 1)")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("工作区"))
    }

    private var selection: some View {
        HStack(spacing: 8) {
            Button {
                library.toggleSidebar()
            } label: {
                Image(systemName: "sidebar.left").font(.system(size: 16, weight: .light))
                    .frame(width: 34, height: 36).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("切换项目侧栏")).help(L("切换项目侧栏") + "  ⌘⌃S")
            if library.compact || !library.showSidebar || library.tab != .sync {
                Text(verbatim: library.title(for: model)).lineLimit(1).truncationMode(.middle)
                    .help(library.title(for: model))
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 11) {
            if model.page == .setup || library.tab != .sync {
                Button {
                    model.openFolder()
                } label: {
                    Image(systemName: "folder").font(.system(size: 16, weight: .light))
                        .frame(width: 32, height: 36).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(!hasFolder)
                .accessibilityLabel(L("在访达打开")).help(L("在访达中打开项目"))
            }
            Button(action: openEditor) {
                Label("VS Code", systemImage: "chevron.left.forwardslash.chevron.right")
                    .frame(height: 36).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(!hasFolder).fixedSize().help(L("在 VS Code 打开这个项目"))
            Rectangle().fill(hairline).frame(width: 1, height: 16).padding(.leading, 5)
            LanguagePicker()
                .labelStyle(.iconOnly)
                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                .controlSize(.large).font(.system(size: 17)).foregroundStyle(ink)
                .frame(width: 34, height: 36).help(L("切换语言")).accessibilityLabel(L("切换语言"))
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            selection.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            tabs
            actions.frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 20).frame(height: 60)
        .foregroundStyle(ink.opacity(0.85))
        .background(paper)
        .alert(L("打开编辑器"), isPresented: Binding(get: { !launchError.isEmpty }, set: { _ in launchError = "" })) {
            Button(L("好")) { launchError = "" }
        } message: { Text(launchError) }
    }
}

// Keep visited PDF canvases and file exclusions alive when switching workspaces.
private struct ProjectPanes: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var model: SyncModel
    let page: WorkspaceTab?
    @State private var openedPDF = false
    @State private var openedFiles = false

    private func emptyFolder() -> some View {
        VStack(spacing: 13) {
            Image(systemName: "doc.richtext").font(.system(size: 34, weight: .thin)).foregroundStyle(ink)
            Text(L("编译本地 LaTeX 项目")).paperTitle(23)
            Text(L("选择一个含有 .tex 文件的文件夹即可开始，无需连接 Overleaf。"))
                .foregroundStyle(.secondary)
            Button(L("选择文件夹…")) { model.createCopy = false; model.chooseFolder() }
                .buttonStyle(PaperButton(primary: true)).padding(.top, 10)
                .disabled(model.busy || model.closing)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var body: some View {
        ZStack {
            if page == .sync { MainWindow(model: model) }
            if openedFiles || page == .files {
                FileScopeView(model: model)
                    .padding(.horizontal, 24).padding(.vertical, 20)
                    .onAppear { openedFiles = true }
                    .mounted(page == .files)
            }
            if (openedPDF || page == .typeset) && model.projectFolder != nil && !startingDemo {
                TypesetView(folder: model.folder)
                    .onAppear { openedPDF = true }
                    .mounted(page == .typeset)
            }
            if page == .typeset {
                if startingDemo {
                    ProgressView(L("正在准备示例论文…"))
                } else if model.projectFolder == nil {
                    emptyFolder()
                }
            }
        }
    }

    private var startingDemo: Bool {
        model.isDemo && model.busy && model.lastSuccess == nil && !openedPDF
    }
}

private extension View {
    func mounted(_ isVisible: Bool) -> some View {
        opacity(isVisible ? 1 : 0)
            .allowsHitTesting(isVisible)
            .accessibilityHidden(!isVisible)
            .disabled(!isVisible)
    }
}

private struct QuickGuide: View {
    @ObservedObject private var language = AppLanguage.shared
    @Environment(\.dismiss) private var dismiss
    let openDemo: () -> Void

    private func step(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.system(size: 18, weight: .light)).foregroundStyle(ink)
                .frame(width: 26, height: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.system(size: 14, weight: .medium))
                Text(text).font(.callout).lineSpacing(3)
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(L("快速入门")).paperTitle(26)
            step("folder.badge.plus", L("添加一篇论文"),
                 L("选择论文根目录并粘贴 Overleaf 项目的编辑页地址。从网页下载时，只需选择保存位置，应用会新建文件夹。"))
            step("key", L("连接 Overleaf"),
                 L("在项目左侧的 Integrations → Git 确认有 Git 权限。首次连接请填写 Git 令牌，可选存入 Mac 钥匙串或仅本次使用。"))
            step("arrow.triangle.2.circlepath", L("核对要同步的文件"),
                 L("先预览差异，在「文件」中选择同步范围，再从「同步」页启动。切换项目和关闭窗口后，后台同步会继续。"))
            step("doc.richtext", L("本地编译"),
                 L("选择文件夹后就能使用「编译与 PDF」。在主文件列表中选中入口文件，点击「编译」。"))
            Rectangle().fill(hairline).frame(height: 0.65)
            HStack {
                Link(L("获取 Git 令牌"), destination: URL(string: "https://www.overleaf.com/user/settings")!)
                Spacer()
                Button(L("查看示例")) { dismiss(); openDemo() }
                Button(L("完成")) { dismiss() }.buttonStyle(PaperButton(primary: true)).keyboardShortcut(.defaultAction)
            }
            .buttonStyle(PaperButton())
        }.padding(30).frame(width: 544).background(paper)
    }
}

private struct Welcome: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var library: ProjectLibrary

    var body: some View {
        VStack(spacing: 22) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 98, height: 98)
                .accessibilityHidden(true)
            Text("LeafLink").font(.custom("Baskerville", size: 42))
            Text(L("在 Mac 与 Overleaf 之间双向同步 LaTeX 论文。"))
                .font(.system(size: 15))
            HStack(spacing: 12) {
                Button(L("连接我的论文")) { library.add() }
                    .buttonStyle(PaperButton(primary: true)).keyboardShortcut(.defaultAction)
                Button(L("先看示例")) { library.demo() }.buttonStyle(PaperButton())
            }
            .padding(.top, 12)
            Text(L("示例只在本机运行，无需 Overleaf 账号。"))
                .foregroundStyle(.secondary).font(.callout)
        }
        .foregroundStyle(ink)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            LanguagePicker().menuStyle(.borderlessButton).fixedSize().padding(26)
        }
    }
}

struct LibraryWindow: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var library: ProjectLibrary
    @State private var showLanguageHint = false

    private var workspace: some View {
        HStack(spacing: 0) {
            if !library.compact && library.showSidebar {
                LibrarySidebar(library: library)
                Rectangle().fill(hairline).frame(width: 0.65)
            }
            VStack(spacing: 0) {
                WorkspaceBar(library: library, model: library.selected)
                Rectangle().fill(hairline).frame(height: 0.65)
                ZStack {
                    ForEach(library.projects) { model in
                        ProjectPanes(model: model, page: library.selectedID == model.id ? library.tab : nil)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .disabled(library.sidebarOverlay)
        .overlay(alignment: .leading) {
            if library.compact && library.sidebarOverlay {
                ZStack(alignment: .leading) {
                    Button { library.sidebarOverlay = false } label: {
                        Color.black.opacity(0.15).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).keyboardShortcut(.cancelAction)
                    .accessibilityLabel(L("收起项目侧栏"))
                    LibrarySidebar(library: library)
                }
            }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            Group {
                if library.showingWelcome { Welcome(library: library) }
                else { workspace }
            }
            .onAppear { library.updateWidth(geometry.size.width) }
            .onChange(of: geometry.size.width) { library.updateWidth($0) }
        }
        .frame(minWidth: 680, minHeight: 594)
        .background(paper)
        .tint(accent)
        .onChange(of: language.selection) { _ in showLanguageHint = true }
        .overlay(alignment: .top) {
            if showLanguageHint {
                Text(menuLanguageHint)
                    .padding(12).background(sidebarPaper)
                    .overlay { Rectangle().strokeBorder(hairline, lineWidth: 1) }
                    .padding(.top, 62).allowsHitTesting(false)
                    .task(id: language.selection) {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        if !Task.isCancelled { showLanguageHint = false }
                    }
            }
        }
        .sheet(isPresented: $library.showGuide) {
            QuickGuide { library.demo() }
        }
        .onChange(of: library.tab) { _ in library.sidebarOverlay = false }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LeafLink.previewReady"))) { note in
            if let id = note.object as? UUID, library.selectedID == id { library.tab = .sync }
        }
        .disabled(library.shuttingDown)
        .overlay {
            if library.shuttingDown {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text(L("正在等待这轮同步完成，随后将退出。"))
                }
                .padding(22).background(paper)
                .overlay { Rectangle().strokeBorder(hairline, lineWidth: 1) }
            }
        }
    }
}

@MainActor final class Delegate: NSObject, NSApplicationDelegate {
    weak var library: ProjectLibrary?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let library else { return .terminateNow }
        if library.shuttingDown { return .terminateLater }
        if library.hasDrafts {
            let alert = NSAlert()
            alert.messageText = L("有尚未连接的项目")
            alert.informativeText = L("未通过预览的项目设置只保留到本次退出。退出不会删除论文文件。")
            alert.addButton(withTitle: L("继续编辑"))
            alert.addButton(withTitle: L("放弃设置并退出"))
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        guard library.isWriting else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = L("有项目正在同步")
        alert.informativeText = L("等待本轮同步完成后再退出，可以避免中断文件传输。")
        alert.addButton(withTitle: L("完成后退出"))
        alert.addButton(withTitle: L("取消"))
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        library.finishThenQuit()
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) { library?.disconnectAll() }
}

private struct Preferences: View {
    @ObservedObject private var language = AppLanguage.shared
    @AppStorage("LeafLink.notifyStops") private var notifyStops = false
    @State private var loginStatus: SMAppService.Status = .notRegistered
    @State private var loginError = ""
    @State private var waiting = false
    @State private var notificationDenied = false

    private var bundled: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    private func refresh() {
        guard bundled else { return }
        loginStatus = SMAppService.mainApp.status
        if notifyStops {
            Task {
                let settings = await UNUserNotificationCenter.current().notificationSettings()
                if settings.authorizationStatus != .authorized && !waiting && notifyStops {
                    notifyStops = false
                    notificationDenied = true
                }
            }
        }
    }

    private func changeLogin(_ enabled: Bool) {
        guard bundled else { return }
        loginError = ""
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            loginError = error.localizedDescription
        }
        loginStatus = SMAppService.mainApp.status
    }

    private func changeNotifications(_ enabled: Bool) {
        guard bundled && !waiting else { return }
        notificationDenied = false
        guard enabled else { notifyStops = false; return }
        waiting = true
        Task {
            let center = UNUserNotificationCenter.current()
            let granted = try? await center.requestAuthorization(options: [.alert, .sound])
            notifyStops = granted == true
            notificationDenied = !notifyStops
            waiting = false
        }
    }

    var body: some View {
        Form {
            Section {
                Picker(L("应用语言"), selection: $language.selection) {
                    ForEach(Language.allCases, id: \.self) { option in Text(option.name).tag(option) }
                }
                .id(language.selection)
                Text(L("部分 macOS 菜单将在重新打开 LeafLink 后更新。"))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section {
                Toggle(L("登录时打开 LeafLink"), isOn: Binding(get: {
                    loginStatus == .enabled || loginStatus == .requiresApproval
                }, set: changeLogin)).disabled(!bundled)
                if loginStatus == .requiresApproval {
                    Button(L("在系统设置中允许登录项")) { SMAppService.openSystemSettingsLoginItems() }
                } else if !loginError.isEmpty {
                    Text(loginError).foregroundStyle(seal)
                }
                Toggle(L("同步意外停止时通知"), isOn: Binding(get: { notifyStops }, set: changeNotifications))
                    .disabled(waiting || !bundled)
                if notificationDenied {
                    Text(L("通知未开启。请在系统设置的「通知」中允许 LeafLink 发送通知。"))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped).frame(width: 452).fixedSize(horizontal: false, vertical: true)
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }
}

@MainActor private func showAbout() {
    let credits = NSMutableAttributedString(string: L("独立开发的开源应用，与 Overleaf 无隶属关系。") + "\n\n")
    let home = "https://github.com/leochenminrui/LeafLink"
    credits.append(NSAttributedString(string: L("项目主页"), attributes: [.link: URL(string: home)!]))
    credits.append(NSAttributedString(string: "   ·   "))
    credits.append(NSAttributedString(string: "GPL-3.0-only", attributes: [.link: URL(string: home + "/blob/main/LICENSE")!]))
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    credits.addAttributes([.paragraphStyle: paragraph, .font: NSFont.systemFont(ofSize: 12),
                           .foregroundColor: NSColor.labelColor], range: NSRange(location: 0, length: credits.length))
    NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
}

private struct LibraryMenu: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var library: ProjectLibrary
    @Environment(\.openWindow) private var openWindow

    private func present() {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "main")
    }

    var body: some View {
        Text("LeafLink · " + library.activityLabel)
        ForEach(library.showingWelcome ? [] : library.projects) { model in
            Button {
                library.select(model)
                present()
            } label: {
                Label("\(library.title(for: model)) · \(model.indicatorTitle)", systemImage: model.indicator.icon)
            }
        }
        Divider()
        Button(L("全部暂停")) { library.pauseAll() }.disabled(!library.canPause)
        Button(L("恢复已暂停的项目")) { library.resumeAll() }.disabled(library.pausedCount == 0)
        Divider()
        Button(L("添加项目…")) { library.add(); present() }
        Button(L("显示主窗口")) { present() }
        LanguagePicker()
        #if compiler(>=5.9)
        if #available(macOS 14.0, *) { SettingsLink { Text(L("设置…")) } }
        #endif
        Button(L("退出 LeafLink")) { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

private struct LibraryCommands: Commands {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var library: ProjectLibrary
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button(L("关于 LeafLink")) { showAbout() }
        }
        CommandGroup(replacing: .newItem) {
            Button(L("添加项目…")) {
                library.add()
                openWindow(id: "main")
            }.keyboardShortcut("n")
        }
        CommandMenu(L("项目")) {
            Group {
                Button(L("同步")) { library.tab = .sync }.keyboardShortcut("1")
                Button(L("文件")) { library.tab = .files }.keyboardShortcut("2")
                Button(L("编译与 PDF")) { library.tab = .typeset }.keyboardShortcut("3")
                Divider()
                Button(L("上一个项目")) { library.step(-1) }.keyboardShortcut("[", modifiers: [.command, .shift])
                Button(L("下一个项目")) { library.step(1) }.keyboardShortcut("]", modifiers: [.command, .shift])
                Button(L("切换项目侧栏")) { library.toggleSidebar() }.keyboardShortcut("s", modifiers: [.control, .command])
            }.disabled(library.showingWelcome)
        }
        CommandGroup(replacing: .help) {
            Button(L("快速入门")) {
                openWindow(id: "main")
                library.showGuide = true
            }
        }
    }
}

@main
struct LeafLink: App {
    @ObservedObject private var language = AppLanguage.shared
    @NSApplicationDelegateAdaptor(Delegate.self) private var delegate
    @StateObject private var library = ProjectLibrary()

    init() { signal(SIGPIPE, SIG_IGN) }

    var body: some Scene {
        Window("LeafLink", id: "main") {
            LibraryWindow(library: library)
                .onAppear {
                    delegate.library = library
                    library.restore()
                }
        }
        .defaultSize(width: 1120, height: 750)
        .windowResizability(.contentMinSize)
        .commands { LibraryCommands(library: library) }

        // Settings supplies the standard application menu item and ⌘, on macOS 13+.
        Settings { Preferences() }

        MenuBarExtra {
            LibraryMenu(library: library)
        } label: {
            Image(systemName: library.statusIcon)
                .accessibilityLabel("LeafLink " + library.activityLabel)
        }
    }
}
