import Foundation

@MainActor enum MCPPolicyTools {
    private typealias Object = [String: Any]
    private typealias Operation = @MainActor (PolicyCenter, Object) async throws -> Any

    nonisolated static var tools: [MCPTool] {
        let string = ["type": "string"], boolean = ["type": "boolean"], integer = ["type": "integer"]
        let page: Object = ["query": string, "offset": ["type": "integer", "minimum": 0],
                            "limit": ["type": "integer", "minimum": 1, "maximum": 200]]
        let id = ["id": string]
        let port = ["type": "integer", "minimum": 1, "maximum": 65535] as Object
        return [
            MCPTool("policy_status", "Get local policy listener state, WARP readiness and snapshot counts.") { store, _ in
                status(store.policies)
            },
            change("policy_set_enabled", "Start or stop local HTTP/SOCKS5 on 127.0.0.1:1090. Starting also probes nodes.",
                   ["enabled": boolean], required: ["enabled"]) { center, args in
                guard let enabled = args["enabled"] as? Bool else { throw MCPError("Invalid enabled flag.") }
                if enabled != center.active {
                    if enabled { await center.enable() } else { center.disable() }
                }
                guard enabled == center.active else { throw MCPError("Policy listener state did not change.") }
                return status(center)
            },
            change("policy_sync_surge", "Replace local groups, selections and rules from Surge. Optionally import proxy nodes.",
                   ["include_nodes": boolean]) { center, args in
                let previous = center.library.imported
                await center.syncSurge(includeNodes: args["include_nodes"] as? Bool ?? false)
                guard center.library.imported != previous else { throw MCPError("Surge import failed.") }
                return status(center)
            },
            MCPTool("policy_feeds", "List feed IDs, update schedules and node counts. URLs are private.") { store, _ in
                store.policies.library.feeds.map(feedInfo)
            },
            change("policy_save_feed", "Fetch and add a trusted HTTPS subscription (name, url, daily defaults true). Supply id to edit.",
                   ["id": string, "name": string, "url": string, "daily": boolean]) { center, args in
                try await saveFeed(center, args)
            },
            change("policy_refresh_feed", "Reload a feed by id. Refreshing a Surge feed also replaces groups, selections and rules.",
                   id, required: ["id"]) { center, args in
                let old = try feed(center, args)
                await center.refresh(old)
                guard let next = center.library.feeds.first(where: { old.url == nil ? $0.url == nil : $0.id == old.id }),
                      old.updated != next.updated else { throw MCPError("Feed refresh failed.") }
                return feedInfo(next)
            },
            change("policy_remove_feed", "Remove a feed and its nodes. Dependent routes may stop working.",
                   id, required: ["id"]) { center, args in
                let old = try feed(center, args)
                await center.remove(old)
                guard !center.library.feeds.contains(where: { $0.id == old.id }) else { throw MCPError("Feed removal failed.") }
                return ["removed": old.id.uuidString]
            },
            MCPTool("policy_nodes", "Search effective nodes by name or type. A negative latency_ms means timeout.", page) { store, args in
                let center = store.policies
                return try list(center.library.nodes, args, matches: { [$0.name, $0.type] }) { node in
                    var info: Object = ["name": label(node.name), "type": node.type, "supported": center.accepts(node),
                                        "testing": center.testing.contains(node.name)]
                    info["latency_ms"] = center.latency[node.name]
                    return info
                }
            },
            change("policy_measure", "Probe a supported node by name or all supported nodes via www.gstatic.com. May update live routes.",
                   ["name": string]) { center, args in
                let name = args["name"] as? String
                let nodes = center.supported.filter { name == nil || $0.name == name }
                guard !nodes.isEmpty else { throw MCPError("No matching supported nodes.") }
                await center.measure(name)
                let times = nodes.compactMap { center.latency[$0.name] }
                var result: Object = ["measured": times.count, "timeouts": times.filter { $0 < 0 }.count]
                if name != nil { result["latency_ms"] = times.first }
                return result
            },
            MCPTool("policy_groups", "Search groups by name. Shows selections, eligible options and resolved routes.", page) { store, args in
                let center = store.policies, routes = center.routes
                var result = try list(center.library.snapshot.groups, args, matches: { [$0.name] }) { group in
                    ["name": label(group.name), "type": group.type, "selected": label(group.selected),
                     "manual": group.type == "select" && group.name != "KNGROUP",
                     "options": group.options.filter { routes[$0] != nil }.map(label),
                     "resolved": (routes[group.name] ?? []).map(label)]
                }
                result["additional_nodes"] = center.additionalNodes.map(label)
                result["chains"] = center.chains.filter { center.chainProblem($0) == nil }.map(\.target)
                return result
            },
            change("policy_choose", "Set a manual group to an eligible option, additional node or chain target. KNGROUP is locked.",
                   ["group": string, "choice": string], required: ["group", "choice"]) { center, args in
                guard let group = center.library.snapshot.groups.first(where: { $0.name == args["group"] as? String }),
                      group.name != "KNGROUP", group.type == "select", let choice = args["choice"] as? String,
                      group.options.contains(choice) || center.additionalNodes.contains(choice) ||
                        center.chains.contains(where: { $0.target == choice && center.chainProblem($0) == nil }),
                      center.routes[choice] != nil else { throw MCPError("Invalid group or choice.") }
                await center.choose(group, choice)
                guard center.library.snapshot.groups.contains(where: { $0.name == group.name && $0.selected == choice })
                else { throw MCPError("Group selection failed.") }
                return ["selected": label(choice), "resolved": (center.routes[group.name] ?? []).map(label)] as Object
            },
            MCPTool("policy_rules", "Search rules by type, value or target. Set effective=false for the imported snapshot.",
                    page.merging(["effective": boolean]) { _, new in new }) { store, args in
                let center = store.policies
                let rules = args["effective"] as? Bool == false ? center.library.snapshot.rules : center.effectiveRules
                return try list(rules, args, matches: { [$0.type, $0.value, $0.target] }, format: ruleInfo)
            },
            MCPTool("policy_priorities", "List rows in match order and available targets. Supply id to include custom entries.",
                    id) { store, args in
                let center = store.policies, id = args["id"] as? String
                let rows = center.priorities.enumerated().filter { id == nil || $0.element.id == id }
                guard !rows.isEmpty else { throw MCPError("Unknown priority id.") }
                let items = rows.map { offset, row -> Object in
                    var info: Object = ["position": offset + 1, "id": row.id, "kind": row.kind.rawValue, "name": label(row.name),
                                        "enabled": row.enabled, "target": label(row.target), "count": center.priorityCounts[row.id, default: 0]]
                    if id != nil && row.kind == .user { info["entries"] = row.entries }
                    return info
                }
                return ["rows": items, "targets": center.outletOptions.map(label)] as Object
            },
            change("policy_save_priority", "Create a row with name, target and newline-separated domains/IPs/CIDRs, or edit by id. Position is 1-based. Empty target restores imported routing for editable built-ins.",
                   ["id": string, "name": string, "entries": string, "enabled": boolean, "target": string, "position": integer]) { center, args in
                try await savePriority(center, args)
            },
            change("policy_remove_priority", "Delete a user-created priority row.", id, required: ["id"]) { center, args in
                guard let id = args["id"] as? String, center.priorities.contains(where: { $0.id == id && $0.kind == .user })
                else { throw MCPError("Expected a user priority id.") }
                try await persist(center, center.priorities.filter { $0.id != id })
                return ["removed": id]
            },
            change("policy_reset_priorities", "Reset built-in order, switches and targets. Keep user rows.") { center, _ in
                try await persist(center, PriorityRow.reset(center.priorities))
                return status(center)
            },
            MCPTool("policy_preview", "Simulate matching a host or IP and port (default 443) without connecting to the destination.",
                    ["host": string, "port": port], required: ["host"]) { store, args in
                let center = store.policies, port = args["port"] as? Int ?? 443
                guard let host = args["host"] as? String, !host.isEmpty, (1...65535).contains(port),
                      let preview = try? await center.preview(host: host, port: port), center.effectiveRules.indices.contains(preview.index)
                else { throw MCPError("Unable to preview this destination.") }
                return ["rule": ruleInfo(center.effectiveRules[preview.index]), "target": label(preview.target),
                        "candidates": preview.candidates.map(label), "path": (preview.path ?? []).map(label),
                        "warp_ready": center.ports != PolicyPorts()] as Object
            },
            MCPTool("policy_chains", "List chains, usable group and node hops, and chain targets for priority rows.") { store, _ in
                let center = store.policies
                return ["chains": center.chains.map { chainInfo(center, $0) }, "groups": center.chainGroups.map(label),
                        "nodes": center.additionalNodes.map(label)] as Object
            },
            change("policy_save_chain", "Create a chain with name and ordered hops (direct 2–4, warp 1–4, mesh 0–3) or edit by id. Mesh uses a Tailscale proxy. Changing its endpoint clears old credentials.",
                   ["id": string, "name": string, "hops": ["type": "array", "items": string, "maxItems": 4],
                    "via": ["type": "string", "enum": ["direct", "warp", "mesh"]],
                    "peer_type": ["type": "string", "enum": ["http", "socks5"]], "peer_host": string,
                    "peer_port": port, "peer_username": string, "peer_password": string]) { center, args in
                try await saveChain(center, args)
            },
            change("policy_remove_chain", "Delete a saved chain by id.", id, required: ["id"]) { center, args in
                let old = try chain(center, args)
                await center.removeChain(old)
                guard !center.chains.contains(where: { $0.id == old.id }) else { throw MCPError("Chain removal failed.") }
                return ["removed": old.id.uuidString]
            },
            change("policy_test_chain", "Probe a saved chain by id and return its egress test result.", id, required: ["id"]) { center, args in
                let item = try chain(center, args)
                guard center.chainProblem(item) == nil else { throw MCPError("Invalid chain configuration.") }
                let ports = center.ports
                await center.testChain(item)
                guard ports == center.ports, let result = center.chainResults[item.target] else { throw MCPError("No chain probe result.") }
                return ["result": result]
            }
        ]
    }

    // PolicyCenter serializes writes and can save successfully before a live apply fails.
    nonisolated private static func change(_ name: String, _ description: String, _ properties: Object = [:],
                                           required: [String] = [], run: @escaping Operation) -> MCPTool {
        MCPTool(name, description, properties, required: required, write: true) { store, args in
            let center = store.policies
            guard !center.busy, !store.changingMode else { throw MCPError("Policy center is busy.") }
            if name == "policy_set_enabled" && store.systemProxyOn {
                throw MCPError("The system proxy manages this listener. Use network_mode_set.")
            }
            let active = center.active
            let output = try await run(center, args)
            if active && !center.active && name != "policy_set_enabled" {
                throw MCPError("Policy listener stopped. Check saved settings before retrying.")
            }
            return output
        }
    }

    private static func status(_ center: PolicyCenter) -> Object {
        let library = center.library
        var result: Object = ["active": center.active, "busy": center.busy, "warp_ready": center.ports != PolicyPorts(),
                              "feeds": library.feeds.count, "nodes": library.nodes.count, "groups": library.snapshot.groups.count,
                              "rules": library.snapshot.rules.count, "skipped": library.snapshot.skipped,
                              "effective_rules": center.effectiveRules.count, "priorities": center.priorities.count, "chains": center.chains.count]
        result["imported"] = library.imported?.ISO8601Format()
        return result
    }

    // Never encode a NodeFeed, ProxyNode or chain wholesale. Imported labels can also contain URLs.
    private static func label(_ value: String) -> String {
        guard !value.contains("://"), !value.contains("?"), !value.contains("="),
              !value.contains("@"), value.rangeOfCharacter(from: .controlCharacters) == nil else { return "[redacted]" }
        return value
    }

    private static func name(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 64, label(value) == value else {
            throw MCPError("Expected a plain name of 1...64 characters, without URLs or credentials.")
        }
        return value
    }

    private static func list<T>(_ items: [T], _ args: Object, matches: (T) -> [String], format: (T) -> Object) throws -> Object {
        let offset = args["offset"] as? Int ?? 0, limit = args["limit"] as? Int ?? 50
        guard offset >= 0, (1...200).contains(limit) else { throw MCPError("Expected offset >= 0 and limit 1...200.") }
        let query = args["query"] as? String ?? ""
        let result = query.isEmpty ? items : items.filter { matches($0).contains { label($0).localizedCaseInsensitiveContains(query) } }
        return ["total": result.count, "offset": offset, "items": result.dropFirst(min(offset, result.count)).prefix(limit).map(format)]
    }

    private static func feedInfo(_ feed: NodeFeed) -> Object {
        ["id": feed.id.uuidString, "name": label(feed.name), "surge": feed.url == nil,
         "daily": feed.daily, "nodes": feed.nodes.count, "updated": feed.updated.ISO8601Format()]
    }

    private static func feed(_ center: PolicyCenter, _ args: Object) throws -> NodeFeed {
        guard let id = UUID(uuidString: args["id"] as? String ?? ""), let match = center.library.feeds.first(where: { $0.id == id })
        else { throw MCPError("Unknown feed id.") }
        return match
    }

    private static func saveFeed(_ center: PolicyCenter, _ args: Object) async throws -> Object {
        let old = args["id"] == nil ? nil : try feed(center, args)
        if let old, old.url == nil { throw MCPError("Use Surge sync for this feed.") }
        let name = try name(args["name"] as? String ?? old?.name ?? "")
        let url = (args["url"] as? String ?? old?.url?.absoluteString).flatMap { URL(string: $0) }
        guard let url, url.scheme?.lowercased() == "https"
        else { throw MCPError("Expected a feed name (1...64 characters) and HTTPS URL.") }
        let id = old?.id ?? UUID()
        await center.subscribe(name: name, url: url, daily: args["daily"] as? Bool ?? old?.daily ?? true, replacing: id)
        guard let saved = center.library.feeds.first(where: { $0.id == id }), saved.updated != old?.updated
        else { throw MCPError("Could not fetch or save feed.") }
        return feedInfo(saved)
    }

    private static func ruleInfo(_ rule: PolicyRule) -> Object {
        var info: Object = ["type": rule.type, "value": label(rule.value), "target": label(rule.target)]
        info["row_id"] = rule.bucket
        return info
    }

    private static func persist(_ center: PolicyCenter, _ rows: [PriorityRow]) async throws {
        guard PriorityRow.valid(rows), await center.savePriorities(rows) else {
            throw MCPError("Could not apply priorities. Check row names and entries, then verify saved settings.")
        }
    }

    private static func savePriority(_ center: PolicyCenter, _ args: Object) async throws -> Object {
        var rows = center.priorities
        var row: PriorityRow
        let original: Int
        if let id = args["id"] as? String {
            guard let index = rows.firstIndex(where: { $0.id == id }) else { throw MCPError("Unknown priority id.") }
            original = index
            row = rows.remove(at: index)
        } else {
            original = rows.firstIndex { $0.kind == .custom } ?? 1
            row = .user(name: "", target: "", entries: "")
        }
        guard row.kind != .company, row.kind == .user || (args["name"] == nil && args["entries"] == nil),
              row.kind != .final || (args["position"] == nil && args["enabled"] == nil)
        else { throw MCPError("Protected priority fields cannot be changed.") }
        if let raw = args["name"] as? String { row.name = try name(raw) }
        if let entries = args["entries"] as? String { row.entries = entries }
        if let enabled = args["enabled"] as? Bool { row.enabled = enabled }
        if let target = args["target"] as? String {
            guard row.kind != .mesh, (target.isEmpty && row.kind != .user) || center.outletOptions.contains(target)
            else { throw MCPError("Invalid priority target.") }
            row.target = target
        }
        let position = args["position"] as? Int ?? (original + 1)
        guard position >= 2, position <= rows.count + (row.kind == .final ? 1 : 0) else {
            throw MCPError("Position must be between the company and FINAL rows.")
        }
        rows.insert(row, at: position - 1)
        try await persist(center, rows)
        return ["id": row.id, "position": position]
    }

    private static func chain(_ center: PolicyCenter, _ args: Object) throws -> ProxyChain {
        guard let id = UUID(uuidString: args["id"] as? String ?? ""), let item = center.chains.first(where: { $0.id == id })
        else { throw MCPError("Unknown chain id.") }
        return item
    }

    private static func chainInfo(_ center: PolicyCenter, _ item: ProxyChain) -> Object {
        var info: Object = ["id": item.id.uuidString, "target": item.target, "name": label(item.name),
                            "via": item.via.rawValue, "hops": item.hops.map(label), "valid": center.chainProblem(item) == nil]
        if item.via == .mesh {
            info["peer_type"] = item.peer.type
            info["peer_host"] = label(item.peer.host)
            info["peer_port"] = item.peer.port
            info["authenticated"] = !item.peer.username.isEmpty || !item.peer.password.isEmpty
        }
        info["last_test"] = center.chainResults[item.target]
        return info
    }

    private static func saveChain(_ center: PolicyCenter, _ args: Object) async throws -> Object {
        var item = args["id"] == nil ? ProxyChain() : try chain(center, args)
        if let raw = args["name"] as? String { item.name = try name(raw) }
        if let via = args["via"] as? String, let entry = ChainEntry(rawValue: via) { item.via = entry }
        if args["hops"] != nil {
            guard let hops = args["hops"] as? [String] else { throw MCPError("Expected an array of hop names.") }
            item.hops = hops
        }
        if item.via == .mesh {
            let old = item.peer
            item.peer.type = args["peer_type"] as? String ?? old.type
            item.peer.host = args["peer_host"] as? String ?? old.host
            item.peer.port = args["peer_port"] as? Int ?? old.port
            let changed = old != item.peer
            item.peer.username = args["peer_username"] as? String ?? (changed ? "" : old.username)
            item.peer.password = args["peer_password"] as? String ?? (changed ? "" : old.password)
        } else if args.keys.contains(where: { $0.hasPrefix("peer_") }) {
            throw MCPError("Peer settings require a mesh entry.")
        }
        guard center.chainProblem(item) == nil else { throw MCPError("Check chain name, entry, peer and ordered hops.") }
        guard await center.saveChain(item) else { throw MCPError("Could not apply chain. Verify saved settings.") }
        return chainInfo(center, item)
    }
}
