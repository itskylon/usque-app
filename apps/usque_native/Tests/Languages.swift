import Foundation

@MainActor func checkLanguages() throws {
    for (preferences, expected) in [
        (["zh-CN"], AppLanguage.simplified), (["zh-SG"], .simplified),
        (["zh-HK"], .traditional), (["zh-TW"], .traditional),
        (["en-GB"], .en), (["fr-FR", "ja-JP"], .ja), (["ko-KR"], .ko), (["fr-FR"], .en)
    ] {
        precondition(AppLanguage.preferred(preferences) == expected, "Unexpected language for \(preferences)")
    }

    let defaults = UserDefaults.standard
    let previous = defaults.object(forKey: AppLanguage.preference)
    defer { defaults.set(previous, forKey: AppLanguage.preference) }
    let store = Store()
    store.engine = Engine(socketPath: "/nonexistent")
    store.catalog = Wire().setting(2, "fixture")
    store.session = Session(raw: Wire().setting(1, 5))
    store.message(L("已保存，重新连接后生效。"))
    var keys: Set<String>?
    for language in AppLanguage.allCases where language != .system {
        defaults.set(language.rawValue, forKey: AppLanguage.preference)
        guard let url = AppLanguage.bundles[language]?.url(forResource: "Localizable", withExtension: "strings"),
              let strings = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: String]
        else { throw EngineError.invalidResponse }
        precondition(!strings.isEmpty && (keys == nil || keys == Set(strings.keys)))
        let navigation = SectionID.allCases.map(\.rawValue) + ["系统管理"]
        precondition(navigation.allSatisfy { strings[$0] != nil })
        if language == .simplified || language == .traditional {
            precondition(navigation.allSatisfy { L($0).count == 4 }, "Expected four-character navigation labels")
        }
        precondition(L(SectionID.proxy.rawValue) != L("代理"), "Keep the proxy routing action separate")
        let infoURL = url.deletingLastPathComponent().appendingPathComponent("InfoPlist.strings")
        let usage = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), format: nil) as? [String: String]
        for field in ["NSLocationUsageDescription", "NSLocationWhenInUseUsageDescription"] {
            precondition(usage?[field]?.contains("Usque") == true, "Missing location purpose in \(language.rawValue)")
            precondition(usage?[field]?.contains(L(SectionID.traffic.rawValue)) == true, "Location prompt must name the current page")
        }
        keys = Set(strings.keys)
        for (key, value) in strings {
            precondition(!value.isEmpty && L(key) == value)
            precondition(key.components(separatedBy: "%@").count == value.components(separatedBy: "%@").count)
        }
        precondition(store.session.label == strings["已连接"] && store.actionTitle == strings["断开"])
        precondition(store.notice == strings["已保存，重新连接后生效。"])
        precondition(EngineError.rejected("TEST").localizedDescription.contains("TEST"))
        let recovery = "MACOS_AGENT_RECOVERY_UNCONFIRMED"
        let error = Wire().setting(1, 10).setting(8, Wire().setting(1, recovery))
        store.session = Session(raw: error)
        precondition(store.session.needsNetworkRecovery && store.actionTitle == strings["重试"])
        precondition(EngineError.rejected(recovery).localizedDescription == strings["macOS 后台服务未能确认网络已恢复。请重试恢复，若仍失败请修复后台服务。"])
        store.session = Session(raw: error.appending(15, Wire().setting(1, 2).setting(2, 3)))
        precondition(!store.session.needsNetworkRecovery)
        store.session = Session(raw: error.setting(8, Wire().setting(1, "OTHER")))
        precondition(!store.session.needsNetworkRecovery)
        store.session = Session(raw: error.setting(1, 5))
        precondition(!store.session.needsNetworkRecovery && store.actionTitle == strings["断开"])
        print("PASS", language.rawValue, strings.count, "translations and live status")
    }
    defaults.set("system", forKey: AppLanguage.preference)
    precondition(AppLanguage.current == AppLanguage.preferred(Locale.preferredLanguages))
}
