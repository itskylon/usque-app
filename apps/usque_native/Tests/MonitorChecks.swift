import Foundation

@MainActor func checkMonitor() async throws {
    func check(_ condition: Bool, line: Int = #line) throws {
        guard condition else { throw EngineError.rejected("MONITOR_CHECK_LINE_\(line)") }
    }

    guard let direct = TestSite("  EXAMPLE.test:443\n"),
          let warp = TestSite("https://example.test/", warp: true),
          let custom = TestSite("HTTPS://Other.test:8443/check") else { throw EngineError.invalidResponse }
    try check(direct.url.absoluteString == "https://example.test/")
    try check(direct.url == warp.url && direct != warp)
    try check(custom.url.absoluteString == "https://other.test:8443/check")
    for invalid in ["", "localhost", "http://example.test", "file:///tmp/example.test",
                    "https://user:pass@example.test", "example.test/?q=1", "example.test/#part",
                    "a..test", "a b.test", "example.test\\path", "example.test:0",
                    "example.test:65536", "example.test/" + String(repeating: "x", count: 500)] {
        try check(TestSite(invalid) == nil)
    }

    let suite = "usque.monitor.tests." + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw EngineError.unavailable }
    defer { defaults.removePersistentDomain(forName: suite) }
    let monitor = NetworkMonitor(defaults: defaults)
    try check(monitor.sites == TestSite.initial && monitor.interval == 60 && monitor.order == .added)
    let sites = [warp, direct, custom]
    monitor.replace(sites)
    monitor.interval = 0
    monitor.order = .fastest
    monitor.replace([direct, direct])
    monitor.replace((0...10).compactMap { TestSite("host\($0).test") })
    try check(monitor.sites == sites)
    for ms in 1...25 {
        monitor.record(SiteResult(timing: WebTiming(ttfbMS: Double(ms))), for: direct)
    }
    try check(monitor.history[direct]?.compactMap { $0.timing.ttfbMS } == (6...25).map(Double.init))
    monitor.record(SiteResult(timing: WebTiming(ttfbMS: 10)), for: custom)
    try check(monitor.sorted == [custom, direct, warp])
    monitor.order = .slowest
    try check(monitor.sorted == [direct, custom, warp])
    let restored = NetworkMonitor(defaults: defaults)
    try check(restored.sites == sites && restored.interval == 0 && restored.order == .slowest)
    try check(restored.history.isEmpty)
    monitor.order = .added
    try check(monitor.sorted == sites)
    monitor.replace([custom])
    monitor.record(SiteResult(timing: WebTiming(ttfbMS: 1)), for: direct)
    try check(monitor.history[direct] == nil && monitor.history[custom]?.count == 1)
    monitor.replace([])
    try check(NetworkMonitor(defaults: defaults).sites.isEmpty)
    print("PASS monitor URLs, isolated preferences, history and ordering")

    // ConnectionSnapshot.network_quality uses independent known and availability flags.
    func snapshot(_ metrics: Wire, level: Int = 1, phase: Int = 5) -> Session {
        let quality = Wire().setting(2, "instance").setting(3, level).setting(4, metrics)
        return Session(raw: Wire().setting(1, phase).setting(17, quality))
    }
    let unknown = Wire().setting(4, 42).setting(17, 125)
    let zero = Wire().setting(5, 1).setting(18, 1)
    let known = unknown.setting(5, 1).setting(18, 1).setting(56, 1).setting(59, 1)
    let stale = known.setting(56, 4).setting(59, 4)
    for session in [snapshot(unknown), snapshot(stale), snapshot(known, level: 5), snapshot(known, phase: 1)] {
        try check(session.tunnelQuality.rtt == nil && session.tunnelQuality.loss == nil)
    }
    try check(snapshot(zero).tunnelQuality == (0, 0))
    try check(snapshot(known).tunnelQuality == (42, 1.25))
    let fallback = stale.setting(64, 75).setting(65, 1).setting(66, 1)
    try check(snapshot(fallback).tunnelQuality.rtt == 75)
    try check(snapshot(fallback.setting(66, 4)).tunnelQuality.rtt == nil)

    // Only an active loopback listener from the current session can carry a WARP probe.
    let http = Wire().setting(1, 3).setting(2, 3).appending(3, "0.0.0.0:80")
        .appending(3, "127.0.0.1:65536").appending(3, "127.0.0.1:8080")
    let socks = Wire().setting(1, 2).setting(2, 3).appending(3, "127.0.0.1:1088")
    let raw = snapshot(known).raw.appending(15, http).appending(15, socks)
    let tun = Wire().setting(1, 1).setting(2, 3)
    let system = Wire().setting(1, 4).setting(2, 3)
    let base = snapshot(known).raw
    let account = Wire().setting(1, "a").setting(2, "Example")
    let url = "https://example.cloudflare-gateway.com/dns-query"
    let gateway = Wire().setting(1, "a").setting(2, 1).setting(3, 2).setting(4, url)
    func dns(_ data: Wire, _ live: Wire = base) -> SessionDNS? {
        SessionDNS(session: Session(raw: live.setting(25, data)), account: account)
    }
    let current = dns(gateway)
    try check(current?.source == .gateway && current?.badge == "DoH" && current?.servers == [url])
    try check(current?.account == "Example" && current?.tunnel == false)
    try check(dns(gateway, base.appending(15, tun))?.tunnel == true)
    try check(dns(gateway, base.setting(1, 6)) != nil)
    try check(SessionDNS(session: Session(raw: base), account: account) == nil)
    for phase in [0, 1, 2, 3, 4, 7, 8, 10] {
        try check(dns(gateway, base.setting(1, phase)) == nil)
    }
    for invalid in [gateway.setting(1, "old"), gateway.setting(2, 88), gateway.setting(3, 1),
                    gateway.setting(4, url + "?key=demo"), gateway.setting(5, 1), gateway.removing(4)] {
        try check(dns(invalid) == nil)
    }
    let standard = gateway.setting(2, 2).setting(3, 1).setting(4, "192.0.2.53").appending(4, "2001:db8::53")
    try check(dns(standard.setting(5, 1))?.policyUnavailable == true)
    try check(dns(standard)?.servers.count == 2 && dns(standard)?.badge == nil)
    let manual = gateway.setting(2, 3).setting(3, 3).setting(4, "resolver.example:853")
    try check(dns(manual)?.source == .custom && dns(manual)?.badge == "DoT")
    for source in [4, 5, 6] {
        try check(dns(Wire().setting(1, "a").setting(2, source))?.servers.isEmpty == true)
    }
    print("PASS active DNS, account isolation, legacy engine, fallback and inactive sessions")
    try check(Session(raw: base.appending(15, socks)).outboundMode == "SOCKS5")
    try check(Session(raw: base.appending(15, http)).outboundMode == "HTTP")
    try check(Session(raw: raw).outboundMode == "SOCKS5 + HTTP")
    try check(Session(raw: raw.appending(15, system)).outboundMode == L("系统代理"))
    try check(Session(raw: raw.appending(15, tun)).outboundMode == L("虚拟网卡"))
    try check(Session(raw: raw.appending(15, tun).appending(15, system)).outboundMode
              == L("虚拟网卡") + " + " + L("系统代理"))
    try check(Session(raw: raw.setting(1, 6).appending(15, system.setting(2, 6))).outboundMode == "SOCKS5 + HTTP")
    for phase in [0, 1, 2, 3, 4, 7, 8, 10] {
        let stale = Session(raw: raw.setting(1, phase))
        try check(stale.outboundMode == stale.label)
    }
    print("PASS Usque outbound modes and stale listener suppression")
    let active = TunnelPorts(Session(raw: raw))
    try check(active.http == 8080 && active.socks == 1088 && active.instance == "instance")
    let detached = TunnelPorts(Session(raw: raw.setting(1, 1)))
    try check(detached.http == nil && detached.socks == nil)
    let pending = snapshot(known).raw.appending(15, http.setting(2, 2)).appending(15, socks.setting(2, 1))
    try check(Session(raw: pending).outboundMode == "—")
    let ports = TunnelPorts(Session(raw: pending))
    try check(ports.http == nil && ports.socks == nil)
    let unavailable = await SiteResult.measure(warp, ports: ports, mode: "rule")
    try check(unavailable.timing.error == .unavailable && unavailable.timing.ttfbMS == nil)
    try check(unavailable.timing.status == nil && unavailable.prediction == nil)
    print("PASS monitor session metrics, active listeners and unavailable WARP")
}
