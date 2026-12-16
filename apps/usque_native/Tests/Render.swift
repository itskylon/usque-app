import AppKit
import SwiftUI

// Compiled only with -D UI_CHECK. Fixtures use documentation-only addresses.
@MainActor func renderFixtures(store: Store) {
    let defaults = UserDefaults.standard
    let previous = defaults.object(forKey: AppLanguage.preference)
    defer { defaults.set(previous, forKey: AppLanguage.preference) }
    let language = AppLanguage(rawValue: CommandLine.arguments[3])!
    defaults.set(language.rawValue, forKey: AppLanguage.preference)
    precondition(NSApp.mainMenu?.items[1].title == L("编辑"))
    let tray = NSMenu()
    (NSApp.delegate as! AppDelegate).menuNeedsUpdate(tray)
    precondition(tray.items.contains { $0.title == L("显示主窗口") })
    let dir = URL(fileURLWithPath: CommandLine.arguments[1])
    let icon = CommandLine.arguments[2]
    NSApp.applicationIconImage = NSImage(contentsOfFile: icon)
    store.engine = Engine(socketPath: "/nonexistent")
    store.caps = [1,2,3,4,17,25].reduce(Wire()) { $0.setting($1, 1) }
    let proxy = Wire().setting(1,"127.0.0.1:1088").setting(2,"127.0.0.1:8080")
    let profile = Wire().setting(1,"preview").setting(2,"KnWork").setting(4,1).setting(6,1).setting(7,1280)
        .setting(13,proxy).setting(15, Wire().setting(2,1).setting(3,1))
    store.catalog = Wire().setting(1,profile).setting(2,"preview").setting(4,profile)
    let stats = Wire().setting(1,452).setting(2,19_080_775).setting(3,126_368_532)
    let geo = Wire().setting(2,"SG").setting(3,"Singapore")
    let exit = Wire().setting(1,"192.0.2.42").setting(3,geo)
    let live = Wire().setting(1,5).setting(2,"h3").setting(3,"ipv4").setting(6,stats).setting(7,exit)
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
    for (name, width, height, page, dark) in [
        ("Home",1216,850,SectionID.home,true), ("Compact",976,850,.home,false),
        ("DNS",504,188,.home,true), ("DNSLong",504,238,.home,false),
        ("Sites",566,500,.home,true), ("Timing",520,450,.home,true),
        ("Settings",1050,680,.preferences,true), ("Proxy",1050,680,.proxy,false),
        ("Enrollment",540,345,.accounts,false),
        ("Routing",976,656,.routing,false), ("Diagnostics",976,656,.diagnostics,true),
        ("Accounts",1050,680,.accounts,true), ("Offline",1120,704,.home,true),
        ("Recovery",976,850,.home,true)
    ] {
        if name == "Offline" {
            store.session = Session(raw: Wire().setting(1,1))
            store.samples = []
            monitor.local = LocalNetwork(kind: "wifi")
            monitor.internet = WebTiming(error: .timeout)
            for site in monitor.sites {
                monitor.record(SiteResult(timing: WebTiming(error: site.warp ? .unavailable : .timeout)), for: site)
            }
        }
        if name == "Recovery" {
            let error = Wire().setting(1, EngineError.recoveryCode)
            store.session = Session(raw: Wire().setting(1, 10).setting(8, error).setting(9, 5))
        }
        if name == "Accounts" {
            store.catalog = store.catalog.appending(1, profile.setting(1, "spare").setting(2, "Personal"))
        }
        store.section = page
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        // Exercise a live preference change on the same window used for the settings screenshot.
        if name == "Settings" {
            defaults.set(language == .ja ? "en" : "ja", forKey: AppLanguage.preference)
        }
        let view: NSView
        if name == "DNS" || name == "DNSLong" {
            let endpoint = "https://" + String(repeating: "a", count: 63) + ".cloudflare-gateway.com/dns-query"
            let payload = name == "DNS" ? dns : dns.setting(4, endpoint)
            let session = Session(raw: live.setting(25, payload))
            view = NSHostingView(rootView: DNSDetails(dns: SessionDNS(session: session, account: profile)!))
        } else if name == "Sites" {
            view = NSHostingView(rootView: ManageSites(monitor: monitor))
        } else if name == "Timing" {
            view = NSHostingView(rootView: TimingDetails(monitor: monitor, site: TestSite.initial[0]))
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
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        if name == "Settings" {
            defaults.set(language.rawValue, forKey: AppLanguage.preference)
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            precondition(NSApp.mainMenu?.items[1].title == L("编辑"))
        }
        let surface = window.contentView!.superview!
        let bitmap = surface.bitmapImageRepForCachingDisplay(in: surface.bounds)!
        surface.cacheDisplay(in: surface.bounds, to: bitmap)
        try! bitmap.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent(name + ".png"))
        window.close()
    }
}
