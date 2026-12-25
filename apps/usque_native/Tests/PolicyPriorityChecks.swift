import Foundation

enum PolicyPriorityChecks {
    static func run(helper: URL, directory: URL) async throws {
        func check(_ ok: Bool, line: Int = #line) throws {
            guard ok else { throw EngineError.rejected("PRIORITY_LINE_\(line)") }
        }
        let old = Data(#"{"feeds":[],"snapshot":{"groups":[],"rules":[],"skipped":0}}"#.utf8)
        var library = try JSONDecoder().decode(PolicyLibrary.self, from: old)
        try check(library.priorityRows == nil)
        let defaults = PriorityRow.defaults
        let rule = PolicyRule(type: "DOMAIN-SUFFIX", value: "shared.example", target: "App")
        let company = PolicyRule(type: "DOMAIN-SUFFIX", value: "company.example", target: "KNGROUP")
        let end = PolicyRule(type: "FINAL", value: "", target: "REJECT")
        let custom = PolicyRule(type: "DOMAIN", value: "nas.shared.example", target: "DIRECT", bucket: "custom")
        let direct = PolicyRule(type: "DOMAIN", value: "other.shared.example", target: "DIRECT")
        let snapshot = PolicySnapshot(groups: [], rules: [end, direct, rule, custom, company, end], skipped: 0)
        let compiled = try PriorityPlan.compile(snapshot, rows: defaults)
        try check(compiled.map(\.bucket) == ["company", "company", "mesh", "custom", "apps", "direct", "final"])
        var bad = defaults
        bad.swapAt(0, 1)
        try check(!PriorityRow.valid(bad))
        bad = defaults
        bad[0].enabled = false
        try check(!PriorityRow.valid(bad))
        bad = defaults
        bad[bad.count-1].enabled = false
        try check(!PriorityRow.valid(bad))
        try check(!PriorityRow.valid(defaults + [defaults[2]]))
        var rows = defaults
        let user = PriorityRow.user(name: "Lab", target: "DIRECT",
            entries: "shared.example\nDOMAIN,public.example\n192.0.2.0/24\n2001:db8::10\ncompany.example\nkn.work")
        rows.insert(user, at: 1)
        library.snapshot = snapshot
        library.priorityRows = rows
        let file = directory.appendingPathComponent("priorities.json")
        try library.save(to: file)
        let restored = try JSONDecoder().decode(PolicyLibrary.self, from: Data(contentsOf: file))
        try check(restored == library && PriorityRow.reset(rows).contains(user))
        for invalid in ["DOMAIN,", "FINAL,DIRECT", "example.org\nRULE-SET,other", "bad..host", "10.0.0.0/33", "2001:db8::/130", "https://site.example/"] {
            bad = rows
            bad[1].entries = invalid
            try check((try? PriorityPlan.compile(snapshot, rows: bad)) == nil)
        }

        try Data(#"{"nas.shared.example":"100.64.0.1","git.company.example":"100.64.0.2"}"#.utf8)
            .write(to: directory.appendingPathComponent("routes"))
        func match(_ address: String, _ expected: String, _ target: String, _ rows: [PriorityRow],
                   mode: PolicyOutbound = .rules) async throws {
            let rules = mode.project(try PriorityPlan.compile(snapshot, rows: rows))
            let config = PolicyConfig(rules: rules, routes: ["App": ["DIRECT"]], nodes: [], warpSocks: 0, warpHTTP: 0)
            let preview = try await PolicyRuntime.preview(config, host: address, port: 443, directory: directory, helper: helper)
            try check(rules[preview.index].bucket == expected && preview.target == target)
            try check(preview.candidates == [target == "App" ? "DIRECT" : target])
        }
        for mode in PolicyOutbound.allCases {
            try await match("git.company.example", "company", "WARP", rows, mode: mode)
            try await match("git.kn.work", "company", "WARP", rows, mode: mode)
        }
        try await match("public.example", "final", "DIRECT", rows, mode: .direct)
        try await match("public.example", "final", "WARP", rows, mode: .warp)
        try await match("nas.shared.example", user.id, "DIRECT", rows)
        try await match("ip.shared.example", user.id, "DIRECT", rows)
        try await match("192.0.2.12", user.id, "DIRECT", rows)
        try await match("2001:db8::10", user.id, "DIRECT", rows)
        try await match("public.example", user.id, "DIRECT", rows)
        try await match("api.public.example", "final", "REJECT", rows)
        rows.swapAt(1, 2)
        try await match("NAS.shared.example.", "mesh", "TAILSCALE", rows)
        rows[1].enabled = false
        rows[2].enabled = false
        try await match("nas.shared.example", "custom", "DIRECT", rows)
        rows[3].enabled = false
        try await match("nas.shared.example", "apps", "App", rows)
        rows[4].target = "KNGROUP"
        try await match("other.shared.example", "apps", "WARP", rows)
        rows.swapAt(4, 5)
        try await match("other.shared.example", "direct", "DIRECT", rows)
        rows[6].target = "DIRECT"
        try await match("unknown.example", "final", "DIRECT", rows)
        let auto = PolicyGroup(name: "auto", type: "url-test", options: ["KNGROUP", "Usque-WARP", "normal"], selected: "")
        try check(PolicyResolver.routes(groups: [auto], nodes: ["normal"], latency: [:])["auto"] == ["normal"])
        print("PASS priority migration, locked boundaries, user rules, ordering, switches, reset and isolated WARP")
        print("PASS Rust preview parity for enterprise, mesh, custom groups, nested route, IPv4/IPv6 and FINAL")
    }
}
