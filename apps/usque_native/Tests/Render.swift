import AppKit
import SwiftUI

// Switch the appearance on one mounted view, as in Settings. Sample the empty
// leading margin in both halves so the check is independent of text and scale.
@MainActor private func checkConnectionAppearance() {
    let fixture = Store()
    fixture.session = Session(raw: Wire().setting(1, 5))
    let card = ConnectionCard(store: fixture)
    let view = NSHostingView(rootView: card.frame(width: 500, height: 261))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 261),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = view
    let defaults = UserDefaults.standard
    let original = defaults.object(forKey: "appearance")
    defer { window.close(); defaults.set(original, forKey: "appearance") }
    // Mount the offscreen window before switching. AppKit can propagate the
    // appearance to its windows a few run-loop turns after updating NSApp.
    window.layoutIfNeeded()
    window.displayIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.15))
    for choice in [2, 1, 0] {
        defaults.set(choice, forKey: "appearance")
        let deadline = Date().addingTimeInterval(2)
        repeat {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        } while window.effectiveAppearance.name != NSApp.effectiveAppearance.name && Date() < deadline
        window.layoutIfNeeded()
        let dark = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        precondition(choice == 0 ? NSApp.appearance == nil : dark == (choice == 2))
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        for y in [bitmap.pixelsHigh / 4, bitmap.pixelsHigh * 3 / 4] {
            let color = bitmap.colorAt(x: bitmap.pixelsWide / 50, y: y)!.usingColorSpace(.sRGB)!
            guard dark ? color.brightnessComponent < 0.4 : color.brightnessComponent > 0.85 else {
                fputs("Connection card ignored appearance \(choice) at y=\(y) (\(color))\n", stderr)
                exit(1)
            }
        }
    }
    print("PASS connection card appearance – dark, light, system")
}

@MainActor private func checkMeshMenu() {
    let store = Store(), mesh = Mesh.shared
    let group = PolicyGroup(name: "🏠 Tailscale 管理", type: "select", options: ["REJECT"], selected: "REJECT")
    store.policies.fixture(PolicyLibrary(snapshot: PolicySnapshot(groups: [group], rules: [], skipped: 0)), times: [:])
    let device = MeshDevice(Name: "test", IP: "192.0.2.1", OS: "macOS", Online: true, Seen: 0)
    let offline = MeshDevice(Name: "offline", IP: "192.0.2.2", OS: "iOS", Online: false, Seen: 0)
    defer { mesh.local = nil; mesh.peers = []; mesh.active = false }
    for state in [L("未连接"), L("正在连接…"), String(format: L("%@ 台在线"), "1")] {
        let menu = NSMenu()
        var destination: SectionID?
        TrayMenu.populate(menu, store: store) { destination = $0 }
        let item = menu.item(withTitle: "Tailscale  ·  " + state)!
        precondition(item.image?.isTemplate == true && item.isEnabled)
        menu.performActionForItem(at: menu.index(of: item))
        precondition(destination == .mesh)
        let more = menu.items.first { $0.title.hasPrefix(L("更多策略组")) }!
        precondition(more.image != nil)
        let sub = more.submenu!
        sub.delegate?.menuNeedsUpdate?(sub)
        let policy = sub.item(withTitle: "Tailscale 管理  ·  REJECT")!
        precondition(policy.image === item.image && policy.submenu != nil)
        if mesh.active { mesh.local = device; mesh.peers = [device, offline] }
        mesh.active = true
    }
    print("PASS Tailscale menu icons, live counts, navigation and policy submenu")
}

// Compiled only with -D UI_CHECK. Fixtures use documentation-only addresses.
@MainActor func renderFixtures(store: Store) {
    let defaults = UserDefaults.standard
    let previous = defaults.object(forKey: AppLanguage.preference)
    defer { defaults.set(previous, forKey: AppLanguage.preference) }
    let language = AppLanguage(rawValue: CommandLine.arguments[3])!
    defaults.set(language.rawValue, forKey: AppLanguage.preference)
    precondition(NSApp.mainMenu?.items[1].title == L("编辑"))
    checkMeshMenu()
    let tray = NSMenu()
    (NSApp.delegate as! AppDelegate).menuNeedsUpdate(tray)
    precondition(tray.items.contains { $0.title == L("显示主窗口") })
    precondition(["WARP", L("系统代理")].allSatisfy { name in tray.items.filter { $0.title == name }.count == 1 })
    precondition(!tray.items.contains { $0.title.contains("1090") })
    precondition(tray.items.first?.view?.frame.height ?? 0 > 50)
    precondition(tray.items.contains { $0.title == L("实时请求") && $0.isEnabled })
    precondition(tray.items.contains { $0.title.hasPrefix("KNGROUP") && !$0.isEnabled })
    precondition(tray.items.contains { $0.title == L("复制终端代理命令") && !$0.isEnabled })
    let outbound = tray.items.first { $0.title.hasPrefix(L("出站模式")) }!.submenu!
    outbound.delegate?.menuNeedsUpdate?(outbound)
    precondition(outbound.items.filter(\.isEnabled).count == PolicyOutbound.allCases.count)
    precondition(outbound.items.filter { $0.state == .on }.map(\.title) == [L("规则模式")])
    print("PASS native tray summary, locked company, routing modes, requests and inactive proxy guard")
    let dir = URL(fileURLWithPath: CommandLine.arguments[1])
    let icon = CommandLine.arguments[2]
    NSApp.applicationIconImage = NSImage(contentsOfFile: icon)
    store.engine = Engine(socketPath: "/nonexistent")
    store.caps = [1,2,3,4,17,25,26,28,60].reduce(Wire()) { $0.setting($1, 1) }
    let proxy = Wire().setting(1,"127.0.0.1:1088").setting(2,"127.0.0.1:8080")
    let profile = Wire().setting(1,"preview").setting(2,"KnWork").setting(4,1).setting(6,1).setting(7,1280)
        .setting(13,proxy).setting(15, Wire().setting(2,1).setting(3,1)).setting(19,1)
    store.catalog = Wire().setting(1,profile).setting(2,"preview").setting(4,profile)
    let stats = Wire().setting(1,452).setting(2,19_080_775).setting(3,126_368_532)
    let geo = Wire().setting(1,"192.0.2.42").setting(2,"SG").setting(3,"Singapore")
        .setting(8, 9_135_200).setting(9, 28_381_980)
    let exit = Wire().setting(1,"192.0.2.42").setting(3,geo)
    let live = Wire().setting(1,5).setting(2,"h3").setting(3,"ipv4").setting(6,stats).setting(7,exit).setting(19,1)
        .setting(9,1).appending(15,Wire().setting(1,2).setting(2,3).setting(3,"127.0.0.1:1088"))
        .appending(15,Wire().setting(1,3).setting(2,3).setting(3,"127.0.0.1:8080"))
    let metrics = Wire().setting(4, 48).setting(5, 1).setting(18, 1).setting(56, 1).setting(59, 1)
    let dns = Wire().setting(1, "preview").setting(2, 1).setting(3, 2)
        .setting(4, "https://demo.cloudflare-gateway.com/dns-query")
    store.session = Session(raw: live.setting(17, Wire().setting(4, metrics)).setting(25, dns))
    let monitor = store.monitor
    monitor.replace(TestSite.initial)
    monitor.order = .added
    monitor.local = LocalNetwork(kind: "wifi", ssid: "Office_WiFi", ip: "192.0.2.15", gateway: "192.0.2.1", gatewayMS: 3)
    for (i, site) in monitor.sites.enumerated() {
        let hint: [String?] = ["DIRECT", "Usque-WARP", nil, "HK 02", "SG 01"]
        for offset in [55, 93, 28, 17, 3, 26, 47, 31, 48, 27, 0] {
            let value = Double([68, 124, 183, 242, 386][i] + offset)
            let sample = WebTiming(ttfbMS: value, dnsMS: 5, tcpMS: 16, tlsMS: 21, status: 200)
            monitor.record(SiteResult(timing: sample, prediction: hint[i]), for: site)
            if site == .internet { monitor.internet = sample }
        }
    }
    store.diagnostic = Wire().setting(2, 4)
        .appending(8, Wire().setting(1, "engine.control_channel").setting(3, 3))
        .appending(8, Wire().setting(1, "physical.dns_available").setting(3, 4))
        .appending(8, Wire().setting(1, "quality.rtt").setting(3, 3))
    for i in 0..<60 {
        let base = Double((i * 893 + i * i * 339) % 79) / 79
        let peak = [15, 23, 44, 49].map { pow(0.62, Double(abs($0 - i))) }.reduce(0, +)
        let rate = (43 + peak * 440) * (0.6 + base * 0.55)
        store.samples.append((rate * 1024, (rate / 7 + base * 12) * 1024))
    }
    store.samples[59] = (251904, 50176)
    let requestsOnly = ProcessInfo.processInfo.environment["USQUE_REQUESTS_ONLY"] == "1"
    if !requestsOnly && ProcessInfo.processInfo.environment["USQUE_ROUTE_ONLY"] != "1" { checkConnectionAppearance() }
    let examples = [
        ("Safari", "git.corp.example", "KNGROUP", "WARP", "DoH", 1090, "active"),
        ("Mail", "mail.example.net", "Workspace", "SG 02", "proxy", 1090, "closed"),
        ("Terminal", "build.example.ts.net", "Mesh", "TAILSCALE", "TAILSCALE", 1090, "active"),
        ("Xcode", "developer.example.org", "Local", "DIRECT", "system", 1090, "closed"),
        ("Safari", "assets.corp.example", "", "WARP", "DoH", 1088, "active"),
        ("", "media.delivery.long-subdomain.cdn.example.com", "Media", "JP 01", "proxy", 1090, "failed"),
        ("Terminal", "api.corp.example", "", "WARP", "DoH", 1089, "closed"),
        ("Preview", "files.example.org", "Local", "DIRECT", "system", 1090, "active")
    ]
    var records = [RequestRow]()
    for i in 0..<30 {
        let (app, host, group, exit, dns, port, state) = examples[i % examples.count]
        let rule = port == 1090 ? (exit == "WARP" ? "DOMAIN-SUFFIX,corp.example" : "DOMAIN," + host) : ""
        records.append(RequestRow(id: UUID().uuidString, started: 1798155012000 - 3000 * i, entry: port,
            peer: 0, bridge: 0, app: app, host: host, port: 443, rule: rule, group: group, exit: exit,
            chain: exit, dns: dns, up: 13247 / (i+1), down: 2571423 / (i+1),
            ms: state == "failed" ? nil : 32 + i * 3, state: state, error: state == "failed" ? "connection timed out" : ""))
    }
    store.requests.fixture(records)
    let overview = store.session
    for (name, width, height, page, dark) in [
        ("HomeDesktop",1920,1040,SectionID.home,true), ("HomeDesktopLight",1600,960,.home,false),
        ("Home",1216,850,.home,true), ("HomeLight",1216,850,.home,false),
        ("RequestsWide",1280,810,.requests,true), ("RequestsWideLight",1280,810,.requests,false),
        ("RequestsMedium",924,720,.requests,true), ("RequestsMediumLight",924,720,.requests,false),
        ("RequestsCompact",640,560,.requests,true), ("RequestsCompactLight",640,480,.requests,false),
        ("Compact",976,850,.home,false), ("HomeMedium",800,790,.home,true),
        ("HomeSmall",640,800,.home,false), ("HomeSmallDark",640,800,.home,true),
        ("HomeFull",1216,1070,.home,false),
        ("RouteDark",1280,870,.traffic,true), ("RouteLight",1280,870,.traffic,false),
        ("RouteThree",976,850,.traffic,false), ("RouteFive",976,850,.traffic,true),
        ("RouteEmpty",976,850,.traffic,false), ("RouteSession",976,850,.traffic,true),
        ("RouteNoOrigin",976,850,.traffic,false), ("RouteWide",1280,870,.traffic,true),
        ("RouteChooser",336,398,.traffic,true),
        ("RouteLocation",424,242,.traffic,false), ("RouteDenied",424,335,.traffic,true),
        ("RouteWiFiOff",424,354,.traffic,false), ("RouteWiFiOffDark",424,354,.traffic,true),
        ("RouteManual",390,480,.traffic,false),
        ("DNS",504,188,.home,true), ("DNSLong",504,238,.home,false),
        ("Sites",566,500,.home,true), ("Timing",520,450,.home,true),
        ("SettingsDesktop",1600,900,.preferences,true), ("SettingsCompact",640,1180,.preferences,false),
        ("SettingsDesktopLight",1440,840,.preferences,false), ("Settings",1050,720,.preferences,true), ("SettingsL4",976,720,.preferences,false),
        ("Proxy",1050,680,.proxy,false),
        ("Enrollment",540,345,.accounts,false),
        ("Routing",976,656,.routing,false), ("Diagnostics",976,656,.diagnostics,true),
        ("DiagnosticsL4",976,656,.diagnostics,true), ("DiagnosticsL4Light",976,656,.diagnostics,false),
        ("Endpoints",976,616,.accounts,true), ("EndpointsEmpty",976,616,.accounts,false),
        ("PolicyPriorityDark",1120,810,.routing,true), ("PolicyPriorityLight",976,750,.routing,false),
        ("PolicyGroups",1120,810,.groups,true), ("PolicyLight",976,616,.groups,false),
        ("PolicyNodes",976,680,.nodes,false), ("PolicySources",976,680,.subscriptions,true),
        ("Accounts",1050,680,.accounts,true), ("Offline",1120,704,.home,true),
        ("OfflineDesktop",1920,1040,.home,true), ("OfflineLight",1120,704,.home,false), ("BusyLight",976,850,.home,false),
        ("Recovery",976,850,.home,true)
    ] {
        if ProcessInfo.processInfo.environment["USQUE_OVERVIEW_ONLY"] == "1" &&
            !(name.hasPrefix("Home") || name.hasPrefix("Settings") || name.hasPrefix("Offline") || ["BusyLight", "Recovery", "Proxy"].contains(name)) { continue }
        if requestsOnly && page != .requests { continue }
        if ProcessInfo.processInfo.environment["USQUE_ROUTE_ONLY"] == "1" && page != .traffic { continue }
        if ProcessInfo.processInfo.environment["USQUE_ENDPOINTS_ONLY"] == "1" && !name.hasPrefix("Endpoints") { continue }
        if ProcessInfo.processInfo.environment["USQUE_POLICIES_ONLY"] == "1" && !name.hasPrefix("Policy") { continue }
        store.endpointPreview = nil
        if name.hasPrefix("Policy") {
            let nodes = ["Singapore", "Hong Kong", "Tokyo", "Taipei"].map {
                ProxyNode(name: $0, type: "socks5", host: $0.lowercased().replacingOccurrences(of: " ", with: "-") + ".example.invalid", port: 1234)
            }
            let options = nodes.map(\.name)
            let groups = [
                PolicyGroup(name: "🔰 Proxy", type: "select", options: options + ["♻️ Auto"], selected: "♻️ Auto"),
                PolicyGroup(name: "♻️ Auto", type: "url-test", options: options, selected: ""),
                PolicyGroup(name: "🤖 Claude", type: "select", options: options + ["KNGROUP"], selected: "KNGROUP"),
                PolicyGroup(name: "🟢 ChatGPT", type: "select", options: options + ["KNGROUP"], selected: "Taipei"),
                PolicyGroup(name: "🍎 Apple", type: "select", options: options + ["DIRECT"], selected: "DIRECT"),
                PolicyGroup(name: "KNGROUP", type: "fallback", options: ["WARP"], selected: "WARP")]
            let rules = [
                PolicyRule(type: "DOMAIN-SUFFIX", value: "corp.example", target: "KNGROUP"),
                PolicyRule(type: "DOMAIN-SUFFIX", value: "example.org", target: "🔰 Proxy", bucket: "custom"),
                PolicyRule(type: "DOMAIN", value: "chatgpt.com", target: "🟢 ChatGPT"),
                PolicyRule(type: "DOMAIN-SUFFIX", value: "local", target: "DIRECT"),
                PolicyRule(type: "FINAL", value: "", target: "🔰 Proxy")]
            let feed = NodeFeed(name: "Surge", url: nil, nodes: nodes, daily: false)
            let snapshot = PolicySnapshot(groups: groups, rules: rules, skipped: 2)
            var library = PolicyLibrary(feeds: [feed], snapshot: snapshot, imported: Date())
            let chain = ProxyChain(name: "Asia", via: .warp, hops: ["♻️ Auto", "Singapore"])
            library.chains = [chain]
            if name == "PolicyPriorityDark" {
                var rows = PriorityRow.defaults
                rows.insert(.user(name: "家庭网络", target: chain.target, entries: "192.168.1.0/24\nhome.example"), at: 2)
                library.priorityRows = rows
            }
            store.policies.fixture(library,
                                   times: ["Singapore": 54, "Hong Kong": 37, "Taipei": 109])
        }
        if name.hasPrefix("Endpoints") {
            let source = EndpointSource(id: "demo", revision: "1", name: "WARP", url: "https://example.com/feed",
                accountTier: .zeroTrust, autoRefresh: .daily, lastRefreshed: Date(), lastRefreshError: nil,
                skippedLineCount: 0, endpoints: [
                    WarpEndpoint(id: "1", host: "192.0.2.5", port: 443, note: "A", pinned: true),
                    WarpEndpoint(id: "2", host: "edge.example.com", port: nil, note: "B", pinned: false),
                    WarpEndpoint(id: "3", host: "2001:db8::1", port: 443, note: "C", pinned: false)
                ], selectedEndpointID: "1", retainedMissingEndpoint: nil)
            store.endpointPreview = EndpointCatalog(subscriptions: dark ? [source] : [], activeAccountID: "preview",
                activeAccountTier: .zeroTrust, activeSubscriptionID: dark ? "demo" : nil, activeEndpointID: dark ? "1" : nil)
        }
        if page == .traffic {
            monitor.visible = true
            let quality = Wire().setting(1, 1_800_000_000_000).setting(2, "fixture").setting(4, metrics)
                .setting(12, ["RouteThree", "RouteNoOrigin"].contains(name) ? "" : "HKG")
            let location = geo.setting(5, "Singapore")
            var snapshot = live.setting(7, exit.setting(3, location).setting(5, 1_800_000_000_000)).setting(17, quality)
            if name == "RouteFive" {
                let relay = #"{"stage":"connected","generation":7,"current_profile":{"name":"Transit"},"active_endpoint":"192.0.2.89:443"}"#
                snapshot = snapshot.setting(22, Wire().setting(1, relay))
            }
            store.session = Session(raw: name == "RouteEmpty" ? Wire().setting(1, 1) : snapshot)
            let target = Wire().setting(1, "203.0.113.12").setting(2, "JP").setting(5, "Tokyo")
                .setting(8, 12_567_620).setting(9, 31_965_030)
            let reply = Wire().setting(1, "preview").setting(2, "fixture").setting(3, 200).setting(4, 186_000)
                .setting(5, "203.0.113.12").setting(6, target)
            let result = SiteObservation(reply: Wire().setting(32, reply), scope: RouteScope(store.session, account: "preview"))
            let withSite = ["RouteFive", "RouteDark", "RouteLight"].contains(name)
            let periods: [String: TrafficPeriod] = ["RouteThree": .today, "RouteFive": .month, "RouteSession": .session]
            let city = RouteAtlas.shared.matching("Shanghai", country: "CN")!
            let origin: RouteOrigin = ["RouteEmpty", "RouteNoOrigin"].contains(name) ? .denied :
                name == "RouteFive" ? .ip(city.id) : .system(city.id)
            store.routePreview = (origin,
                                  withSite ? TestSite("tokyo.example.com") : nil, withSite ? result : nil,
                                  periods[name] ?? .week)
        } else if store.routePreview != nil {
            monitor.visible = false
            store.routePreview = nil
            store.session = overview
        }
        if name.hasPrefix("Offline") {
            store.requests.fixture([])
            store.session = Session(raw: Wire().setting(1,1))
            store.samples = []
            monitor.local = LocalNetwork(kind: "wifi")
            monitor.internet = WebTiming(error: .timeout)
            for site in monitor.sites {
                monitor.record(SiteResult(timing: WebTiming(error: site.warp ? .unavailable : .timeout)), for: site)
            }
        }
        if name == "BusyLight" { store.session = Session(raw: Wire().setting(1,8)) }
        if name == "Recovery" {
            let error = Wire().setting(1, EngineError.recoveryCode)
            store.session = Session(raw: Wire().setting(1, 10).setting(8, error).setting(9, 5))
        }
        store.caps = store.caps.setting(1,1)
        if name == "SettingsL4" {
            store.catalog = store.catalog.setting(4, profile.setting(19,2))
            store.session = Session(raw: overview.raw.setting(19,2))
        } else if name.hasPrefix("Home") {
            store.session = Session(raw: overview.raw.appending(15, Wire().setting(1,1).setting(2,3)))
        } else if name == "Proxy" {
            store.caps = store.caps.setting(1,0)
            store.catalog = store.catalog.setting(4, profile)
            store.session = overview
        }
        if name.hasPrefix("DiagnosticsL4") {
            func stage(_ samples: Int, _ first: Int, _ last: Int, _ max: Int, _ total: Int) -> Wire {
                Wire().setting(1, samples).setting(2, first).setting(3, last).setting(4, max).setting(5, total)
            }
            let timings = Wire().setting(1, stage(6, 103300, 43500, 215000, 480000))
                .setting(2, stage(10, 480, 51, 1030, 3210))
                .setting(3, stage(10, 92000, 60000, 210500, 870000))
            store.session = Session(raw: overview.raw.setting(19, 2).setting(20, Wire().setting(24, timings)))
        }
        if name == "Accounts" {
            store.session = overview
            store.catalog = store.catalog.appending(1, profile.setting(1, "spare").setting(2, "Personal"))
        }
        store.section = page
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        // Exercise a live preference change on the same window used for the settings screenshot.
        if name == "Settings" {
            defaults.set(language == .ja ? "en" : "ja", forKey: AppLanguage.preference)
        }
        let view: NSView
        if name == "RouteManual" {
            view = NSHostingView(rootView: RouteCityPicker(previous: store.routePreview?.origin.city, choose: { _ in }))
        } else if name == "RouteLocation" || name == "RouteDenied" || name.hasPrefix("RouteWiFiOff") {
            let state: RouteOrigin = name.hasPrefix("RouteWiFiOff") ? .wifiOff :
                name == "RouteDenied" ? .denied : store.routePreview!.origin
            view = NSHostingView(rootView: OriginOptions(state: state, proxied: false,
                automatic: {}, estimate: {}, choose: {}, hide: {}, done: {}))
        } else if name == "RouteChooser" {
            view = NSHostingView(rootView: RouteDestinationPicker(sites: monitor.sites, selected: nil, enabled: true,
                locate: .constant(false), choose: { _ in }, custom: {}))
        } else if name == "DNS" || name == "DNSLong" {
            let endpoint = "https://" + String(repeating: "a", count: 63) + ".cloudflare-gateway.com/dns-query"
            let payload = name == "DNS" ? dns : dns.setting(4, endpoint)
            let session = Session(raw: live.setting(25, payload))
            view = NSHostingView(rootView: DNSDetails(dns: SessionDNS(session: session, account: profile)!))
        } else if name == "Sites" {
            view = NSHostingView(rootView: ManageSites(monitor: monitor))
        } else if name == "Timing" {
            view = NSHostingView(rootView: TimingDetails(monitor: monitor, site: TestSite.initial[0], onPath: { _ in }))
        } else if name == "Enrollment" {
            view = NSHostingView(rootView: EnrollmentSheet(engine: store.engine!, profileID: "", onSuccess: {}))
        } else {
            view = NSHostingView(rootView: Shell(store:store).frame(width: CGFloat(width), height: CGFloat(height)))
        }
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.layoutIfNeeded()
        window.displayIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(page == .requests ? 0.55 : 0.15))
        if name == "Settings" {
            defaults.set(language.rawValue, forKey: AppLanguage.preference)
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            precondition(NSApp.mainMenu?.items[1].title == L("编辑"))
        }
        let surface = window.contentView!.superview!
        func capture(_ frame: String) {
            let bitmap = surface.bitmapImageRepForCachingDisplay(in: surface.bounds)!
            surface.cacheDisplay(in: surface.bounds, to: bitmap)
            try! bitmap.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent(frame + ".png"))
        }
        capture(name)
        if name == "RouteThree" {
            RunLoop.current.run(until: Date().addingTimeInterval(0.57))
            capture("RouteMotion")
            monitor.visible = false
            RunLoop.current.run(until: Date().addingTimeInterval(0.12))
            capture("RouteStatic")
        }
        window.close()
    }
}

extension TrafficReport {
    static func preview(_ period: TrafficPeriod) -> TrafficReport {
        let calendar = Calendar(identifier: .gregorian)
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 17, minute: 36))!
        let intervals = TrafficPeriod.week.intervals(at: now, calendar: calendar)
        let down = [286,462,245,539,311,146,228], up = [41,83,38,72,39,23,43]
        let shares = [[11,4,14,20,33,18], [10,5,23,17,32,13], [16,5,11,26,17,25],
                      [9,4,16,26,29,16], [12,7,18,22,30,11], [9,6,25,14,31,15], [4,6,33,38,19,0]]
        var payload = Wire().setting(1, "preview").setting(3, Int(intervals[0].start.timeIntervalSince1970))
            .setting(5, 900).setting(6, Int(now.timeIntervalSince1970))
        for (index, interval) in intervals.enumerated() where interval.start <= now {
            let day = index / 6, scale = shares[day][index % 6] * 1_073_741_824
            let weights = period == .today && day == 6 ? (index % 6 == 4 ? [61, 39] : [12, 19, 39, 30]) : [100]
            for (offset, weight) in weights.enumerated() {
                let time = interval.start.addingTimeInterval(Double(offset * 3600))
                guard time <= now else { continue }
                let item = Wire().setting(1, Int(time.timeIntervalSince1970))
                    .setting(2, down[day] * scale / 10_000 * weight / 100)
                    .setting(3, up[day] * scale / 10_000 * weight / 100)
                payload = payload.appending(2, item)
            }
        }
        return try! TrafficReport(payload, profile: "preview", period: period, calendar: calendar, now: now)
    }
}
