import Foundation

enum PolicyCenterChecks {
    // Exercise Swift → Rust with the same wire format as a live update, without
    // opening a listener, probing nodes or saving credentials.
    private static func checkWire(_ config: PolicyConfig) throws {
        let task = Process(), input = Pipe()
        task.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent().appendingPathComponent("usque-policy")
        task.arguments = ["validate"]
        task.standardInput = input
        task.environment = [:]
        try task.run()
        try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(config))
        try input.fileHandleForWriting.close()
        task.waitUntilExit()
        precondition(task.terminationStatus == 0)
    }

    @MainActor static func run() async throws {
        let helper = URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent().appendingPathComponent("usque-policy")
        let fixtures = try ProxyFeeds.parse(Data("""
        [Proxy]
        vm = vmess, proxy.example, 443, username=12345678-1234-4000-a000-000000000000, tls=true, ws=true, ws-path=/check, ws-headers=Host:"cdn.example", encrypt-method=AES-128-GCM
        vl = vless, proxy.example, 443, username=12345678-1234-4000-a000-000000000000, tls=true
        ss = ss, proxy.example, 8388, password=fixture, encrypt-method=aes-256-gcm
        tr = trojan, proxy.example, 443, password=fixture
        old = vmess, proxy.example, 443, username=12345678-1234-4000-a000-000000000000, vmess-aead=false
        rp = vless, proxy.example, 443, username=12345678-1234-4000-a000-000000000000, reality=true
        mod = ss, proxy.example, 8388, password=fixture, encrypt-method=aes-256-gcm, plugin=test
        bad = vless, proxy.example, 443, username=12345678-1234-4000-a000-000000000000, encryption=unknown
        """.utf8))
        precondition(fixtures.count == 8 && fixtures.first?.options["ws-host"] == "cdn.example")
        let accepted = try await PolicyRuntime.capabilities(fixtures, helper: helper)
        precondition(accepted == ["vm", "vl", "ss", "tr"])
        print("PASS native transport selection, WebSocket options and unsupported combinations")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("library.json")
        let node = ProxyNode(name: "Fixture", type: "http", host: "example.invalid", port: 443)
        let group = PolicyGroup(name: "group", type: "select", options: [node.name], selected: node.name)
        let company = PolicyRule(type: "DOMAIN-SUFFIX", value: "corp.example", target: "KNGROUP")
        let snapshot = PolicySnapshot(groups: [group], rules: [company], skipped: 0)
        try PolicyCenter.validate(snapshot)
        try checkWire(PolicyConfig(rules: [company], routes: ["group": [node.name]], nodes: [node],
                                   warpSocks: 1088, warpHTTP: 1089))
        var data = PolicyLibrary(feeds: [NodeFeed(name: "demo", url: nil, nodes: [node], daily: false)], snapshot: snapshot)
        try data.save(to: file)
        data.feeds.append(NodeFeed(name: "test", url: URL(string: "https://example.invalid"), nodes: [node], daily: true))
        try data.save(to: file)
        let restored = try JSONDecoder().decode(PolicyLibrary.self, from: Data(contentsOf: file))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        precondition(restored == data && restored.nodes == [node] && attributes[.posixPermissions] as? Int == 0o600)
        try await PolicyPriorityChecks.run(helper: helper, directory: directory)
        data.snapshot.rules = []
        precondition((try? PolicyCenter.validate(data.snapshot)) == nil)
        let host = TestHost(socket: "/nonexistent")
        host.starts = 2
        let store = Store(host: host)
        store.session = Session(raw: Wire().setting(1, 5).appending(15, Wire().setting(1, 2).setting(2, 3)
            .setting(3, "127.0.0.1:1088")).appending(15, Wire().setting(1, 3).setting(2, 3).setting(3, "127.0.0.1:1089")))
        precondition(store.policies.ports == PolicyPorts(socks: 1088, http: 1089))
        store.session = Session(raw: Wire().setting(1, 1))
        precondition(store.policies.ports == PolicyPorts())
        print("PASS policy persistence, company guard, deduplication and live WARP listener lifecycle")
        guard ProcessInfo.processInfo.environment["USQUE_TEST_SURGE_READONLY"] == "1" else { return }
        let imported = try await PolicyImport.load(includeNodes: true)
        var live = imported.snapshot
        let expanded = try await PolicyResolver.expandWithStats(live.rules)
        live.rules = expanded.rules
        try PolicyCenter.validate(live)
        let nodes = try ProxyFeeds.parse(Data((imported.proxySection ?? "").utf8))
        let compatible = try await PolicyRuntime.capabilities(nodes, helper: helper)
        let supported = nodes.filter { compatible.contains($0.name) }
        let routes = PolicyResolver.routes(groups: live.groups, nodes: Set(supported.map(\.name)), latency: [:])
        let liveRules = try PriorityPlan.compile(live, rows: PriorityRow.defaults)
        let config = PolicyConfig(rules: liveRules, routes: routes, nodes: supported, warpSocks: 0, warpHTTP: 0)
        try checkWire(config)
        let preview = try await PolicyRuntime.preview(config, host: "git.kn.work", port: 443, directory: directory, helper: helper)
        precondition(preview.target == "WARP" && liveRules[preview.index].bucket == "company")
        print("PASS Surge priority preview, custom rules", liveRules.filter { $0.bucket == "custom" }.count)
        let blocked = live.groups.filter { routes[$0.name] == ["REJECT"] }
        precondition(routes["KNGROUP"] == ["WARP"])
        print("PASS read-only Surge import, groups", live.groups.count, "nodes", nodes.count, "supported", supported.count,
              "rules", live.rules.count, "skipped", expanded.skipped + live.skipped, "company", live.rules.filter { $0.target == "KNGROUP" }.count,
              "unresolved or rejected", blocked.count)
    }
}
