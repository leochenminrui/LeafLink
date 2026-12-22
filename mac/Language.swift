import SwiftUI

enum Language: String, CaseIterable {
    case system, chinese = "zh-Hans", japanese = "ja", english = "en"

    var name: String {
        switch self {
        case .system: return L("跟随系统")
        case .chinese: return "简体中文"
        case .japanese: return "日本語"
        case .english: return "English"
        }
    }

    var locale: Locale {
        self == .system ? .autoupdatingCurrent : Locale(identifier: rawValue)
    }

    func resolved(_ preferred: [String] = AppLanguage.systemLanguages) -> Language {
        guard self == .system else { return self }
        for tag in preferred {
            switch tag.split(separator: "-").first {
            case "zh": return .chinese
            case "ja": return .japanese
            case "en": return .english
            default: continue
            }
        }
        return .english
    }
}

// Only presentation changes. Keep the workers, unsaved form fields and file choices alive.
final class AppLanguage: ObservableObject {
    static let shared = AppLanguage()
    private static let key = "leaflink.language"
    // Ignore this app's own override when switching back to System Default.
    static let systemLanguages = UserDefaults.standard
        .persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String] ?? Locale.preferredLanguages
    @Published var selection: Language {
        didSet {
            let defaults = UserDefaults.standard
            defaults.set(selection.rawValue, forKey: Self.key)
            // AppKit reads this app-specific preference when it builds native
            // menus at launch. Never write to the system-wide language list.
            if selection == .system { defaults.removeObject(forKey: "AppleLanguages") }
            else { defaults.set([selection.rawValue], forKey: "AppleLanguages") }
        }
    }
    private init() {
        selection = Language(rawValue: UserDefaults.standard.string(forKey: Self.key) ?? "") ?? .system
    }
}

var menuLanguageHint: String {
    L("应用语言已切换。部分 macOS 菜单将在重新打开 LeafLink 后更新。")
}

struct LanguagePicker: View {
    @ObservedObject private var language = AppLanguage.shared

    var body: some View {
        Menu {
            Picker(L("语言"), selection: $language.selection) {
                Text(Language.system.name).tag(Language.system)
                ForEach(Language.allCases.dropFirst(), id: \.self) { option in
                    Text(option.name).tag(option)
                }
            }.pickerStyle(.inline)
            // AppKit otherwise keeps the previous localized menu item titles.
            .id(language.selection)
        } label: {
            Label(L("语言"), systemImage: "globe")
        }
        .help(L("语言") + " · " + language.selection.name)
    }
}

// The original Chinese text is the lookup key and the offline fallback.
// Each value holds English and Japanese, in that order.
private struct Catalog: Decodable {
    let labels: [String: [String]]
    let messages: [String: [String]]

    static let shared: Catalog = {
        guard let file = Bundle.main.url(forResource: "Translations", withExtension: "json"),
              let data = try? Data(contentsOf: file),
              let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else {
            return Catalog(labels: [:], messages: [:])
        }
        return catalog
    }()

    static let slot = try! NSRegularExpression(pattern: #"\{([0-9]+)\}"#)

    func render(_ key: String, _ args: [Any]) -> String {
        let language = AppLanguage.shared.selection.resolved()
        let rows = labels[key] ?? messages[key]
        var text = key
        if let rows, rows.count == 2, language != .chinese {
            text = rows[language == .english ? 0 : 1]
        }
        guard !args.isEmpty else { return text }
        // Replace from the end of the template so braces in a filename stay literal.
        let result = NSMutableString(string: text)
        for slot in Self.slot.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            if let n = Int(result.substring(with: slot.range(at: 1))), args.indices.contains(n) {
                result.replaceCharacters(in: slot.range, with: String(describing: args[n]))
            }
        }
        return result as String
    }

    // The worker emits Chinese descriptions. Match only complete known message
    // templates, never the contents of a paper or arbitrary substrings of a path.
    static let retryKey = "{0} {1} 秒后重试。"
    static let retry = try! NSRegularExpression(pattern: #"^(.+) ([0-9]+) 秒后重试。$"#)
    static let patterns: [(String, NSRegularExpression)] = shared.messages.keys.sorted().compactMap { key in
        guard key.contains("{0}"), key != retryKey else { return nil }
        let pattern = key.replacingOccurrences(of: "{1}", with: "{0}")
            .components(separatedBy: "{0}")
            .map(NSRegularExpression.escapedPattern(for:)).joined(separator: "(.+?)")
        return (key, try! NSRegularExpression(pattern: "^" + pattern + "$"))
    }
}

func L(_ key: String, _ args: Any...) -> String {
    Catalog.shared.render(key, args)
}

func localizedMessage(_ raw: String) -> String {
    if raw.isEmpty || AppLanguage.shared.selection.resolved() == .chinese { return raw }
    if Catalog.shared.messages[raw] != nil || Catalog.shared.labels[raw] != nil { return L(raw) }
    let fullRange = NSRange(raw.startIndex..., in: raw)
    if let retry = Catalog.retry.firstMatch(in: raw, range: fullRange) {
        let reason = (raw as NSString).substring(with: retry.range(at: 1))
        let seconds = (raw as NSString).substring(with: retry.range(at: 2))
        return L(Catalog.retryKey, localizedMessage(reason), seconds)
    }
    for (key, pattern) in Catalog.patterns {
        guard let match = pattern.firstMatch(in: raw, range: fullRange) else { continue }
        let fields = (1..<match.numberOfRanges).map { (raw as NSString).substring(with: match.range(at: $0)) }
        return Catalog.shared.render(key, fields)
    }
    return raw
}

func localizedRecord(_ raw: String) -> String {
    if let gap = raw.range(of: "  ") {
        let action = String(raw[..<gap.lowerBound])
        if ["上传", "下载", "自动合并", "采用本地版本", "采用网页版本", "已同步删除"].contains(action) {
            return L(action) + raw[gap.lowerBound...]
        }
    }
    return localizedMessage(raw)
}
