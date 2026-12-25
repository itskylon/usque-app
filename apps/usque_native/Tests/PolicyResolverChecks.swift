import Foundation

enum PolicyResolverChecks {
    static func run() throws {
        let groups = [
            PolicyGroup(name: "Claude SG", type: "select", options: ["bad", "a"], selected: "bad"),
            PolicyGroup(name: "claude AUTO", type: "select", options: ["auto"], selected: "auto"),
            PolicyGroup(name: "CLAUDE backup", type: "fallback", options: ["b", "a"], selected: "a"),
            PolicyGroup(name: "Claude WARP", type: "select", options: ["KNGROUP"], selected: "KNGROUP"),
            PolicyGroup(name: "company", type: "select", options: ["KNGROUP"], selected: "KNGROUP"),
            PolicyGroup(name: "KNGROUP", type: "fallback", options: ["DIRECT"], selected: "DIRECT"),
            PolicyGroup(name: "manual", type: "select", options: ["auto", "DIRECT"], selected: "auto"),
            PolicyGroup(name: "auto", type: "url-test", options: ["untried", "a", "b", "b", "bad", "missing"], selected: "a"),
            PolicyGroup(name: "smart", type: "smart", options: ["b", "a", "bad"], selected: ""),
            PolicyGroup(name: "backup", type: "fallback", options: ["bad", "a", "b"], selected: ""),
            PolicyGroup(name: "broken", type: "select", options: ["DIRECT", "missing"], selected: "missing"),
            PolicyGroup(name: "stale", type: "select", options: ["a"], selected: "DIRECT"),
            PolicyGroup(name: "loop", type: "select", options: ["loop2"], selected: "loop2"),
            PolicyGroup(name: "loop2", type: "select", options: ["loop"], selected: "loop"),
            PolicyGroup(name: "recursive", type: "fallback", options: ["recursive", "a"], selected: "")
        ]
        let routes = PolicyResolver.routes(groups: groups, nodes: ["untried", "a", "b", "bad", "KNGROUP", "loop", "auto"],
                                           latency: ["a": 40, "b": 20, "bad": -1])
        let fixed = PolicyResolver.routes(groups: groups, nodes: ["a", "b", "bad"], latency: ["a": -1, "b": 2],
                                          fixedNodes: ["auto": "a", "backup": "missing", "Claude SG": "b", "KNGROUP": "a"])
        precondition(fixed["manual"] == ["a"] && fixed["backup"] == ["REJECT"])
        precondition(fixed["Claude SG"] == ["bad"] && fixed["KNGROUP"] == ["WARP"])
        precondition(routes["Claude SG"] == ["bad"] && routes["Claude WARP"] == ["WARP"])
        precondition(routes["claude AUTO"] == ["REJECT"] && routes["CLAUDE backup"] == ["REJECT"])
        precondition(routes["company"] == ["WARP"] && routes["WARP · HTTP"] == ["WARP"])
        precondition(routes["Usque-WARP-SOCKS5"] == ["WARP"] && routes["KNGROUP"] == ["WARP"])
        precondition(routes["manual"] == ["b", "a", "untried"] && routes["smart"] == ["b", "a"])
        precondition(routes["backup"] == ["a", "b"] && routes["recursive"] == ["a"])
        precondition(routes["broken"] == ["REJECT"] && routes["stale"] == ["REJECT"])
        precondition(routes["loop"] == ["REJECT"] && routes["loop2"] == ["REJECT"])
        precondition(routes["a"] == ["a"] && routes["DIRECT"] == ["DIRECT"])

        let company = PolicyRule(type: "RULE-SET", value: "company", target: "KNGROUP")
        let domains = PolicyRule(type: "DOMAIN-SET", value: "domains", target: "auto")
        let other = PolicyRule(type: "RULE-SET", value: "other", target: "manual")
        let final = PolicyRule(type: "FINAL", value: "", target: "REJECT")
        let lists = [
            "company": Data("\u{feff}# OK\r\nDOMAIN-SUFFIX,corp.example\nDOMAIN-SUFFIX,corp.example".utf8),
            "domains": Data(".example.org\n// hello\nwww.example.net".utf8),
            "other": Data("""
            FINAL,DIRECT
            RULE-SET,https://untrusted.example/rules
            DOMAIN-KEYWORD,test,ignored
            IP-CIDR,192.0.2.0/24,no-resolve
            IP-CIDR6,2001:db8::/32
            DEST-PORT,443
            DOMAIN-WILDCARD,*.example.net
            """.utf8)
        ]
        let (result, skipped) = try PolicyResolver.materialize([company, domains, other, final], lists: lists)
        let compiled = try PriorityPlan.compile(PolicySnapshot(groups: groups, rules: result, skipped: skipped),
                                                rows: PriorityRow.defaults)
        for mode in PolicyOutbound.allCases {
            let rules = mode.project(compiled)
            precondition(rules.prefix(2).map(\.value) == ["kn.work", "corp.example"])
            precondition(rules.prefix(2).allSatisfy { $0.target == "KNGROUP" && routes[$0.target] == ["WARP"] })
            precondition(rules[2].type == "TAILSCALE")
            precondition(mode == .rules ? rules == compiled : rules.count == 4 && rules.last?.target == (mode == .warp ? "WARP" : "DIRECT"))
        }
        precondition(skipped == 2)
        let apps = try PolicyResolver.materialize([other], lists: ["other": Data("USER-AGENT,test".utf8)])
        precondition(apps.rules.isEmpty && apps.skipped == 1)
        precondition(result.map(\.type) == ["DOMAIN-SUFFIX", "DOMAIN-SUFFIX", "DOMAIN", "DOMAIN-KEYWORD",
                                             "IP-CIDR", "IP-CIDR6", "DEST-PORT", "DOMAIN-WILDCARD", "FINAL"])
        precondition(result[0].target == "KNGROUP" && result[1].value == "example.org")
        precondition(result[3].target == "manual" && result[4].value == "192.0.2.0/24")
        precondition((try? PolicyResolver.materialize([company], lists: [:])) == nil)
        let partial = ["company": Data("DOMAIN,ok.test\nIP-CIDR,bad/999".utf8)]
        precondition((try? PolicyResolver.materialize([company], lists: partial)) == nil)
        precondition(PolicyResolver.publicURL("https://raw.githubusercontent.com/org/repo/main/rules.list") != nil)
        for url in ["http://raw.githubusercontent.com/org/repo/main/a", "https://other.example/org/repo/main/a",
                    "https://user@raw.githubusercontent.com/org/repo/main/a", "https://raw.githubusercontent.com/o/r/m/a?x=abc"] {
            precondition(PolicyResolver.publicURL(url) == nil)
        }
        print("PASS policy resolution, fallback, cycle rejection, company protection and rule expansion")
    }
}
