import Foundation

@MainActor enum PolicyMCPChecks {
    // Exercise the same schemas and handlers as the server, on an isolated
    // library. No user defaults, confirmation dialogs, listeners or live probes.
    static func run(store: Store) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("library.json")
        let nodes = ["one", "two"].map {
            ProxyNode(name: $0, type: "socks5", host: $0 + ".test", port: 1080,
                      username: "secret-user", password: "secret-pass")
        }
        let feed = NodeFeed(name: "demo", url: URL(string: "https://demo.test/secret-feed"), nodes: nodes, daily: false)
        let group = PolicyGroup(name: "manual", type: "select", options: ["one", "two"], selected: "one")
        let snapshot = PolicySnapshot(groups: [group], rules: [
            PolicyRule(type: "DOMAIN-SUFFIX", value: "corp.test", target: "KNGROUP"),
            PolicyRule(type: "FINAL", value: "", target: "manual")
        ], skipped: 0)
        let center = store.policies
        center.fixture(PolicyLibrary(feeds: [feed], snapshot: snapshot), times: ["one": 42], file: file)
        let tools = Dictionary(uniqueKeysWithValues: MCPPolicyTools.tools.map { ($0.name, $0) })
        let reads: Set<String> = ["policy_status", "policy_feeds", "policy_nodes", "policy_groups", "policy_rules",
                                  "policy_priorities", "policy_preview", "policy_chains"]
        precondition(Set(tools.values.filter { !$0.write }.map(\.name)) == reads)
        precondition(JSONSerialization.isValidJSONObject(tools.values.map(\.definition)))

        @discardableResult func call(_ name: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
            guard let tool = tools[name] else { preconditionFailure("Missing policy tool " + name) }
            try tool.validate(args)
            let value = try await tool.run(store, args)
            let data = try JSONSerialization.data(withJSONObject: value)
            precondition(!String(decoding: data, as: UTF8.self).contains("secret-"))
            return value as? [String: Any] ?? [:]
        }
        func reject(_ name: String, _ args: [String: Any]) async throws {
            let before = center.library
            do {
                try await call(name, args)
                preconditionFailure("Unexpected success: " + name)
            } catch let error as MCPError {
                precondition(!error.message.contains("secret-") && center.library == before)
            }
        }

        for name in reads where name != "policy_preview" { try await call(name) }
        try await reject("policy_save_feed", ["url": "http://invalid.test/secret-url", "name": "test"])
        try await reject("policy_refresh_feed", ["id": UUID().uuidString])
        try await reject("policy_remove_feed", ["id": "invalid"])
        try await reject("policy_rules", ["limit": 201])
        let empty = try await call("policy_rules", ["offset": Int.max])
        precondition((empty["items"] as? [Any])?.isEmpty == true)
        try await reject("policy_preview", ["host": "invalid", "port": 0])
        try await reject("policy_save_priority", ["id": "company", "enabled": false])
        try await reject("policy_save_priority", ["id": "mesh", "target": "REJECT"])
        try await reject("policy_save_priority", ["id": "final", "position": Int.min])
        try await reject("policy_save_priority", ["id": "apps", "position": Int.max])
        try await reject("policy_save_priority", ["name": "test", "target": "DIRECT", "entries": "bad!!"])
        let row = try await call("policy_save_priority", ["name": "test", "target": "DIRECT",
                                                          "entries": "example.org", "position": 2])
        guard let rowID = row["id"] as? String else { throw EngineError.invalidResponse }
        try await call("policy_priorities", ["id": rowID])
        try await call("policy_save_priority", ["id": rowID, "enabled": false, "position": 4])
        precondition(center.priorities[3].id == rowID && !center.priorities[3].enabled)
        try await call("policy_save_priority", ["id": "final", "target": "DIRECT"])
        try await call("policy_reset_priorities")
        try await call("policy_remove_priority", ["id": rowID])
        precondition(center.priorities == PriorityRow.defaults)

        try await reject("policy_save_chain", ["name": "test", "hops": ["one", "one"]])
        try await reject("policy_save_chain", ["name": "https://secret-name", "hops": ["one", "two"]])
        let chain = try await call("policy_save_chain", ["name": "test", "hops": ["one", "two"]])
        guard let id = chain["id"] as? String, let target = chain["target"] as? String else { throw EngineError.invalidResponse }
        try await call("policy_choose", ["group": "manual", "choice": target])
        let preview = try await call("policy_preview", ["host": "destination.test"])
        precondition(preview["path"] as? [String] == ["one", "two"] && preview["candidates"] as? [String] == [target])
        let company = try await call("policy_preview", ["host": "vpn.corp.test"])
        precondition(company["target"] as? String == "WARP" && company["path"] as? [String] == [])
        try await reject("policy_remove_chain", ["id": id])
        try await call("policy_choose", ["group": "manual", "choice": "two"])
        try await call("policy_save_chain", ["id": id, "via": "mesh", "peer_host": "100.64.0.1", "hops": [String](),
                                            "peer_username": "secret-user", "peer_password": "secret-pass"])
        try await call("policy_chains")
        try await call("policy_save_chain", ["id": id, "peer_host": "100.64.0.2"])
        precondition(center.chains[0].peer.password.isEmpty && center.chains[0].peer.username.isEmpty)
        try await call("policy_remove_chain", ["id": id])
        let restored = try JSONDecoder().decode(PolicyLibrary.self, from: Data(contentsOf: file))
        precondition(restored == center.library && center.chains.isEmpty)
        print("PASS MCP policy schemas, redaction, locked rules, priority and chain edits, selection and offline path preview")
    }
}
