import AppKit

struct MCPError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

struct MCPTool {
    let name, description: String
    let properties: [String:Any]
    let required: [String]
    let write: Bool
    let run: @MainActor (Store, [String:Any]) async throws -> Any

    init(_ name: String, _ description: String, _ properties: [String:Any] = [:],
         required: [String] = [], write: Bool = false,
         run: @escaping @MainActor (Store, [String:Any]) async throws -> Any) {
        self.name = name
        self.description = description
        self.properties = properties
        self.required = required
        self.write = write
        self.run = run
    }

    var definition: [String:Any] {
        let schema: [String:Any] = ["type":"object", "properties":properties,
                                   "required":required, "additionalProperties":false]
        return ["name":name, "description":description, "inputSchema":schema,
                "annotations":["readOnlyHint": !write]]
    }

    func validate(_ arguments: [String:Any]) throws {
        guard required.allSatisfy(arguments.keys.contains) else { throw MCPError("Missing required argument.") }
        for (key, value) in arguments {
            guard let schema = properties[key] as? [String:Any], Self.matches(value, schema) else {
                throw MCPError("Invalid or unexpected argument. Check tools/list.")
            }
        }
    }

    // Foundation bridges Boolean and integer JSON tokens to NSNumber. Checking
    // 'as? Bool' alone also accepts numeric 0 and 1, including on write flags.
    private static func matches(_ value: Any, _ schema: [String:Any]) -> Bool {
        switch schema["type"] as? String {
        case "boolean":
            return (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } == true
        case "integer":
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let integer = value as? Int else { return false }
            if let min = schema["minimum"] as? Int, integer < min { return false }
            if let max = schema["maximum"] as? Int, integer > max { return false }
            return (schema["enum"] as? [Int])?.contains(integer) ?? true
        case "string":
            guard let text = value as? String, !text.utf8.contains(0) else { return false }
            return (schema["enum"] as? [String])?.contains(text) ?? true
        case "array":
            guard let items = value as? [Any], let item = schema["items"] as? [String:Any] else { return false }
            if let max = schema["maxItems"] as? Int, items.count > max { return false }
            return items.allSatisfy { matches($0, item) }
        default: return false
        }
    }
}

enum MCPRegistry {
    static let tools = MCPEngineTools.tools + MCPPolicyTools.tools + MCPNetworkTools.tools + MCPRequestTools.tools
    static let definitions = tools.map(\.definition)
    @MainActor private static var writing = false

    @MainActor static func call(_ name: String, arguments: [String:Any], store: Store) async throws -> Any {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "mcpEnabled"), !Task.isCancelled else { throw MCPError("MCP is disabled.") }
        guard let tool = tools.first(where: { $0.name == name }) else { throw MCPError("Unknown tool.") }
        try tool.validate(arguments)
        if !tool.write { return try await tool.run(store, arguments) }
        guard defaults.bool(forKey: "mcpAllowWrites") else { throw MCPError("Read-only access. Enable writes in Usque Preferences.") }
        guard !writing, NSApp.modalWindow == nil else { throw MCPError("A local operation is in progress.") }
        writing = true
        defer { writing = false }
        var review = arguments
        let account = store.accountID
        let meshIP = Mesh.shared.local?.IP
        let sharing = name == "mesh_warp_share_set"
        let meshID = Mesh.shared.local?.ID
        let domains = store.policies.shareDomains
        if name == "mesh_ssh_set" || sharing {
            guard let meshIP else { throw MCPError("Connect to Tailscale first.") }
            review["tailscale_ip"] = meshIP
        }
        if sharing {
            let ids = arguments["peer_ids"] as? [String] ?? []
            let selected = Mesh.shared.peers.filter { ids.contains($0.ID ?? "") }
            guard let enable = arguments["enabled"] as? Bool, enable == !ids.isEmpty,
                  ids.count == selected.count, Set(ids).count == ids.count, !ids.contains("") else {
                throw MCPError("Select distinct devices from mesh_status only when enabling.")
            }
            review["devices"] = selected.map { $0.Name + " (" + $0.IP + ")" }
        }
        if sharing || tool.name == "traffic_clear" || tool.name.hasPrefix("warp_") {
            review["current_account"] = store.current.string(2)
        }
        if let id = arguments["id"] as? String, tool.name.hasPrefix("policy_") {
            if tool.name.hasSuffix("_chain") {
                review["current_chain"] = store.policies.chains.first { $0.id == UUID(uuidString: id) }?.name
            } else if tool.name.hasSuffix("_feed") {
                review["current_feed"] = store.policies.library.feeds.first { $0.id == UUID(uuidString: id) }?.name
            } else if tool.name.hasSuffix("_priority") {
                review["current_priority"] = store.policies.priorities.first { $0.id == id }?.name
            }
        }
        if tool.name == "connection_close" {
            guard let id = arguments["id"] as? String,
                  let row = store.requests.rows.first(where: { $0.id == id && $0.active }) else {
                throw MCPError("Refresh connections_list and use an active connection ID.")
            }
            review["target"] = row.host
            review["port"] = row.port
            review["application"] = row.app
        }
        if tool.name == "warp_route_delete", let id = arguments["rule_id"] as? String {
            review["rule_target"] = store.profile.message(25)?.messages(1).first { $0.string(1) == id }?.string(3)
        }
        if tool.name.hasPrefix("site_"), let id = arguments["id"] as? String {
            review["site"] = store.monitor.sites.first { String($0.hashValue, radix: 16) == id }?.url.host
        }
        guard confirm(tool, review), account == store.accountID,
              (name != "mesh_ssh_set" && !sharing) || meshIP == Mesh.shared.local?.IP,
              !sharing || (meshID == Mesh.shared.local?.ID && domains == store.policies.shareDomains),
              !Task.isCancelled, defaults.bool(forKey: "mcpEnabled"),
              defaults.bool(forKey: "mcpAllowWrites") else { throw MCPError("Local approval declined or expired.") }
        return try await tool.run(store, arguments)
    }

    static func reviewText(_ arguments: [String:Any]) -> String {
        var safe = arguments
        for (key, value) in arguments {
            if ["password","token","secret","username","credential","doh_path"].contains(where: key.lowercased().contains) {
                safe[key] = "••••"
            } else if key.contains("url") || (value as? String)?.contains("://") == true {
                safe[key] = (value as? String).flatMap { URL(string: $0)?.host } ?? "••••"
            }
        }
        guard !safe.isEmpty, let data = try? JSONSerialization.data(withJSONObject: safe, options: [.prettyPrinted, .sortedKeys])
        else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    @MainActor private static func confirm(_ tool: MCPTool, _ arguments: [String:Any]) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("允许这次 MCP 操作？")
        alert.informativeText = tool.name + "\n" + tool.description
        let text = reviewText(arguments)
        if !text.isEmpty {
            let view = NSScrollView(frame: NSRect(x: 0, y: 0, width: 380, height: 150))
            view.hasVerticalScroller = true
            let fields = NSTextView(frame: view.bounds)
            fields.isEditable = false
            fields.isVerticallyResizable = true
            fields.textContainer?.widthTracksTextView = true
            fields.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            fields.string = text
            view.documentView = fields
            alert.accessoryView = view
        }
        alert.addButton(withTitle: L("取消"))
        alert.addButton(withTitle: L("允许一次"))
        let deadline = ProcessInfo.processInfo.systemUptime + 90
        let timer = Timer(timeInterval: 90, repeats: false) { _ in
            MainActor.assumeIsolated { if NSApp.modalWindow === alert.window { NSApp.abortModal() } }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn && ProcessInfo.processInfo.systemUptime < deadline
    }
}

private enum MCPRequestTools {
    static let tools = [
        MCPTool("requests_list", "Recent Usque requests. Only traffic handled by Usque is visible.", page) { store, args in
            try await store.requests.refresh()
            return try result(store.requests.rows, args)
        },
        MCPTool("connections_list", "List active Usque connections and IDs.", page) { store, args in
            try await store.requests.refresh()
            return try result(store.requests.rows.filter(\.active), args)
        },
        MCPTool("traffic_ranking", "Rank retained Usque requests by total bytes.", page.merging(
            ["by": ["type": "string", "enum": ["policy", "app", "domain"]] as [String: Any]]) { _, new in new }
        ) { store, args in
            try await store.requests.refresh()
            return try result(RequestRow.ranking(store.requests.rows, by: args["by"] as? String ?? "policy"), args)
        },
        MCPTool("connection_close", "Close one active Usque connection.", ["id": ["type": "string"]],
                required: ["id"], write: true) { store, args in
            guard let id = args["id"] as? String else { throw MCPError("Missing connection ID.") }
            try await store.requests.close(id)
            return ["accepted": true]
        }
    ]
    static let page: [String: Any] = [
        "limit": ["type": "integer", "minimum": 1, "maximum": 200],
        "offset": ["type": "integer", "minimum": 0, "maximum": 2000]
    ]
    static func result<T: Encodable>(_ rows: [T], _ args: [String: Any]) throws -> [String: Any] {
        let items = rows.dropFirst(args["offset"] as? Int ?? 0).prefix(args["limit"] as? Int ?? 50)
        return ["total": rows.count, "rows": try JSONSerialization.jsonObject(with: JSONEncoder().encode(Array(items)))]
    }
}
