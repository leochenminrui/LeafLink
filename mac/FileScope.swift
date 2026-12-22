import SwiftUI
import Darwin

private enum ScopeFilter: String, CaseIterable {
    case all = "全部", included = "已纳入", optional = "可添加", excluded = "已排除", ignored = "已忽略"
}

private struct ScopeFile: Identifiable {
    let entry: ScopeEntry
    let category: ScopeFilter
    let reason: String
    let editable: Bool
    let changed: Bool
    var id: String { entry.path }
    var selected: Bool { category == .included }

    func matches(_ search: String) -> Bool {
        search.isEmpty || id.localizedCaseInsensitiveContains(search)
            || reason.localizedCaseInsensitiveContains(search)
            || L(entry.source).localizedCaseInsensitiveContains(search)
    }
}

@MainActor
struct FileScopeView: View {
    @ObservedObject private var language = AppLanguage.shared
    @ObservedObject var model: SyncModel
    @State private var filter = ScopeFilter.all
    @State private var search = ""
    @State private var changes: [String: Bool] = [:]
    @State private var editedPatterns: [String]?
    @State private var showRules = false
    @State private var applying = false

    private var patterns: [String] { editedPatterns ?? model.patterns }
    private var dirty: Bool { !changes.isEmpty || patterns != model.patterns }

    // Only estimate newly added rules here. The next preview checks all of them
    // in Python, including .leaflinkignore and the engine's protected paths.
    private var rows: [ScopeFile] {
        let excluded = Set(model.exclusions)
        let added = Set(patterns).subtracting(model.patterns)
        return model.scope.map { entry in
            let name = entry.path
            let selected = changes[name] ?? entry.selected
            var reason = L(entry.reason)
            let category: ScopeFilter
            var editable = entry.editable
            if !editable {
                category = .ignored
            } else if !added.isEmpty && added.contains(where: {
                fnmatch($0, name, FNM_NOESCAPE) == 0 ||
                    fnmatch($0, (name as NSString).lastPathComponent, FNM_NOESCAPE) == 0
            }) {
                category = .ignored
                editable = false
                reason = L("新排除规则")
            } else if selected {
                category = .included
                if changes[name] != nil { reason = L("手动纳入") }
            } else if changes[name] != nil || excluded.contains(name) {
                category = .excluded
                if changes[name] != nil { reason = L("手动排除") }
            } else {
                category = .optional
            }
            return ScopeFile(entry: entry, category: category, reason: reason,
                             editable: editable, changed: changes[name] != nil)
        }
    }

    private func select(_ row: ScopeFile, _ value: Bool) {
        guard row.editable else { return }
        changes[row.id] = value == row.entry.selected ? nil : value
    }

    private func selectMany(_ files: [ScopeFile], _ value: Bool) {
        var updated = changes
        for row in files where row.editable {
            updated[row.id] = value == row.entry.selected ? nil : value
        }
        changes = updated
    }

    private func discard() {
        changes.removeAll()
        editedPatterns = nil
        applying = false
    }

    private func apply() {
        var excluded = Set(model.exclusions)
        var included = Set(model.inclusions)
        for (path, selected) in changes {
            if selected {
                excluded.remove(path)
                included.insert(path)
            } else {
                included.remove(path)
                excluded.insert(path)
            }
        }
        applying = true
        model.saveScope(exclusions: excluded.sorted(), inclusions: included.sorted(), patterns: patterns)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            heading
            if model.page == .setup {
                placeholder("folder.badge.questionmark", L("先连接项目"), L("请在同步页预览项目，然后选择需要同步的文件。"))
            } else {
                let files = rows
                let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
                let visible = files.filter { (filter == .all || $0.category == filter) && $0.matches(query) }
                filters(files)
                fileList(visible)
                footer
            }
        }
        .foregroundStyle(ink)
        .tint(ink)
        .sheet(isPresented: $showRules) {
            ScopeRulesEditor(patterns: patterns) { updated in
                editedPatterns = updated
            }
        }
        .onChange(of: model.busy) { busy in
            if applying && !busy {
                applying = false
                if model.issue.isEmpty { discard() }
            }
        }
        .onChange(of: model.folder) { _ in
            discard()
            filter = .all
            search = ""
        }
        .onChange(of: model.page == .setup) { setup in
            if setup { discard() }
        }
    }

    private var heading: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("同步范围")).paperTitle(23)
                Text(L("勾选后双向同步。排除文件会保留两端已有的副本。"))
                    .foregroundStyle(ink.opacity(0.67)).font(.callout).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if model.page != .setup {
                if model.busy { ProgressView().controlSize(.small) }
                Button(L("刷新")) { model.refreshScope() }
                    .fixedSize().disabled(model.busy || dirty)
                    .help(dirty ? L("请先应用或取消更改") : L("重新读取文件列表"))
                Button(L("排除规则") + (patterns.isEmpty ? "" : "  \(patterns.count)")) { showRules = true }
                    .fixedSize().disabled(model.busy)
            }
        }
        .buttonStyle(PaperButton())
        .padding(.top, 6)
    }

    private func filters(_ files: [ScopeFile]) -> some View {
        let counts = Dictionary(grouping: files, by: \.category).mapValues(\.count)
        return HStack(spacing: 20) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) {
                    ForEach(ScopeFilter.allCases, id: \.self) { option in
                        let active = filter == option
                        Button { filter = option } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                Text(L(option.rawValue)).fontWeight(active ? .medium : .regular)
                                Text(String(option == .all ? files.count : counts[option, default: 0]))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(ink.opacity(0.67))
                            }
                            .foregroundStyle(active ? ink : ink.opacity(0.66))
                            .frame(height: 33)
                            .contentShape(Rectangle())
                            .overlay(alignment: .bottom) {
                                if active { seal.frame(height: 1) }
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }.fixedSize()
                Picker(L("文件状态"), selection: $filter) {
                    ForEach(ScopeFilter.allCases, id: \.self) { option in
                        let n = option == .all ? files.count : counts[option, default: 0]
                        Text(L(option.rawValue) + " \(n)").tag(option)
                    }
                }
                .labelsHidden().pickerStyle(.menu).buttonStyle(.borderless).fixedSize()
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").fontWeight(.light).foregroundStyle(ink.opacity(0.67))
                TextField(L("搜索文件、来源或原因"), text: $search)
                    .textFieldStyle(.plain).disableAutocorrection(true)
                if !search.isEmpty {
                    Button { search = "" } label: {
                        Image(systemName: "xmark").font(.caption).foregroundStyle(ink.opacity(0.67))
                            .frame(width: 20, height: 24).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(L("清除搜索"))
                }
            }
            .font(.callout)
            .frame(minWidth: 190, maxWidth: 240, minHeight: 33)
            .overlay(alignment: .bottom) { hairline.frame(height: 0.7) }
        }
    }

    private func listHeader(_ visible: [ScopeFile]) -> some View {
        HStack(spacing: 12) {
            Text(L("文件路径")).padding(.leading, 25)
            Spacer()
            bulkMenu(visible)
            Text(L("来源")).frame(width: 84, alignment: .leading)
            Text(L("选择依据")).frame(width: 156, alignment: .leading)
        }
        .font(.callout).foregroundStyle(ink.opacity(0.67))
        .padding(.horizontal, 5).frame(height: 35)
        .background(paper)
        .overlay(alignment: .bottom) { ink.opacity(0.28).frame(height: 0.8) }
    }

    private func fileList(_ visible: [ScopeFile]) -> some View {
        VStack(spacing: 0) {
            if visible.isEmpty {
                listHeader(visible)
                if !search.isEmpty || filter != .all {
                    placeholder("magnifyingglass", L("没有匹配的文件"), L("试试更换关键词或筛选条件。"))
                } else {
                    placeholder("doc", L("暂无文件"), L("添加文件后，点「刷新」重新读取。"))
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            ForEach(visible) { file in
                                fileRow(file)
                                    .overlay(alignment: .bottom) {
                                        if file.id != visible.last?.id { hairline.frame(height: 0.7) }
                                    }
                            }
                        } header: {
                            listHeader(visible)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay(alignment: .bottom) { hairline.frame(height: 0.7) }
    }

    private func bulkMenu(_ visible: [ScopeFile]) -> some View {
        let additions = visible.filter { $0.editable && !$0.selected }
        let removals = visible.filter { $0.editable && $0.selected }
        return Menu(L("批量选择")) {
            Button(L("纳入当前结果中的 {0} 个文件", additions.count)) {
                selectMany(additions, true)
            }.disabled(additions.isEmpty)
            Button(L("排除当前结果中的 {0} 个文件", removals.count)) {
                selectMany(removals, false)
            }.disabled(removals.isEmpty)
        }.menuStyle(.borderlessButton).fixedSize()
            .disabled(model.busy || (additions.isEmpty && removals.isEmpty))
    }

    private func fileRow(_ file: ScopeFile) -> some View {
        HStack(spacing: 12) {
            Toggle(isOn: Binding(get: { file.selected }, set: { select(file, $0) })) {
                Text(verbatim: file.id).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(file.editable ? ink : ink.opacity(0.64))
                    .help(file.id)
            }
            .toggleStyle(PaperCheckmark())
            .disabled(model.busy || !file.editable)
            Spacer(minLength: 0)
            Text(L(file.entry.source)).foregroundStyle(ink.opacity(0.67)).font(.callout)
                .lineLimit(1).help(L(file.entry.source)).frame(width: 84, alignment: .leading)
            HStack(spacing: 5) {
                if !file.editable { Image(systemName: "lock").font(.caption2) }
                Text(file.reason).lineLimit(1)
            }
            .font(.callout).help(file.reason)
            .foregroundStyle(file.changed ? seal : ink.opacity(0.64))
            .frame(width: 156, alignment: .leading)
        }
        .padding(.horizontal, 5).frame(height: 42)
        .overlay(alignment: .trailing) {
            if file.changed { seal.frame(width: 2, height: 12) }
        }
    }

    private func placeholder(_ symbol: String, _ title: String, _ subtitle: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 26, weight: .ultraLight)).foregroundStyle(ink.opacity(0.67))
            Text(title).paperTitle(19)
            Text(subtitle).font(.callout).foregroundStyle(ink.opacity(0.67)).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if !model.issue.isEmpty {
                Text(localizedMessage(model.issue))
                    .foregroundStyle(seal).lineLimit(2).help(localizedMessage(model.issue))
            } else if dirty {
                Text(L("应用后会暂停同步，请在同步页核对预览。"))
                    .foregroundStyle(ink)
            } else {
                Text(L("在「可添加」中选择数据表、代码或附件。"))
                    .foregroundStyle(ink.opacity(0.67))
            }
            Spacer(minLength: 4)
            Group {
                Button(L("取消更改")) { discard() }.buttonStyle(PaperButton())
                Button(L("应用并预览")) { apply() }.buttonStyle(PaperButton(primary: true))
            }.fixedSize().disabled(!dirty || model.busy)
        }.font(.callout)
    }
}

private struct ScopeRulesEditor: View {
    @ObservedObject private var language = AppLanguage.shared
    @Environment(\.dismiss) private var dismiss
    @State private var patterns: [String]
    @State private var input = ""
    let update: ([String]) -> Void

    init(patterns: [String], update: @escaping ([String]) -> Void) {
        _patterns = State(initialValue: patterns)
        self.update = update
    }

    private var rule: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canAdd: Bool { !rule.isEmpty && !patterns.contains(rule) }

    private func add() {
        guard canAdd else { return }
        patterns.append(rule)
        input = ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(L("自定义排除规则")).paperTitle(22)
            Text(L("规则匹配相对路径或文件名，区分大小写。可用 drafts/* 排除整个目录，用 *.csv 排除所有 CSV 文件。"))
                .fixedSize(horizontal: false, vertical: true).lineSpacing(3)
            HStack {
                TextField(L("输入一条规则"), text: $input)
                    .textFieldStyle(.plain).disableAutocorrection(true).onSubmit(add)
                    .frame(height: 30).overlay(alignment: .bottom) { hairline.frame(height: 0.7) }
                Button(L("添加")) { add() }.buttonStyle(PaperButton()).disabled(!canAdd)
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(patterns, id: \.self) { text in
                        HStack {
                            Text(verbatim: text).font(.system(.body, design: .monospaced))
                                .lineLimit(1).truncationMode(.middle).help(text)
                            Spacer()
                            Button { patterns.removeAll { $0 == text } } label: {
                                Image(systemName: "minus").foregroundStyle(ink.opacity(0.67)).frame(width: 24, height: 24).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel(L("移除规则 {0}", text))
                        }.padding(.horizontal, 12).frame(height: 34)
                            .overlay(alignment: .bottom) { hairline.frame(height: 0.7) }
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 120, idealHeight: 150)
            .overlay {
                if patterns.isEmpty { Text(L("尚无自定义规则")).foregroundStyle(ink.opacity(0.67)) }
            }
            .background(sidebarPaper)
            Text(L("排除规则优先于勾选。要重新选择文件，请移除匹配的规则并应用。受保护的文件和 .leaflinkignore 忽略的文件仍会跳过。"))
                .foregroundStyle(ink.opacity(0.67)).font(.callout).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(L("取消")) { dismiss() }.buttonStyle(PaperButton()).keyboardShortcut(.cancelAction)
                Button(L("完成")) {
                    add()
                    update(patterns)
                    dismiss()
                }.buttonStyle(PaperButton(primary: true))
            }
        }
        .padding(28).frame(width: 540, height: 462)
        .background(paper)
        .foregroundStyle(ink)
        .tint(ink)
    }
}
