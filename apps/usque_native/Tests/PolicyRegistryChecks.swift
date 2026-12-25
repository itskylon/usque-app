import Foundation

@MainActor enum PolicyRegistryChecks {
    static func run() async throws {
        let defaults = UserDefaults.standard
        let domain = UserDefaults.argumentDomain
        let previous = defaults.volatileDomain(forName: domain)
        defer { defaults.setVolatileDomain(previous, forName: domain) }
        defaults.setVolatileDomain(["mcpEnabled": false], forName: domain)
        let store = Store(host: TestHost(socket: "/nonexistent"))
        let tools = Dictionary(uniqueKeysWithValues: MCPRegistry.tools.map { ($0.name, $0) })
        precondition(JSONSerialization.isValidJSONObject(MCPRegistry.definitions))
        precondition(tools.values.allSatisfy { Set($0.required).isSubset(of: $0.properties.keys) })
        do {
            _ = try await MCPRegistry.call("policy_status", arguments: [:], store: store)
            preconditionFailure("Disabled MCP accepted a request")
        } catch let error as MCPError { precondition(error.message.contains("disabled")) }
        for (name, args) in [
            ("policy_set_enabled", ["enabled": 1] as [String:Any]),
            ("mesh_ssh_set", ["enabled": 1]), ("mesh_ssh_set", [:]),
            ("mesh_ssh_set", ["enabled": true, "port": 2222]),
            ("mesh_warp_share_set", ["enabled": 1]), ("mesh_warp_share_set", ["enabled": true, "peer_ids": [1]]),
            ("mesh_warp_share_set", ["enabled": true, "peer_ids": Array(repeating: "p", count: 129)]),
            ("policy_save_chain", ["peer_port": true]), ("policy_save_chain", ["peer_port": 65536]),
            ("policy_save_chain", ["hops": ["test", 42]]), ("policy_save_chain", ["via": "unknown"]),
            ("app_preferences_set", ["mcpEnabled": true]), ("app_preferences_set", ["mcpAllowWrites": true])
        ] {
            guard let tool = tools[name] else { preconditionFailure(name) }
            do { try tool.validate(args); preconditionFailure("Unexpected argument accepted by " + name) }
            catch is MCPError {}
        }
        let text = MCPRegistry.reviewText(["peer_password":"SECRET", "doh_path":"/SECRET",
                                           "url":"https://demo.test/SECRET?t=SECRET"])
        precondition(!text.contains("SECRET") && text.contains("demo.test"))
        defaults.setVolatileDomain(["mcpEnabled": true, "mcpAllowWrites": false], forName: domain)
        for name in ["requests_list", "connections_list", "traffic_ranking"] {
            precondition(tools[name]?.write == false)
            let value = try await MCPRegistry.call(name, arguments: ["limit": 20], store: store)
            precondition(JSONSerialization.isValidJSONObject(value))
        }
        precondition(tools["connection_close"]?.write == true)
        precondition(tools["mesh_ssh_set"]?.write == true)
        do {
            _ = try await MCPRegistry.call("mesh_ssh_set", arguments: ["enabled": true], store: store)
            preconditionFailure("Read-only access allowed an SSH listener")
        } catch let error as MCPError { precondition(error.message.contains("Read-only")) }
        let mesh = try await MCPRegistry.call("mesh_status", arguments: [:], store: store) as? [String: Any]
        precondition(tools["mesh_warp_share_set"]?.write == true && tools["mesh_verify_company_list"]?.write == true)
        do {
            _ = try await MCPRegistry.call("mesh_warp_share_set", arguments: ["enabled": true, "peer_ids": ["p"]], store: store)
            preconditionFailure("Read-only access allowed WARP sharing")
        } catch let error as MCPError { precondition(error.message.contains("Read-only")) }
        let sharing = mesh?["warp_share"] as? [String: Any]
        precondition(sharing?["enabled"] as? Bool == false && sharing?["persistent"] as? Bool == false)
        precondition(sharing?["port"] as? Int == 1091 && sharing?["address"] as? String == "")
        let ssh = mesh?["ssh"] as? [String: Any]
        precondition(ssh?["enabled"] as? Bool == false && ssh?["persistent"] as? Bool == false)
        precondition(ssh?["port"] as? Int == 22 && ssh?["scope"] as? String == "tailnet")
        precondition(ssh?["state"] as? String == "disconnected" && !Mesh.shared.setSSH(true))
        do {
            _ = try await MCPRegistry.call("connection_close", arguments: ["id": UUID().uuidString], store: store)
            preconditionFailure("Read-only access allowed a disconnect")
        } catch let error as MCPError { precondition(error.message.contains("Read-only")) }
        try checkJournal()
        // The policy service keeps stdout open between READY and journal replies.
        let replies = Pipe()
        let writer = replies.fileHandleForWriting
        defer { try? writer.close() }
        try writer.write(contentsOf: Data("READY\n".utf8))
        let reply = try PolicyRuntime.readReply(replies.fileHandleForReading)
        precondition(reply == Data("READY".utf8))
        print("PASS policy short reply on an open pipe")
        let networkReads: Set<String> = ["mesh_status", "app_preferences", "network_status", "site_list",
                                         "traffic_history", "location_status", "location_cities"]
        precondition(Set(MCPNetworkTools.tools.filter { !$0.write }.map(\.name)) == networkReads)
        for name in networkReads {
            let args = name == "location_cities" ? ["query": "Singapore"] : [:]
            let output = try await MCPRegistry.call(name, arguments: args, store: store)
            precondition(JSONSerialization.isValidJSONObject(output), name)
        }
        let server = try MCPServer(store: store)
        defer { server.stop() }
        // A separate stdio client must reach this instance, not an installed app.
        let result = try await Task.detached { () throws -> String in
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = ["--mcp"]
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            let requests = """
            {"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"policy_status"}}
            {"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"policy_set_enabled","arguments":{"enabled":true}}}
            {"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"app_preferences_set","arguments":{"mcpEnabled":true}}}
            """
            try input.fileHandleForWriting.write(contentsOf: Data(requests.utf8))
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            precondition(process.terminationStatus == 0)
            return String(decoding: data, as: UTF8.self)
        }.value
        var ids = Set<Int>()
        for line in result.split(separator: "\n") {
            guard let reply = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String:Any],
                  let id = reply["id"] as? Int, let body = reply["result"] as? [String:Any],
                  let content = body["content"] as? [[String:String]], let message = content.first?["text"]
            else { throw EngineError.invalidResponse }
            precondition(body["isError"] as? Bool == (id != 1))
            precondition(message.contains([1:"warp_ready", 2:"Read-only", 3:"unexpected argument"][id]!))
            ids.insert(id)
        }
        precondition(ids == [1,2,3] && !store.policies.active)
        print("PASS MCP stdio to isolated socket, disabled/read-only gates, schemas and redaction")
    }

    private static func checkJournal() throws {
        func item(_ id: String, _ entry: Int, _ peer: Int, _ bridge: Int, _ bytes: Int, state: String = "active") -> RequestRow {
            RequestRow(id: id, started: 1000 + (entry == 1090 ? 0 : 30), entry: entry, peer: peer, bridge: bridge,
                       app: "test-app", host: "private.test", port: 443, rule: "DOMAIN,private.test", group: "KNGROUP",
                       exit: "WARP", chain: "WARP", dns: entry == 1090 ? "WARP" : "DoH",
                       up: 10, down: bytes, ms: 21, state: state, error: "")
        }
        func delta(_ rows: [RequestRow], cursor: Int = 1) throws -> Data {
            let data = try JSONEncoder().encode(rows)
            return try JSONSerialization.data(withJSONObject: ["cursor": cursor, "accepted": false,
                "rows": try JSONSerialization.jsonObject(with: data), "ids": rows.map(\.id)])
        }
        var engine = RequestJournal(), policy = RequestJournal()
        _ = try engine.merge(delta([item("warp",1088,42100,0,80), item("other",1089,42101,0,12)]))
        _ = try policy.merge(delta([item("outer",1090,41234,42100,80)]))
        _ = try policy.merge(delta([item("outer",1090,41234,42100,85)], cursor: 2))
        let rows = RequestJournal.combined(engine: engine, policy: policy)
        let counts = ActiveCounts(rows + [item("closed",1089,0,0,0,state: "closed"), item("failed",1088,0,0,0,state: "failed")])
        precondition(counts.connections == 2 && counts.apps == 1 && counts.domains == 1 && counts.policies == 1)
        precondition(ActiveCounts([]).connections == 0)
        precondition(ActiveCounts([item("pending",1090,0,0,0,state: "connecting")]).connections == 1)
        precondition(rows.count == 2 && policy.cursor == 2 && rows.last?.dns == "DoH")
        for key in ["domain","app","policy"] {
            let ranks = RequestRow.ranking(rows, by: key)
            precondition(ranks.count == 1 && ranks[0].up == 20 && ranks[0].down == 97 && ranks[0].count == 2)
        }
        precondition(rows.allSatisfy { !$0.redacted.contains($0.host) && !$0.redacted.contains($0.app) })
        _ = try engine.merge(delta([], cursor: 2))
        precondition(engine.items.isEmpty)
        print("PASS request deltas, local WARP hop deduplication, ranking, redaction and MCP access")
    }
}
