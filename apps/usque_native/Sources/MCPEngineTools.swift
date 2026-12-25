import AppKit

/// Only project explicitly non-secret fields. The control protocol also carries
/// Keychain metadata, resolver URLs, enrollment callbacks and diagnostic evidence.
enum MCPEngineTools {
    private typealias JSON = [String: Any]
    private typealias Action = @MainActor (Store, JSON) async throws -> Any
    private static let string = ["type": "string"]
    private static let bool = ["type": "boolean"]
    private static let port: JSON = ["type": "integer", "minimum": 1, "maximum": 65535]
    private static func choice(_ values: [String]) -> JSON { ["type": "string", "enum": values] }

    static var tools: [MCPTool] {
        connectionTools + settingsTools + accountTools + diagnosticTools + subscriptionTools
    }

    private static func tool(_ name: String, _ description: String, _ properties: JSON = [:],
                             required: [String] = [], write: Bool = false,
                             run: @escaping Action) -> MCPTool {
        MCPTool(name, description, properties, required: required, write: write) { store, arguments in
            do {
                return try await run(store, arguments)
            } catch let error as MCPError { throw error }
            catch EngineError.rejected(let code) {
                // Engine.call accepts only compact uppercase codes, never the free-form message.
                throw MCPError("Engine rejected request (\(code)). Read current state before retrying.")
            } catch {
                throw MCPError("Engine response unavailable. Check current state before retrying.")
            }
        }
    }

    private static func label(_ raw: String) -> String {
        guard !raw.contains("://"), !raw.contains("?"), !raw.contains("@"),
              !raw.contains("/"), !raw.contains("="), !raw.contains("#"),
              !raw.contains(where: { $0.isNewline }) else { return "[redacted]" }
        return raw
    }

    private static func name(_ args: JSON) throws -> String {
        guard let input = args["name"] as? String else { throw MCPError("Missing name.") }
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...64).contains(value.count), label(value) == value else { throw MCPError("Invalid display name.") }
        return value
    }

    private static func decoded(_ number: Int, _ values: [String]) -> String {
        (1...values.count).contains(number) ? values[number - 1] : "unknown"
    }

    @MainActor private static func engine(_ store: Store) throws -> Engine {
        guard store.ready, !store.starting, let engine = store.engine else { throw MCPError("Engine not ready.") }
        return engine
    }

    private static let modes = ["connect_ip", "l4"]
    private static let transports = ["auto", "http3", "http2"]
    private static let families = ["auto", "prefer_ipv4", "prefer_ipv6", "ipv4_only", "ipv6_only"]

    @MainActor private static func status(_ store: Store) -> JSON {
        let session = store.session, stats = session.stats
        let phases = ["disconnected", "preparing", "connecting_http3", "connecting_http2", "connected",
                      "degraded", "reconnecting", "disconnecting", "unknown", "error"]
        let listeners: [JSON] = session.raw.messages(15).map {
            ["kind": decoded($0.int(1), ["tun", "socks5", "http", "system_proxy"]),
             "phase": decoded($0.int(2), ["disabled", "preparing", "active", "degraded", "reconnecting", "error"]),
             "listeners": $0.strings(3).map(label)]
        }
        return ["ready": store.ready, "starting": store.starting, "busy": store.busy,
                "system_proxy": store.systemProxyOn, "policy_active": store.policies.active,
                "proxy_recovery_pending": store.proxyRecoveryPending, "outbound": store.modeTitle,
                "owns_engine": store.host.ownsProcess, "active_account_id": store.accountID,
                "phase": decoded(session.phase, phases), "connected": session.connected,
                "needs_network_recovery": session.needsNetworkRecovery,
                "kill_switch": decoded(session.raw.int(9), ["not_applicable", "inactive", "active", "unknown", "error"]),
                "mode": decoded(session.tunnelMode?.rawValue ?? 0, modes), "transport": session.transportLabel,
                "frontends": listeners, "exit_ipv4": session.exit.string(1), "exit_ipv6": session.exit.string(2),
                "connected_seconds": stats.int(1), "bytes_sent": stats.int(2), "bytes_received": stats.int(3),
                "upload_bytes_per_second": stats.int(4), "download_bytes_per_second": stats.int(5)]
    }

    private static var connectionTools: [MCPTool] {
        [
            tool("warp_status", "Latest native WARP session, listeners, kill switch and byte counters.") { store, _ in
                status(store)
            },
            tool("network_mode_set", "Set WARP and macOS system proxy. WARP alone requires TUN. System proxy uses local routing rules and blocks company domains without WARP. May reconnect or request macOS permission.",
                 ["warp": bool, "system_proxy": bool], required: ["warp", "system_proxy"], write: true) { store, args in
                guard let warp = args["warp"] as? Bool, let proxy = args["system_proxy"] as? Bool else {
                    throw MCPError("Both switch states are required.")
                }
                try await store.changeMode(warp: warp, systemProxy: proxy)
                return status(store)
            },
            tool("warp_connect", "Enable WARP. Uses global TUN unless rule-based system proxy is already enabled.", write: true) { store, _ in
                try await store.changeMode(warp: true, systemProxy: store.proxyManaged)
                return status(store)
            },
            tool("warp_disconnect", "Disconnect WARP while keeping rule-based system proxy running.", write: true) { store, _ in
                try await store.changeMode(warp: false, systemProxy: store.proxyManaged)
                return status(store)
            },
            tool("warp_recover_network", "Retry macOS network cleanup only after unconfirmed recovery.", write: true) { store, _ in
                try await store.performChecked { client in
                    guard store.session.needsNetworkRecovery else { throw MCPError("Recovery is not pending.") }
                    try await store.sendConnectionRequest(client, stop: true)
                }
                return status(store)
            }
        ]
    }

    private static let switches: [(String, Setting)] = [
        ("tun", .tun), ("socks5", .socks), ("http", .http), ("system_proxy", .system),
        ("chain_exit", .chain), ("kill_switch", .kill), ("auto_connect", .auto)
    ]
    private static let selectors: [(String, Setting, [String])] = [
        ("mode", .dataPlane, modes), ("transport", .transport, transports), ("ip_policy", .family, families)
    ]
    private static let numbers: [(String, Setting)] = [("socks5_port", .socksPort), ("http_port", .httpPort), ("mtu", .mtu)]

    private static var settingsTools: [MCPTool] {
        var schema: JSON = ["socks5_port": port, "http_port": port,
                            "mtu": ["type": "integer", "minimum": 1280, "maximum": 9000]]
        for (key, _) in switches where key != "system_proxy" { schema[key] = bool }
        for (key, _, values) in selectors { schema[key] = choice(values) }
        return [
            tool("warp_profile", "Read saved shared WARP settings without Keychain access.") { store, _ in
                let list = try await Store.readProfiles(engine(store))
                guard let saved = list.message(4) ?? list.messages(1).first(where: { $0.string(1) == list.string(2) }) else {
                    throw EngineError.invalidResponse
                }
                return ["account_id": list.string(2), "saved": settings(saved)] as JSON
            },
            tool("warp_profile_application", "Compare saved and applied settings. May synchronize account tier from Keychain.", write: true) { store, _ in
                let client = try engine(store)
                guard let state = try await client.call(42).message(22), let saved = state.message(5) else {
                    throw EngineError.invalidResponse
                }
                var result = receipt(state)
                result["account_id"] = saved.string(1)
                result["saved"] = settings(saved)
                result["applied"] = state.message(6).map(settings)
                return result
            },
            tool("warp_profile_update", "Patch shared WARP settings. May reconnect or change macOS routing. Use network_mode_set for system proxy. Ports affect all existing addresses.", schema, write: true) { store, args in
                let managed = ["tun", "http", "socks5", "http_port", "socks5_port", "kill_switch"]
                guard !store.changingMode, args["system_proxy"] == nil,
                      !store.systemProxyOn || !managed.contains(where: { args[$0] != nil }),
                      args["http_port"] as? Int != 1090, args["socks5_port"] as? Int != 1090 else {
                    throw MCPError("Reserved listener or managed setting. Use network_mode_set to change modes.")
                }
                return try await change(store) { try editProfile($0, args, store.caps, store.session) }
            },
            tool("warp_dns", "Read shared DNS settings and current resolver source. Resolver URLs and DoH paths are withheld.") { store, _ in
                _ = try engine(store)
                return dns(store)
            },
            tool("warp_dns_update", "Configure one shared DNS scope. For DoH/DoT supply server_name and optionally port, bootstrap IPs (required for direct), and DoH path. For tunnel/proxy supply IP servers as needed.", dnsSchema,
                 required: ["scope", "mode"], write: true) { store, args in
                try await change(store) { try editDNS($0, args) }
            },
            tool("warp_routes", "Read shared engine rules and direct routing exclusions. Separate from policy groups.") { store, _ in
                _ = try engine(store)
                let profile = store.profile, routing = profile.message(25) ?? Wire()
                let rules = routing.messages(1).map {
                    ["id": $0.string(1), "kind": $0.string(2), "target": $0.string(3), "action": $0.string(4)]
                }
                return ["rules": rules, "ads_enabled": routing.int(2) == 1, "geo_direct_countries": profile.strings(16),
                        "split_exclusions": profile.strings(10), "bypass_domains": profile.strings(23)] as JSON
            },
            tool("warp_route_add", "Append a shared engine rule for all WARP accounts.",
                 ["kind": choice(["domain", "cidr"]), "target": string, "action": choice(["proxy", "direct", "reject"])],
                 required: ["kind", "target", "action"], write: true) { store, args in
                let target = (args["target"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !target.isEmpty, !target.contains("://"), !target.contains("@"), !target.contains("?") else {
                    throw MCPError("Expected domain or IP/CIDR.")
                }
                let id = UUID().uuidString.lowercased()
                let rule = Wire().setting(1, id).setting(2, args["kind"] as? String ?? "")
                    .setting(3, target).setting(4, args["action"] as? String ?? "")
                var result = try await change(store) { active in
                    let routing = active.message(25) ?? Wire()
                    return (active.setting(25, routing.appending(1, rule)), ["routing"])
                }
                result["rule_id"] = id
                return result
            },
            tool("warp_route_delete", "Delete one shared WARP engine rule by ID.", ["rule_id": string],
                 required: ["rule_id"], write: true) { store, args in
                try await change(store) { active in
                    let routing = active.message(25) ?? Wire()
                    let rules = routing.messages(1)
                    let keep = rules.filter { $0.string(1) != args["rule_id"] as? String }
                    guard keep.count == rules.count - 1 else { throw MCPError("Rule not found or ambiguous.") }
                    let next = keep.reduce(routing.removing(1)) { $0.appending(1, $1) }
                    return (active.setting(25, next), ["routing"])
                }
            }
        ]
    }

    private static func settings(_ profile: Wire) -> JSON {
        var result: JSON = ["socks5_listeners": profile.message(13)?.strings(1).map(label) ?? [],
                            "http_listeners": profile.message(13)?.strings(2).map(label) ?? []]
        for (key, field) in switches { result[key] = field.value(in: profile) == 1 }
        for (key, field, values) in selectors { result[key] = decoded(field.value(in: profile), values) }
        for (key, field) in numbers { result[key] = field.value(in: profile) }
        return result
    }

    private static func receipt(_ state: Wire) -> JSON {
        var result: JSON = ["apply_status": decoded(state.int(7), ["not_required", "applying", "applied", "deferred", "failed", "unknown"]),
                            "deferred_fields": state.strings(8)]
        if state.has(10) { result["persisted"] = state.int(10) == 1 }
        return result
    }

    @MainActor private static func change(_ store: Store, edit: (Wire) throws -> (Wire, [String])) async throws -> JSON {
        guard store.editable else { throw MCPError("Engine settings not editable.") }
        return try await store.performChecked { client in
            let active = try Store.editableProfile(store.catalog, accountID: store.accountID)
            let (next, fields) = try edit(active)
            guard !fields.isEmpty, next.string(1) == store.accountID else { throw MCPError("No settings supplied or account changed.") }
            let state = try await Store.saveNetworkSettings(client, profile: next, fields: fields)
            guard !state.has(10) || state.int(10) == 1 else { throw MCPError("Settings not saved. Refresh before retrying.") }
            var result = receipt(state)
            result["requested_fields"] = fields
            return result
        }
    }

    private static func editProfile(_ active: Wire, _ args: JSON, _ caps: Wire, _ session: Session) throws -> (Wire, [String]) {
        var changes: [Setting: Int] = [:]
        for (key, field) in switches {
            if let value = args[key] as? Bool { changes[field] = value ? 1 : 0 }
        }
        for (key, field, values) in selectors {
            if let value = args[key] as? String, let index = values.firstIndex(of: value) { changes[field] = index + 1 }
        }
        for (key, field) in numbers {
            if let value = args[key] as? Int {
                guard (field.isPort ? 1...65535 : 1280...9000).contains(value) else { throw MCPError("Invalid port or MTU.") }
                changes[field] = value
            }
        }
        func enabled(_ field: Setting) -> Bool { (changes[field] ?? field.value(in: active)) == 1 }
        if changes[.http] == 0 && changes[.system] == nil && enabled(.system) { changes[.system] = 0 }
        if enabled(.system) && !enabled(.http) { throw MCPError("System proxy requires HTTP.") }
        if enabled(.kill) && !enabled(.tun) { throw MCPError("Kill switch requires TUN.") }
        if changes[.chain] == 1 && active.message(22) == nil { throw MCPError("Configure the chain exit first.") }
        for (field, flag) in [(Setting.tun, 1), (.socks, 2), (.http, 3), (.system, 4), (.kill, 1)] {
            if changes[field] == 1 && caps.int(flag) != 1 { throw MCPError("Requested frontend is unavailable.") }
        }
        if let mode = changes[.dataPlane], mode != Setting.dataPlane.value(in: active),
           !session.connected && ![1, 10].contains(session.phase) { throw MCPError("Wait for the connection to settle.") }
        if (changes[.dataPlane] ?? Setting.dataPlane.value(in: active)) == TunnelMode.l4.rawValue {
            guard changes[.transport] == nil else { throw MCPError("L4 uses HTTP/3. Transport is for CONNECT-IP only.") }
            if changes[.dataPlane] != nil || changes[.tun] == 1 {
                guard caps.int(26) == 1, caps.int(28) == 1, !enabled(.tun) || caps.int(27) == 1 else {
                    throw MCPError("L4 is unsupported with these frontends.")
                }
            }
        }
        var next = active
        for (key, value) in changes { next = try key.edit(next, to: value) }
        return (next, changes.keys.map(\.rawValue).sorted())
    }

    private static let tunnelDNS = ["tunnel", "local", "system"]
    private static let proxyDNS = ["remote", "local", "system", "edge"]
    private static let warpDNS = ["plain", "doh", "dot"]
    private static let directDNS = ["system", "doh", "dot"]
    private static let dnsSchema: JSON = [
        "scope": choice(["tunnel", "proxy", "warp", "direct"]),
        "mode": choice(["tunnel", "local", "system", "remote", "edge", "plain", "doh", "dot"]),
        "servers": ["type": "array", "items": string, "maxItems": 8],
        "server_name": string, "doh_path": string, "port": port,
        "bootstrap_ips": ["type": "array", "items": string, "maxItems": 8]
    ]

    @MainActor private static func dns(_ store: Store) -> JSON {
        let profile = store.profile, proxy = profile.message(13) ?? Wire()
        func resolver(_ field: Int, _ modes: [String]) -> JSON {
            let resolver = profile.message(field) ?? Wire()
            return ["mode": decoded(resolver.int(1), modes), "server_name": label(resolver.string(2)),
                    "bootstrap_ips": resolver.strings(4), "port": resolver.int(5)]
        }
        var result: JSON = [
            "tunnel": ["mode": decoded(profile.int(14), tunnelDNS), "servers": profile.strings(8)] as JSON,
            "proxy": ["mode": decoded(proxy.int(5), proxyDNS), "servers": proxy.strings(6)] as JSON,
            "warp": resolver(24, warpDNS), "direct": resolver(17, directDNS)
        ]
        if let current = SessionDNS(session: store.session, account: store.current) {
            result["live"] = ["source": String(describing: current.source), "mode": String(describing: current.mode),
                              "tunnel": current.tunnel, "policy_unavailable": current.policyUnavailable,
                              "servers": current.servers.filter(isIP)] as JSON
        }
        return result
    }

    private static func isIP(_ value: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        return !value.utf8.contains(0) && (inet_pton(AF_INET, value, &v4) == 1 || inet_pton(AF_INET6, value, &v6) == 1)
    }

    private static func editDNS(_ profile: Wire, _ args: JSON) throws -> (Wire, [String]) {
        let scope = args["scope"] as? String ?? "", mode = args["mode"] as? String ?? ""
        let modes = ["tunnel": tunnelDNS, "proxy": proxyDNS, "warp": warpDNS, "direct": directDNS]
        guard let index = modes[scope]?.firstIndex(of: mode) else { throw MCPError("Invalid DNS mode for scope.") }
        if scope == "tunnel" || scope == "proxy" {
            let proxy = scope == "proxy", prefix = proxy ? "proxy." : ""
            guard Set(args.keys).isSubset(of: ["scope", "mode", "servers"]) else { throw MCPError("Unexpected resolver options.") }
            var next = (proxy ? profile.message(13) ?? Wire() : profile).setting(proxy ? 5 : 14, index + 1)
            var fields = [prefix + "dns_mode"]
            if let servers = args["servers"] as? [String] {
                guard (1...8).contains(servers.count), servers.allSatisfy(isIP) else { throw MCPError("Expected 1–8 DNS IPs.") }
                let field = proxy ? 6 : 8
                next = servers.reduce(next.removing(field)) { $0.appending(field, $1) }
                fields.append(prefix + "dns_servers")
            }
            return (proxy ? profile.setting(13, next) : next, fields)
        }
        var resolver = Wire().setting(1, index + 1)
        if index == 0 {
            guard args.count == 2 else { throw MCPError("Plain or system DNS takes no resolver options.") }
        } else {
            let ips = args["bootstrap_ips"] as? [String] ?? []
            let port = args["port"] as? Int ?? (mode == "doh" ? 443 : 853)
            guard args["servers"] == nil, let host = args["server_name"] as? String, !host.isEmpty, label(host) == host,
                  ips.count <= 8, ips.allSatisfy(isIP), scope != "direct" || !ips.isEmpty, (1...65535).contains(port),
                  mode == "doh" || args["doh_path"] == nil else { throw MCPError("Invalid encrypted DNS options.") }
            resolver = resolver.setting(2, host).setting(5, port)
            if mode == "doh" { resolver = resolver.setting(3, args["doh_path"] as? String ?? "/dns-query") }
            for ip in ips { resolver = resolver.appending(4, ip) }
        }
        return (profile.setting(scope == "warp" ? 24 : 17, resolver), [scope + "_dns"])
    }

    private static func accounts(_ catalog: Wire) -> JSON {
        let identities = catalog.messages(3)
        let rows: [JSON] = catalog.messages(1).map { profile in
            let id = profile.string(1)
            var item: JSON = ["account_id": id, "name": label(profile.string(2)), "active": catalog.string(2) == id]
            if let state = identities.first(where: { $0.string(1) == id }) {
                item["registration"] = decoded(state.int(2), ["ready", "missing", "invalid", "locked"])
                item["license"] = decoded(state.int(3), ["free", "plus", "unknown", "cleanup_pending", "not_applicable"])
                item["provider"] = decoded(state.int(6), ["consumer", "zero_trust"])
            }
            return item
        }
        return ["accounts": rows, "active_account_id": catalog.string(2)]
    }

    private static var accountTools: [MCPTool] {
        let id: JSON = ["account_id": string]
        let named: JSON = ["account_id": string, "name": string]
        return [
            tool("warp_accounts", "List non-secret WARP account metadata without accessing Keychain.") { store, _ in
                accounts(try await Store.readProfiles(engine(store)))
            },
            tool("warp_account_check", "Check account registration and license states. May prompt for Keychain access.", write: true) { store, _ in
                try await store.performChecked { client in
                    guard let list = try await client.call(11).message(12) else { throw EngineError.invalidResponse }
                    return accounts(list)
                }
            },
            tool("warp_account_create", "Create a new unregistered account without switching. For interactive enrollment use warp_enroll_zero_trust.",
                 ["name": string], required: ["name"], write: true) { store, args in
                let newID = UUID().uuidString.lowercased(), display = try name(args)
                try await store.performChecked { client in
                    guard let shared = store.catalog.message(4) else { throw EngineError.invalidResponse }
                    let profile = shared.setting(1, newID).setting(2, display)
                    guard try await client.call(15, Wire().setting(1, profile)).message(13)?.string(1) == newID else {
                        throw EngineError.invalidResponse
                    }
                }
                guard store.profiles.contains(where: { $0.string(1) == newID }) else { throw EngineError.invalidResponse }
                return ["account_id": newID, "name": display]
            },
            tool("warp_account_rename", "Rename a WARP account.", named, required: ["account_id", "name"], write: true) { store, args in
                let display = try name(args)
                return try await mutateAccount(store, args, 46, display)
            },
            tool("warp_account_switch", "Select an account while disconnected.", id, required: ["account_id"], write: true) { store, args in
                try await mutateAccount(store, args, 17)
            },
            tool("warp_account_delete", "Permanently delete a non-active account and shared credentials. May unbind a paid license. Supply the exact current name.",
                 named, required: ["account_id", "name"], write: true) { store, args in
                try await mutateAccount(store, args, 16, args["name"] as? String ?? "")
            },
            tool("warp_enroll_zero_trust", "Request native sign-in for a new account, or pass the active unregistered account_id. Complete consent and authentication in Usque.", id, write: true) { store, args in
                let account = args["account_id"] as? String ?? ""
                try await store.performChecked { client in
                    if args["account_id"] != nil {
                        guard account == store.accountID,
                              let list = try await client.call(11).message(12), list.string(2) == account,
                              list.messages(3).contains(where: { $0.string(1) == account && $0.int(2) == 2 }) else {
                            throw MCPError("Select an unregistered account first.")
                        }
                    }
                }
                guard store.enrollmentRequest == nil, account.isEmpty || account == store.accountID,
                      let window = NSApp?.windows.first(where: { $0.identifier?.rawValue == "UsqueNativeMain" || $0.title == "Usque Native" }),
                      window.attachedSheet == nil else { throw MCPError("Open the main window and close any active sheet.") }
                store.section = .accounts
                store.enrollmentRequest = account
                window.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                return ["status": "native_sign_in_requested"]
            }
        ]
    }

    @MainActor private static func mutateAccount(_ store: Store, _ args: JSON, _ field: Int, _ display: String = "") async throws -> JSON {
        let id = args["account_id"] as? String ?? ""
        try await store.performChecked { client in
            guard let profile = store.profiles.first(where: { $0.string(1) == id }) else { throw MCPError("Account not found.") }
            if field == 16 {
                guard id != store.accountID, store.profiles.count > 1, !display.isEmpty,
                      display == profile.string(2), label(display) == display else {
                    throw MCPError("Only a non-active account matching its confirmed name can be deleted.")
                }
            }
            if field == 17 && (store.session.canStop || store.session.phase == 8) { throw MCPError("Disconnect WARP first.") }
            var payload = Wire().setting(1, id)
            if field == 46 { payload = payload.setting(2, display) }
            guard try await client.call(field, payload).has(10) else { throw EngineError.invalidResponse }
        }
        let current = store.profiles.first(where: { $0.string(1) == id })
        guard (field == 16 && current == nil) || (field == 17 && store.accountID == id)
              || (field == 46 && current?.string(2) == display) else { throw EngineError.invalidResponse }
        return accounts(store.catalog)
    }

    private static var diagnosticTools: [MCPTool] {
        [
            tool("warp_diagnostics", "Read the latest diagnostic checks and L4 stage timings without raw evidence.") { store, _ in
                guard let run = try await engine(store).call(38).message(19) else { throw EngineError.invalidResponse }
                var result = diagnostics(run)
                if let timings = store.session.l4Timings {
                    var stages: JSON = [:]
                    for (key, stage) in [("dns", timings.dns), ("queue", timings.queue), ("connect", timings.connect)] {
                        if let stage {
                            stages[key] = ["samples": stage.samples, "first_us": stage.firstUS, "latest_us": stage.latestUS,
                                           "max_us": stage.maxUS, "average_us": stage.averageUS] as JSON
                        }
                    }
                    result["l4"] = stages
                }
                return result
            },
            tool("warp_diagnostics_start", "Start standard network diagnostics. Poll warp_diagnostics.", write: true) { store, _ in
                try await diagnosticAction(store, cancel: nil)
            },
            tool("warp_diagnostics_cancel", "Cancel the specified active diagnostic session.", ["session_id": string],
                 required: ["session_id"], write: true) { store, args in
                try await diagnosticAction(store, cancel: args["session_id"] as? String ?? "")
            }
        ]
    }

    @MainActor private static func diagnosticAction(_ store: Store, cancel: String?) async throws -> JSON {
        try await store.performChecked { client in
            guard store.caps.int(17) == 1, let run = try await client.call(38).message(19) else {
                throw MCPError("Diagnostics unavailable.")
            }
            let active = (1...3).contains(run.int(2))
            guard cancel == nil ? !active : active && cancel == run.string(1) && cancel != "" else {
                throw MCPError("Check current diagnostics session before retrying.")
            }
            let payload = cancel.map { Wire().setting(1, $0) } ?? Wire().setting(1, 1)
            guard let next = try await client.call(cancel == nil ? 36 : 37, payload).message(19) else {
                throw EngineError.invalidResponse
            }
            store.diagnostic = next
            return diagnostics(next)
        }
    }

    private static func diagnostics(_ run: Wire) -> JSON {
        let findings = run.messages(8).map {
            ["check": label($0.string(1)), "state": decoded($0.int(3), ["pending", "running", "passed", "warning", "failed", "skipped", "cancelled"])]
        }
        return ["session_id": run.string(1), "progress_percent": run.int(7), "checks": findings,
                "state": decoded(run.int(2), ["pending", "running", "cancelling", "completed", "failed", "cancelled"])]
    }

    // Engine list and network-settings-state calls can sync a missing consumer
    // entitlement from Keychain into configuration. Both require approval.
    private static var subscriptionTools: [MCPTool] {
        let subscription: JSON = ["subscription_id": string]
        let versioned: JSON = ["subscription_id": string, "revision": string]
        let source: JSON = ["name": string, "url": string, "auto_refresh": choice(EndpointRefresh.allCases.map(\.rawValue))]
        let endpoint: JSON = ["subscription_id": string, "endpoint_id": string]
        let versionKeys = ["subscription_id", "revision"]
        return [
            tool("warp_subscriptions", "List WARP subscriptions. Include subscription_id to list its endpoints. May synchronize account tier from Keychain.",
                 subscription, write: true) { store, args in
                try await store.performChecked { client in
                    let latest = try await catalog(store, client)
                    let requested = args["subscription_id"] as? String
                    if let requested, !latest.subscriptions.contains(where: { $0.id == requested }) {
                        throw MCPError("Subscription not found.")
                    }
                    return summary(latest, include: requested)
                }
            },
            tool("warp_subscription_add", "Add and download a trusted HTTPS endpoint list for the current account tier. URL is stored locally.",
                 source, required: ["name", "url"], write: true) { store, args in
                try await subscriptionAction(store, args) { data, _ in
                    guard let tier = data.activeAccountTier else { throw MCPError("Check active account registration first.") }
                    return .add(name: try name(args), url: try subscriptionURL(args), tier: tier, refresh: refresh(args) ?? .off)
                }
            },
            tool("warp_subscription_update", "Update a non-active WARP subscription using its current revision. Omitted fields are preserved.",
                 source.merging(versioned) { _, new in new }, required: versionKeys, write: true) { store, args in
                try await subscriptionAction(store, args) { data, _ in
                    let old = try editableSource(data, args)
                    guard args.count > 2 else { throw MCPError("No subscription changes supplied.") }
                    return .update(old, name: args["name"] == nil ? old.name : try name(args),
                                   url: args["url"] == nil ? old.url : try subscriptionURL(args),
                                   tier: old.accountTier, refresh: refresh(args) ?? old.autoRefresh)
                }
            },
            tool("warp_subscription_delete", "Delete a non-active WARP endpoint subscription and its endpoints.",
                 versioned, required: versionKeys, write: true) { store, args in
                try await subscriptionAction(store, args) { data, _ in .delete(try editableSource(data, args)) }
            },
            tool("warp_subscription_refresh", "Download the current WARP endpoint subscription again.",
                 subscription, required: ["subscription_id"], write: true) { store, args in
                try await subscriptionAction(store, args) { data, _ in .refresh(try sourceForID(data, args)) }
            },
            tool("warp_endpoint_pin", "Pin or unpin a WARP subscription endpoint.",
                 endpoint.merging(["pinned": bool]) { _, new in new }, required: ["subscription_id", "endpoint_id", "pinned"], write: true) { store, args in
                try await subscriptionAction(store, args) { data, id in
                    let source = try sourceForID(data, args)
                    guard let target = source.endpoints.first(where: { $0.id == id }) ?? source.retainedMissingEndpoint,
                          target.id == id, let pinned = args["pinned"] as? Bool else { throw MCPError("Invalid endpoint or pin state.") }
                    return .pin(source, target, pinned)
                }
            },
            tool("warp_endpoint_select", "Switch WARP endpoint. May reconnect. Zero Trust requires an organization-approved endpoint and zero_trust_risk_acknowledged=true.",
                 endpoint.merging(["zero_trust_risk_acknowledged": bool, "revision": string]) { _, new in new },
                 required: versionKeys + ["endpoint_id"], write: true) { store, args in
                try await subscriptionAction(store, args) { data, id in
                    let source = try sourceForID(data, args)
                    guard source.accountTier == data.activeAccountTier, let endpoint = source.endpoints.first(where: { $0.id == id }) else {
                        throw MCPError("Endpoint unavailable or incorrect account tier.")
                    }
                    return .select(source, endpoint, acknowledged: args["zero_trust_risk_acknowledged"] as? Bool == true)
                }
            },
            tool("warp_endpoint_deactivate", "Restore default WARP access for the specified active subscription. May reconnect.",
                 endpoint, required: ["subscription_id", "endpoint_id"], write: true) { store, args in
                try await subscriptionAction(store, args) { data, id in
                    guard data.activeSubscriptionID == args["subscription_id"] as? String, data.activeEndpointID == id else {
                        throw MCPError("Active endpoint changed. Refresh subscriptions.")
                    }
                    return .deactivate
                }
            }
        ]
    }

    private static func refresh(_ args: JSON) -> EndpointRefresh? {
        (args["auto_refresh"] as? String).flatMap(EndpointRefresh.init(rawValue:))
    }

    private static func subscriptionURL(_ args: JSON) throws -> String {
        guard let value = (args["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              value.utf8.count <= 2048, let parsed = URLComponents(string: value),
              parsed.scheme?.lowercased() == "https", parsed.host?.isEmpty == false, parsed.user == nil,
              parsed.password == nil, parsed.fragment == nil else { throw MCPError("Invalid HTTPS subscription URL.") }
        return value
    }

    private static func sourceForID(_ data: EndpointCatalog, _ args: JSON) throws -> EndpointSource {
        guard let source = data.subscriptions.first(where: { $0.id == args["subscription_id"] as? String }),
              !data.refreshingIDs.contains(source.id),
              args["revision"] == nil || source.revision == args["revision"] as? String else {
            throw MCPError("Subscription missing, changed or refreshing. Refresh list first.")
        }
        return source
    }

    private static func editableSource(_ data: EndpointCatalog, _ args: JSON) throws -> EndpointSource {
        let source = try sourceForID(data, args)
        guard source.id != data.activeSubscriptionID else { throw MCPError("Deactivate the subscription first.") }
        return source
    }

    @MainActor private static func catalog(_ store: Store, _ client: Engine) async throws -> EndpointCatalog {
        guard store.caps.int(60) == 1 else { throw MCPError("Engine does not support WARP subscriptions.") }
        let latest = try await EndpointCatalog.run(.list, on: client)
        guard latest.activeAccountID == store.accountID else { throw MCPError("Account changed. Refresh list first.") }
        return latest
    }

    @MainActor private static func subscriptionAction(_ store: Store, _ args: JSON,
            command: (EndpointCatalog, String) throws -> EndpointCommand) async throws -> JSON {
        try await store.performChecked { client in
            let latest = try await catalog(store, client)
            let action = try command(latest, args["endpoint_id"] as? String ?? "")
            let updated = try await EndpointCatalog.run(action, on: client)
            guard updated.activeAccountID == latest.activeAccountID else { throw EngineError.invalidResponse }
            return summary(updated, include: nil)
        }
    }

    private static func summary(_ data: EndpointCatalog, include id: String?) -> JSON {
        let sources: [JSON] = data.subscriptions.map { source in
            var row: JSON = ["subscription_id": source.id, "name": label(source.name), "revision": source.revision,
                             "tier": source.accountTier.rawValue, "auto_refresh": source.autoRefresh.rawValue,
                             "endpoint_count": source.endpoints.count, "skipped_lines": source.skippedLineCount,
                             "refreshing": data.refreshingIDs.contains(source.id), "refresh_failed": source.lastRefreshError != nil]
            row["last_refresh_unix_seconds"] = source.lastRefreshed?.timeIntervalSince1970
            row["selected_endpoint_id"] = source.selectedEndpointID
            if source.id == id {
                let all = source.endpoints + (source.retainedMissingEndpoint.map { [$0] } ?? [])
                row["endpoints"] = all.map { endpoint -> JSON in
                    var item: JSON = ["endpoint_id": endpoint.id, "host": endpoint.host, "pinned": endpoint.pinned,
                                      "removed_upstream": endpoint.id == source.retainedMissingEndpoint?.id]
                    item["port"] = endpoint.port
                    return item
                }
            }
            return row
        }
        var result: JSON = ["subscriptions": sources]
        result["active_account_id"] = data.activeAccountID
        result["active_tier"] = data.activeAccountTier?.rawValue
        result["active_subscription_id"] = data.activeSubscriptionID
        result["active_endpoint_id"] = data.activeEndpointID
        result["apply_status"] = data.applyStatus
        return result
    }
}
