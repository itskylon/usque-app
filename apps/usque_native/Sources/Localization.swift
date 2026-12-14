import Foundation

enum AppLanguage: String, CaseIterable {
    case system, en, simplified = "zh-Hans", traditional = "zh-Hant", ja, ko

    static let preference = "interfaceLanguage"
    static var choice: AppLanguage {
        AppLanguage(rawValue: UserDefaults.standard.string(forKey: preference) ?? "") ?? .system
    }

    // Resolve the macOS language list once per launch. An explicit choice only affects this app.
    static func preferred(_ preferences: [String]) -> AppLanguage {
        let languages = allCases.filter { $0 != .system }.map(\.rawValue)
        let match = Bundle.preferredLocalizations(from: languages, forPreferences: preferences)
        return match.first.flatMap(AppLanguage.init(rawValue:)) ?? .en
    }
    private static let automatic = preferred(Locale.preferredLanguages)
    static var current: AppLanguage {
        let selection = choice
        return selection == .system ? automatic : selection
    }
    var locale: Locale { Locale(identifier: rawValue) }

    var title: String {
        switch self {
        case .system: return L("跟随系统")
        case .en: return "English"
        case .simplified: return "简体中文"
        case .traditional: return "繁體中文"
        case .ja: return "日本語"
        case .ko: return "한국어"
        }
    }

    // Load each language explicitly so switching does not mutate AppleLanguages.
    static let bundles: [AppLanguage: Bundle] = Dictionary(uniqueKeysWithValues: allCases.compactMap { language in
        guard language != .system,
              let url = Bundle.main.resourceURL?.appendingPathComponent(language.rawValue + ".lproj"),
              let bundle = Bundle(url: url) else { return nil }
        return (language, bundle)
    })
}

func L(_ key: String) -> String {
    let bundle = AppLanguage.bundles[AppLanguage.current] ?? AppLanguage.bundles[.en]
    return bundle?.localizedString(forKey: key, value: key, table: nil) ?? key
}
