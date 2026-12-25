import Foundation

enum PolicyImportChecks {
    static func run() throws {
        func check(_ ok: Bool, line: Int = #line) throws {
            guard ok else { throw EngineError.rejected("POLICY_IMPORT_LINE_\(line)") }
        }
        let profiles = """
        # comment = select
        🧭 Route = select, "Auto SG", Edge
        Auto SG = url-test, policy-path=https://subscription.invalid/private
        KNGROUP = fallback, Local
        """
        let runtime = Data(#"""
        {"groups":[
            {"name":"KNGROUP","selected":"Local","options":[{"name":"Local"}]},
            {"name":"Auto SG","selected":"Singapore","options":[{"name":"Singapore","enabled":true},{"name":"Stale","enabled":false}]},
            {"name":"🧭 Route","selected":"Auto SG","options":[{"name":"Auto SG","isGroup":true},{"name":"Edge"}]}
        ]}
        """#.utf8)
        let rules = """
        ; comment
        PROCESS-NAME,App,DIRECT
        DOMAIN-SUFFIX,example.org,"🧭 Route"
        RULE-SET,https://name:secret@raw.githubusercontent.com/owner/repo/main/Company.list,"KNGROUP",no-resolve
        RULE-SET,https://example.org/sub?token=secret,"Auto SG"
        DOMAIN-KEYWORD,example,DIRECT
        FINAL,"Auto SG",dns-failed
        """
        let result = try PolicyImport.parse(groups: profiles, rules: rules, runtime: runtime)
        try check(result.groups.map(\.name) == ["🧭 Route", "Auto SG", "KNGROUP"])
        try check(result.groups[0].selected == "Auto SG" && result.groups[0].options == ["Auto SG","Edge"])
        try check(result.groups[1].options == ["Singapore"] && result.groups[1].type == "url-test")
        try check(result.groups[2].type == "fallback")
        try check(result.rules.count == 4 && result.skipped == 2)
        try check(result.rules[0].target == "🧭 Route")
        let company = result.rules[1]
        try check(MeshShareDomains.fromCompanyList(company))
        let local = "[Rule]\n" + rules
        let other = local.replacingOccurrences(of: "/owner/", with: "/other/")
        try check(try PolicyImport.companySource(in: [local, local]) == company)
        try check((try? PolicyImport.companySource(in: [local, other])) == nil)
        try check((try? PolicyImport.companySource(in: ["[Proxy]\n" + rules])) == nil)
        try check((try? PolicyImport.companySource(in: [local.replacingOccurrences(of: "KNGROUP", with: "Proxy")])) == nil)
        let verified = try PolicyResolver.materialize([company], lists: [company.value: Data("DOMAIN-SUFFIX,corp.test".utf8)])
        let legacy = PolicySnapshot(groups: result.groups, rules: [
            PolicyRule(type: "DOMAIN-SUFFIX", value: "Corp.Test.", target: "KNGROUP"),
            PolicyRule(type: "DOMAIN", value: "outside.test", target: "KNGROUP")
        ], skipped: 0)
        try check(MeshShareDomains(legacy.rules) == nil)
        let upgraded = MeshShareDomains.verifiedSnapshot(legacy, against: verified.rules)
        try check(upgraded?.groups == legacy.groups && upgraded?.rules.last == legacy.rules.last)
        try check(MeshShareDomains(upgraded?.rules ?? [])?.suffix == ["corp.test"])
        try check(MeshShareDomains.verifiedSnapshot(result, against: verified.rules) == nil)
        try check(result.rules[1].value.hasPrefix("surge-cache://") && result.rules[1].value.hasSuffix("/rules"))
        try check(result.rules.last == PolicyRule(type: "FINAL", value: "", target: "Auto SG"))
        let encoded = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        try check(!encoded.contains("secret") && !encoded.contains("githubusercontent") && !encoded.contains("subscription.invalid"))
        for broken in ["Missing = select, Edge", profiles + "\nKNGROUP = select, Local"] {
            try check((try? PolicyImport.parse(groups: broken, rules: rules, runtime: runtime)) == nil)
        }
        for invalid in ["https://raw.githubusercontent.com.evil.invalid/user/project/master/Company.list",
                        "https://localhost/Company.list", "http://raw.githubusercontent.com/user/project/main/Company.list"] {
            try check((try? PolicyImport.parse(groups: profiles, rules: "RULE-SET,\(invalid),KNGROUP", runtime: runtime)) == nil)
        }
        for invalid in ["file:///tmp/test", "surge-cache://not-a-key/Company.list", "surge-cache://../../test"] {
            try check((try? PolicyImport.cachedRules(invalid)) == nil)
        }
        let extra = try PolicyImport.parse(groups: profiles, rules:
            "RULE-SET,https://raw.githubusercontent.com/owner/repo/main/CustomDomain.list,DIRECT", runtime: runtime)
        let expanded = try PolicyResolver.materialize(extra.rules, lists: [extra.rules[0].value: Data("DOMAIN,custom.example".utf8)])
        try check(expanded.rules.first?.bucket == "custom")
        // Identical rules from different rows must still work independently after a toggle.
        let direct = PolicyRule(type: "DOMAIN", value: "custom.example", target: "DIRECT")
        let overlap = try PolicyResolver.materialize([direct, direct] + extra.rules,
            lists: [extra.rules[0].value: Data("DOMAIN,custom.example".utf8)])
        try check(overlap.rules.count == 2 && overlap.rules.last?.bucket == "custom")
        print("PASS Surge group order, selection, rule safety and private cache references")
    }
}
