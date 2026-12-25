import Foundation

enum MCPNetworkTools {
    private static let appearances = ["system", "light", "dark"]
    private static let orders = ["added", "fastest", "slowest"]

    static var tools: [MCPTool] {
        meshTools + preferenceTools + siteTools + trafficTools + locationTools
    }

    private static var meshTools: [MCPTool] {
        [
            MCPTool("mesh_status", "Read Tailscale device, peer, probe and fixed routing settings. Exit nodes and subnet routes are unsupported.") { store, _ in
                let mesh = Mesh.shared
                var result: [String: Any] = [
                    "active": mesh.active, "connected": mesh.local != nil, "remembered": mesh.remembered,
                    "ssh": ["enabled": mesh.ssh.enabled, "state": mesh.ssh.rawValue,
                            "scope": "tailnet", "port": 22, "persistent": false] as [String: Any],
                    "status": mesh.message, "engine_owned": store.host.ownsProcess,
                    "routing": ["scope": "devices_only", "company_domains": "warp",
                                "exit_node_supported": false, "subnet_routes_supported": false] as [String: Any],
                    "peers": mesh.peers.map { device($0, mesh) }
                ]
                result["warp_share"] = [
                    "enabled": mesh.share.enabled, "state": mesh.share.rawValue, "persistent": false,
                    "scope": "company_domains_only", "port": 1091, "protocol": "http",
                    "address": mesh.share.enabled ? mesh.shareAddress : "", "requirement": mesh.shareRequirement,
                    "usage": mesh.shareUsage.mapValues { ["upload_bytes": $0.upload, "download_bytes": $0.download] }
                ] as [String: Any]
                if let local = mesh.local { result["local"] = device(local, mesh) }
                return result
            },
            MCPTool("mesh_verify_company_list", "Verify existing company domains against the local Surge Company.list cache. Records matching list provenance only. Does not change routes, selections or enable sharing.", write: true) { store, _ in
                guard await store.policies.verifyCompanyList() else {
                    throw MCPError("No migration needed or local Company.list could not be verified.")
                }
                return ["verified": true]
            },
            MCPTool("mesh_warp_share_set", "Share this Mac's WARP identity with selected Tailscale devices for company websites on TCP 80/443 only. Requires company permission. Supply stable peer_ids from mesh_status to enable. Omit them to stop. Check mesh_status for the result.",
                    ["enabled": ["type": "boolean"], "peer_ids": ["type": "array", "maxItems": 128,
                       "items": ["type": "string"]] as [String: Any]], required: ["enabled"], write: true) { _, args in
                let mesh = Mesh.shared
                let ids = args["peer_ids"] as? [String] ?? []
                guard let enabled = args["enabled"] as? Bool, enabled == !ids.isEmpty,
                      ids.count == Set(ids).count, mesh.setShare(enabled, ids: Set(ids)) else {
                    throw MCPError("Sharing change not submitted. Check mesh_status and the selected peer IDs.")
                }
                return ["submitted": true, "state": mesh.share.rawValue] as [String: Any]
            },
            MCPTool("mesh_ssh_set", "Allow or stop SSH from permitted Tailscale peers for this session. Forwards TCP 22 to macOS Remote Login on localhost. Turning off ends forwarded sessions. Check mesh_status for the result.",
                    ["enabled": ["type": "boolean"]], required: ["enabled"], write: true) { _, args in
                let mesh = Mesh.shared
                guard let enabled = args["enabled"] as? Bool, mesh.setSSH(enabled) else {
                    throw MCPError("SSH change not submitted. Check mesh_status for the connection and current SSH state.")
                }
                return ["submitted": true, "state": mesh.ssh.rawValue] as [String: Any]
            },
            MCPTool("mesh_connect", "Start Tailscale. Complete any required login in the local browser, then check mesh_status.", write: true) { _, _ in
                let mesh = Mesh.shared
                guard !mesh.active else { throw MCPError("Tailscale is already active.") }
                mesh.start()
                guard mesh.active else { throw MCPError("Unable to start Tailscale.") }
                return ["started": true]
            },
            MCPTool("mesh_disconnect", "Cancel or stop Tailscale, keeping the login and WARP connection.", write: true) { _, _ in
                guard Mesh.shared.active else { throw MCPError("Tailscale is not running.") }
                Mesh.shared.stop()
                return ["active": false]
            },
            MCPTool("mesh_logout", "Sign out of Tailscale. Reconnection will require authorization. Check mesh_status for completion.", write: true) { _, _ in
                let mesh = Mesh.shared
                guard mesh.local != nil else { throw MCPError("Connect to Tailscale before signing out.") }
                mesh.logout()
                guard mesh.active else { throw MCPError("Could not submit logout.") }
                return ["submitted": true]
            },
            MCPTool("mesh_test", "Start a probe of an online Tailscale peer by IP. Read the result with mesh_status.",
                    ["ip": ["type": "string"]], required: ["ip"], write: true) { _, args in
                let mesh = Mesh.shared
                guard let peer = mesh.peers.first(where: { $0.IP == args["ip"] as? String && $0.Online }),
                      !mesh.testing.contains(peer.IP) else { throw MCPError("Peer unavailable or test already running.") }
                mesh.testPeer(peer.IP)
                guard mesh.active else { throw MCPError("Could not submit probe.") }
                return ["testing": peer.IP]
            }
        ]
    }

    @MainActor private static func device(_ peer: MeshDevice, _ mesh: Mesh) -> [String: Any] {
        var result: [String: Any] = ["id": peer.ID ?? "", "name": peer.Name, "ip": peer.IP, "os": peer.OS, "online": peer.Online,
                                     "testing": mesh.testing.contains(peer.IP)]
        if peer.Seen > 0 { result["last_seen_unix"] = peer.Seen }
        if let probe = mesh.probes[peer.IP] {
            result["probe"] = ["path": probe.path, "relay_region": probe.region, "failed": probe.failed,
                               "rtt_ms": probe.samples, "at_unix": probe.date.timeIntervalSince1970] as [String: Any]
        }
        return result
    }

    private static var preferenceTools: [MCPTool] {
        let schema: [String: Any] = [
            "language": ["type": "string", "enum": AppLanguage.allCases.map(\.rawValue)],
            "appearance": ["type": "string", "enum": appearances],
            "sidebar_visible": ["type": "boolean"], "route_animation": ["type": "boolean"],
            "monitor_interval_seconds": ["type": "integer", "enum": [0, 30, 60, 300]],
            "site_order": ["type": "string", "enum": orders]
        ]
        return [
            MCPTool("app_preferences", "Read display and monitoring preferences.") { store, _ in preferences(store.monitor) },
            MCPTool("app_preferences_set", "Update one or more display and monitoring preferences. Zero disables automatic checks. MCP access is controlled only in Usque.",
                    schema, write: true) { store, args in
                guard !args.isEmpty else { throw MCPError("Specify at least one preference.") }
                let defaults = UserDefaults.standard
                if let value = args["language"] as? String { defaults.set(value, forKey: AppLanguage.preference) }
                if let value = args["appearance"] as? String { defaults.set(appearances.firstIndex(of: value), forKey: "appearance") }
                if let value = args["sidebar_visible"] as? Bool { defaults.set(value, forKey: "sidebarVisible") }
                if let value = args["route_animation"] as? Bool { defaults.set(value, forKey: "routeAnimationEnabled") }
                if let value = args["monitor_interval_seconds"] as? Int { store.monitor.interval = value }
                if let value = args["site_order"] as? String, let raw = orders.firstIndex(of: value),
                   let order = NetworkMonitor.Order(rawValue: raw) { store.monitor.order = order }
                return preferences(store.monitor)
            }
        ]
    }

    @MainActor private static func preferences(_ monitor: NetworkMonitor) -> [String: Any] {
        let defaults = UserDefaults.standard
        let appearance = defaults.integer(forKey: "appearance")
        return ["language": AppLanguage.choice.rawValue,
                "appearance": appearances.indices.contains(appearance) ? appearances[appearance] : "system",
                "sidebar_visible": defaults.object(forKey: "sidebarVisible") as? Bool ?? true,
                "route_animation": defaults.object(forKey: "routeAnimationEnabled") as? Bool ?? true,
                "monitor_interval_seconds": monitor.interval, "site_order": orders[monitor.order.rawValue]]
    }

    private static var siteTools: [MCPTool] {
        let id = ["type": "string", "description": "Current opaque id from site_list."]
        return [
            MCPTool("site_list", "List monitored HTTPS origins, probe routes and recent timings. URL paths are private. IDs change on app restart.") { store, _ in
                let monitor = store.monitor
                return ["testing": monitor.measuring, "sites": monitor.sorted.map { site -> [String: Any] in
                    ["id": siteID(site), "host": site.url.host ?? "", "port": site.url.port ?? 443,
                     "warp": site.warp, "custom_path": site.url.path != "/",
                     "history": (monitor.history[site] ?? []).map { timing($0.timing) }]
                }] as [String: Any]
            },
            MCPTool("site_save", "Add a monitored HTTPS site, or replace the specified id. No credentials, query or fragment. Maximum 10 sites. WARP requires a live local proxy.",
                    ["id": id, "url": ["type": "string"], "warp": ["type": "boolean"]],
                    required: ["url", "warp"], write: true) { store, args in
                var sites = store.monitor.sites
                guard let url = args["url"] as? String, let warp = args["warp"] as? Bool,
                      let site = TestSite(url, warp: warp) else { throw MCPError("Invalid HTTPS site.") }
                if args["id"] != nil { sites[try siteIndex(sites, args)] = site }
                else { sites.append(site) }
                guard sites.count <= 10, Set(sites).count == sites.count else { throw MCPError("Duplicate site or more than 10 sites.") }
                store.monitor.replace(sites)
                return ["id": siteID(site)]
            },
            MCPTool("site_remove", "Remove a monitored site and its in-memory timings.",
                    ["id": id], required: ["id"], write: true) { store, args in
                var sites = store.monitor.sites
                sites.remove(at: try siteIndex(sites, args))
                store.monitor.replace(sites)
                return ["removed": true]
            },
            MCPTool("site_test", "Run one HTTPS HEAD test on a saved site using its configured system or WARP proxy route.",
                    ["id": id], required: ["id"], write: true) { store, args in
                let sites = store.monitor.sites
                let site = sites[try siteIndex(sites, args)]
                let ports = TunnelPorts(store.session)
                let result = await SiteResult.measure(site, ports: ports, mode: nil)
                guard store.monitor.sites.contains(site), !site.warp || ports == TunnelPorts(store.session) else {
                    throw MCPError("Site or WARP connection changed during the test.")
                }
                store.monitor.record(result, for: site)
                return timing(result.timing)
            },
            MCPTool("network_status", "Read cached link, gateway, tunnel and internet metrics without refreshing them.") { store, _ in
                let monitor = store.monitor, quality = store.session.tunnelQuality
                var data: [String: Any] = ["checking": monitor.checking, "interface": monitor.local.kind, "outbound": store.modeTitle]
                data["gateway_ms"] = monitor.local.gatewayMS
                data["internet"] = monitor.internet.map(timing)
                data["tunnel_rtt_ms"] = quality.rtt
                data["loss_percent"] = quality.loss
                return data
            },
            MCPTool("network_refresh", "Start the gateway ping and Cloudflare HTTPS test. Optionally refresh all monitored sites. Poll network_status and site_list.",
                    ["include_sites": ["type": "boolean"]], write: true) { store, args in
                let monitor = store.monitor
                monitor.refresh(TunnelPorts(store.session), websites: args["include_sites"] as? Bool ?? false)
                return ["checking": monitor.checking, "testing_sites": monitor.measuring]
            },
            MCPTool("route_test", "Test an HTTPS site through the current Usque tunnel, without destination geolocation.",
                    ["url": ["type": "string"]], required: ["url"], write: true) { store, args in
                guard let url = args["url"] as? String, let site = TestSite(url) else { throw MCPError("Invalid HTTPS site.") }
                let scope = RouteScope(store.session, account: store.accountID, engine: store.engine)
                guard scope.canProbe, let engine = store.engine else { throw MCPError("No active tunnel.") }
                let reply = try await engine.call(56, scope.request(site, locate: false))
                guard scope == RouteScope(store.session, account: store.accountID, engine: store.engine) else {
                    throw MCPError("Connection changed during the test.")
                }
                let observation = SiteObservation(reply: reply, scope: scope)
                guard observation.ok, let ms = observation.ttfb else { throw MCPError(observation.detail) }
                return ["http_status": observation.status, "ttfb_ms": ms] as [String: Any]
            }
        ]
    }

    // A process-local handle avoids disclosing private URL paths or using shifting list indices.
    private static func siteID(_ site: TestSite) -> String { String(site.hashValue, radix: 16) }

    private static func siteIndex(_ sites: [TestSite], _ args: [String: Any]) throws -> Int {
        let matches = sites.indices.filter { siteID(sites[$0]) == args["id"] as? String }
        guard matches.count == 1, let index = matches.first else { throw MCPError("Unknown site. Refresh site_list.") }
        return index
    }

    private static func timing(_ sample: WebTiming) -> [String: Any] {
        var data: [String: Any] = ["at_unix": sample.date.timeIntervalSince1970]
        data["ttfb_ms"] = sample.ttfbMS
        data["dns_ms"] = sample.dnsMS
        data["tcp_ms"] = sample.tcpMS
        data["tls_ms"] = sample.tlsMS
        data["http_status"] = sample.status
        data["proxy"] = sample.isProxy
        data["error"] = sample.error?.rawValue
        return data
    }

    private static var trafficTools: [MCPTool] {
        let periods: [String: TrafficPeriod] = ["session": .session, "today": .today, "week": .week, "month": .month]
        return [
            MCPTool("traffic_history", "Read current-account usage in bytes. The default is the current session. Week means seven days, month means this calendar month. Missing buckets have no byte fields.",
                    ["period": ["type": "string", "enum": periods.keys.sorted()]]) { store, args in
                let name = args["period"] as? String ?? "session"
                guard let period = periods[name] else { throw MCPError("Unknown period.") }
                var result: [String: Any] = ["period": name]
                if period == .session {
                    result["connected"] = store.session.connected
                    if store.session.connected, let stats = store.session.raw.message(6) {
                        result["down_bytes"] = stats.int(3)
                        result["up_bytes"] = stats.int(2)
                        result["duration_seconds"] = stats.int(1)
                        result["samples"] = store.samples.map { ["down_bytes_per_second": $0.down, "up_bytes_per_second": $0.up] }
                    }
                    return result
                }
                let report = try await history(store, period)
                result["partial"] = report.partial
                result["degraded"] = report.degraded
                result["down_bytes"] = report.bytes?.down
                result["up_bytes"] = report.bytes?.up
                result["daily_average_bytes"] = report.dailyAverage
                result["first_observed_unix"] = report.firstObserved?.timeIntervalSince1970
                result["columns"] = report.columns.map { column -> [String: Any] in
                    var bucket: [String: Any] = ["start_unix": column.interval.start.timeIntervalSince1970,
                                                 "end_unix": column.interval.end.timeIntervalSince1970, "partial": column.partial]
                    bucket["down_bytes"] = column.bytes?.down
                    bucket["up_bytes"] = column.bytes?.up
                    return bucket
                }
                return result
            },
            MCPTool("traffic_clear", "Permanently erase all saved traffic history for the current account. Live session counters are preserved.", write: true) { store, _ in
                let report = try await store.performChecked { engine in
                    try await TrafficReport.load(engine: engine, profile: store.accountID, period: .week, clear: true)
                }
                guard !report.degraded else { throw MCPError("Could not verify persistent deletion.") }
                return ["cleared": true]
            }
        ]
    }

    @MainActor private static func history(_ store: Store, _ period: TrafficPeriod) async throws -> TrafficReport {
        let account = store.accountID
        guard let engine = store.engine, store.ready, !store.busy else { throw MCPError("Engine not ready or busy.") }
        let report = try await TrafficReport.load(engine: engine, profile: account, period: period)
        guard engine === store.engine, account == store.accountID else { throw MCPError("Account or engine changed.") }
        return report
    }

    private static var locationTools: [MCPTool] {
        [
            MCPTool("location_status", "Read map origin preferences without requesting or returning the Mac's detected location.") { store, _ in
                location(store)
            },
            MCPTool("location_cities", "Search the offline map for manual city IDs by city or country. Returns up to 50 matches.",
                    ["query": ["type": "string"]], required: ["query"]) { _, args in
                let term = (args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !term.isEmpty else { throw MCPError("Specify a city or country.") }
                return RouteAtlas.shared.cities.lazy.filter { city in
                    city.names.contains { $0.localizedCaseInsensitiveContains(term) }
                        || city.country.caseInsensitiveCompare(term) == .orderedSame
                        || city.region.localizedCaseInsensitiveContains(term)
                }.prefix(50).map { ["id": $0.id, "name": $0.name, "country": $0.country] } as [[String: String]]
            },
            MCPTool("location_set", "Set the map origin. Manual requires city_id from location_cities. Automatic uses macOS location permission when Network Insights is open.",
                    ["mode": ["type": "string", "enum": ["automatic", "manual", "hidden"]], "city_id": ["type": "string"]],
                    required: ["mode"], write: true) { store, args in
                let mode = args["mode"] as? String
                guard mode == "manual" || args["city_id"] == nil else { throw MCPError("Only manual mode accepts a city.") }
                switch mode {
                case "manual":
                    guard let city = RouteAtlas.shared.city(args["city_id"] as? String) else { throw MCPError("Unknown city ID.") }
                    store.origin.select(city)
                case "hidden":
                    store.origin.select(nil)
                case "automatic":
                    // Do not start a location request in the background.
                    if store.section == .traffic {
                        guard store.monitor.visible else { throw MCPError("Show Network Insights before using automatic location.") }
                        store.origin.useAutomatic()
                    } else {
                        UserDefaults.standard.removeObject(forKey: "routeOriginMode")
                    }
                default: throw MCPError("Unknown location mode.")
                }
                return location(store)
            },
            MCPTool("location_estimate_ip", "Ask ip.sb via the system network for a one-time city estimate, shown only in Network Insights. Requires unavailable system positioning and no system-wide Usque proxy.", write: true) { store, _ in
                let network = OriginNetwork(store.session, systemProxy: store.systemProxyOn)
                guard store.section == .traffic, store.monitor.visible, store.origin.state.offersIP, !network.proxied else {
                    throw MCPError("IP estimation is unavailable in the current map or network state.")
                }
                store.origin.estimate(network)
                return ["started": true]
            }
        ]
    }

    @MainActor private static func location(_ store: Store) -> [String: Any] {
        let mode = UserDefaults.standard.string(forKey: "routeOriginMode")
        if mode == "hidden" { return ["mode": "hidden"] }
        if mode == "manual", let city = store.origin.previousCity { return ["mode": "manual", "city_id": city.id] }
        return ["mode": "automatic", "can_estimate_ip": store.section == .traffic && store.monitor.visible
                && store.origin.state.offersIP && !OriginNetwork(store.session, systemProxy: store.systemProxyOn).proxied]
    }
}
