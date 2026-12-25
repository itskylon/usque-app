import Foundation

/// Called only with Integration's private, disconnected Rust engine. No live
/// session changes, network downloads, Keychain enrollment or approval prompts.
@MainActor enum PolicyEngineMCPChecks {
    static func run(store: Store, directory: URL) async throws {
        let tools = Dictionary(uniqueKeysWithValues: MCPEngineTools.tools.map { ($0.name, $0) })
        let reads: Set<String> = ["warp_status", "warp_accounts", "warp_profile", "warp_dns", "warp_routes", "warp_diagnostics"]
        precondition(Set(tools.values.filter { !$0.write }.map(\.name)) == reads)
        precondition(JSONSerialization.isValidJSONObject(tools.values.map(\.definition)))
        @discardableResult func call(_ name: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
            guard let tool = tools[name] else { preconditionFailure("Missing " + name) }
            try tool.validate(args)
            let value = try await tool.run(store, args)
            let data = try JSONSerialization.data(withJSONObject: value)
            precondition(!String(decoding: data, as: UTF8.self).contains("secret-"))
            guard let result = value as? [String: Any] else { throw EngineError.invalidResponse }
            return result
        }
        func reject(_ name: String, _ args: [String: Any]) async throws {
            do {
                try await call(name, args)
                preconditionFailure("Unexpected success " + name)
            } catch let error as MCPError {
                precondition(!error.message.contains("secret-") && !store.busy)
            }
        }
        precondition(!store.session.connected && !store.session.canStop)
        for name in reads { try await call(name) }
        try await reject("warp_profile_update", ["socks5_port": 0])
        try await reject("warp_profile_update", ["http": false, "system_proxy": true])
        try await reject("warp_profile_update", ["kill_switch": true, "tun": false])
        try await reject("warp_profile_update", ["mode": "l4", "transport": "http2"])
        try await reject("warp_dns_update", ["scope": "proxy", "mode": "local", "servers": ["https://secret-url"]])
        try await call("warp_profile_update", ["socks5_port": 1108, "http_port": 1109, "mtu": 1420])
        let profile = try await call("warp_profile_application")
        guard let saved = profile["saved"] as? [String: Any] else { throw EngineError.invalidResponse }
        precondition(saved["socks5_port"] as? Int == 1108 && saved["http_port"] as? Int == 1109 && saved["mtu"] as? Int == 1420)
        try await call("warp_dns_update", ["scope": "warp", "mode": "doh", "server_name": "dns.example.test",
                                            "doh_path": "/secret-doh", "bootstrap_ips": ["1.1.1.1"]])
        let dns = try await call("warp_dns")
        precondition((dns["warp"] as? [String: Any])?["mode"] as? String == "doh")
        try await call("warp_dns_update", ["scope": "warp", "mode": "plain"])
        let route = try await call("warp_route_add", ["kind": "domain", "target": "mcp.example.test", "action": "proxy"])
        guard let ruleID = route["rule_id"] as? String else { throw EngineError.invalidResponse }
        let other = try await call("warp_route_add", ["kind": "domain", "target": "other.example.test", "action": "reject"])
        guard let otherID = other["rule_id"] as? String else { throw EngineError.invalidResponse }
        try await call("warp_route_delete", ["rule_id": ruleID])
        try await reject("warp_route_delete", ["rule_id": ruleID])
        let routes = try await call("warp_routes")
        precondition((routes["rules"] as? [[String: String]])?.first?["id"] == otherID)
        try await call("warp_route_delete", ["rule_id": otherID])

        let active = store.accountID
        let account = try await call("warp_account_create", ["name": "MCP fixture"])
        guard let id = account["account_id"] as? String else { throw EngineError.invalidResponse }
        try await call("warp_account_rename", ["account_id": id, "name": "Renamed"])
        try await reject("warp_account_delete", ["account_id": id, "name": "MCP fixture"])
        try await reject("warp_account_delete", ["account_id": active, "name": store.current.string(2)])
        try await call("warp_account_switch", ["account_id": id])
        try await call("warp_account_switch", ["account_id": active])
        try await call("warp_account_delete", ["account_id": id, "name": "Renamed"])
        precondition(store.accountID == active && store.profiles.count == 1)

        let source = UUID().uuidString.lowercased(), revision = UUID().uuidString.lowercased()
        let fixture = """
        {"version":1,"subscriptions":[{"id":"\(source)","revision":"\(revision)",
         "name":"Fixture","url":"https://example.invalid/secret-url","account_tier":"zero_trust","auto_refresh":"off",
         "endpoints":[{"id":"v4:1.1.1.1:443","host":{"kind":"ipv4","value":"1.1.1.1"},"port":443,"note":"secret-note"}]}]}
        """
        try Data(fixture.utf8).write(to: directory.appendingPathComponent("endpoint_subscriptions.json"), options: .atomic)
        try await call("warp_subscriptions", ["subscription_id": source])
        let pinned = try await call("warp_endpoint_pin", ["subscription_id": source, "endpoint_id": "v4:1.1.1.1:443", "pinned": true])
        try await reject("warp_subscription_delete", ["subscription_id": source, "revision": revision])
        guard let latest = (pinned["subscriptions"] as? [[String: Any]])?.first?["revision"] as? String else {
            throw EngineError.invalidResponse
        }
        try await call("warp_subscription_delete", ["subscription_id": source, "revision": latest])
        print("PASS MCP engine settings, DNS, routes, accounts, subscription revisions, redaction and write flags")
    }
}
