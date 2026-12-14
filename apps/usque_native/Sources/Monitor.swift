import SwiftUI

struct TestSite: Codable, Hashable, Identifiable, Sendable {
    let url: URL
    let warp: Bool
    var id: Self { self }
    var title: String { String(url.absoluteString.dropFirst(8)).trimmingCharacters(in: CharacterSet(charactersIn: "/")) }

    init?(_ input: String, warp: Bool = false) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 512, !text.contains("\\"),
              text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              var parts = URLComponents(string: text.contains("://") ? text : "https://" + text),
              parts.scheme?.lowercased() == "https", let host = parts.host, host.contains("."),
              !host.hasPrefix("."), !host.contains(".."), !host.hasSuffix("."),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 443) else { return nil }
        parts.scheme = "https"
        parts.host = host.lowercased()
        if parts.port == 443 { parts.port = nil }
        if parts.path.isEmpty { parts.path = "/" }
        guard let url = parts.url else { return nil }
        self.url = url
        self.warp = warp
    }

    static let internet = TestSite("www.cloudflare.com")!
    static let initial = [TestSite("developer.apple.com")!, internet, TestSite("www.wikipedia.org", warp: true)!,
                          TestSite("github.com")!, TestSite("chatgpt.com")!]
}

struct TunnelPorts: Equatable, Sendable {
    let http: Int?
    let socks: Int?
    let instance: String

    init(_ session: Session) {
        func port(_ kind: Int) -> Int? {
            guard session.connected, session.active(kind) else { return nil }
            for value in session.frontend(kind)?.strings(3) ?? [] where value.hasPrefix("127.0.0.1:") {
                if let port = Int(value.dropFirst("127.0.0.1:".count)), (1...65535).contains(port) { return port }
            }
            return nil
        }
        http = port(3)
        socks = port(2)
        instance = session.raw.message(17)?.string(2) ?? ""
    }
}

extension Session {
    // Show active system-wide frontends first. HTTP can just be the
    // listener backing the system proxy. Never infer a mode from preferences.
    var outboundMode: String {
        guard connected else { return label }
        var modes: [String] = []
        if active(1) { modes.append(L("虚拟网卡")) }
        if active(4) { modes.append(L("系统代理")) }
        if modes.isEmpty {
            if active(2) { modes.append("SOCKS5") }
            if active(3) { modes.append("HTTP") }
        }
        return modes.joined(separator: " + ").orDash
    }

    // usque.v1.ConnectionMetrics. A known zero is valid. Do not reuse stale observations.
    var tunnelQuality: (rtt: Int?, loss: Double?) {
        guard connected, let quality = raw.message(17), quality.int(3) != 5,
              let metrics = quality.message(4) else { return (nil, nil) }
        func read(_ field: Int, _ known: Int, _ availability: Int) -> Int? {
            metrics.int(known) == 1 && metrics.int(availability) <= 1 ? metrics.int(field) : nil
        }
        let rtt = read(4, 5, 56) ?? read(64, 65, 66)
        return (rtt, read(17, 18, 59).map { Double($0) / 100 })
    }
}

struct SiteResult: Sendable {
    var timing: WebTiming
    var prediction: String? = nil

    static func measure(_ site: TestSite, ports: TunnelPorts, mode: String?,
                        external: Task<WebTiming, Never>? = nil) async -> SiteResult {
        if site.warp {
            guard ports.http != nil || ports.socks != nil else {
                return SiteResult(timing: WebTiming(error: .unavailable))
            }
            return SiteResult(timing: await WebsiteProbe.measure(site.url, httpPort: ports.http, socksPort: ports.socks))
        }
        // Only pass an origin to the CLI. Paths may include private identifiers.
        async let hint = mode == "rule" && site.url.path == "/" ? SurgeMonitor.expectedPolicy(site.url) : nil
        let timing: WebTiming
        if site == .internet, let external { timing = await external.value }
        else { timing = await WebsiteProbe.measure(site.url) }
        return await SiteResult(timing: timing, prediction: hint)
    }
}

@MainActor final class NetworkMonitor: ObservableObject {
    enum Order: Int, CaseIterable { case added, fastest, slowest }
    static let intervals = [0, 30, 60, 300]
    private let defaults: UserDefaults
    @Published var visible = false
    @Published private(set) var sites: [TestSite]
    @Published var interval: Int { didSet { defaults.set(interval, forKey: "monitorInterval") } }
    @Published var order: Order { didSet { defaults.set(order.rawValue, forKey: "monitorOrder") } }
    @Published private(set) var history: [TestSite: [SiteResult]] = [:]
    @Published var local = LocalNetwork()
    @Published var internet: WebTiming?
    @Published private(set) var measuring = false
    @Published private(set) var checking = false
    private var webTask: Task<Void, Never>?
    private var localTask: Task<Void, Never>?
    private var externalTask: Task<WebTiming, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let seconds = defaults.object(forKey: "monitorInterval") as? Int ?? 60
        interval = Self.intervals.contains(seconds) ? seconds : 60
        order = Order(rawValue: defaults.integer(forKey: "monitorOrder")) ?? .added
        if let data = defaults.data(forKey: "monitorSites") {
            let saved = (try? JSONDecoder().decode([TestSite].self, from: data)) ?? []
            sites = saved.prefix(10).compactMap { TestSite($0.url.absoluteString, warp: $0.warp) }
                .reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
        } else { sites = TestSite.initial }
    }

    var sorted: [TestSite] {
        guard order != .added else { return sites }
        return sites.sorted { a, b in
            guard let x = history[a]?.last?.timing.ttfbMS else { return false }
            guard let y = history[b]?.last?.timing.ttfbMS else { return true }
            return order == .fastest ? x < y : x > y
        }
    }

    func replace(_ list: [TestSite]) {
        guard list.count <= 10, Set(list).count == list.count, list != sites else { return }
        webTask?.cancel()
        measuring = false
        sites = list
        history = history.filter { list.contains($0.key) }
        defaults.set(try? JSONEncoder().encode(list), forKey: "monitorSites")
    }

    func record(_ result: SiteResult, for site: TestSite) {
        guard sites.contains(site) else { return }
        history[site] = Array(((history[site] ?? []) + [result]).suffix(20))
    }

    func stop() {
        webTask?.cancel()
        localTask?.cancel()
        externalTask?.cancel()
        measuring = false
        checking = false
    }

    func refresh(_ ports: TunnelPorts, websites: Bool = true, network: Bool = true) {
        let runWeb = websites && !measuring && !sites.isEmpty
        let runLocal = network && !checking
        guard runWeb || runLocal else { return }
        // Share the public probe across both cards, even when the site list is reordered.
        if runLocal {
            checking = true
            internet = nil
            externalTask?.cancel()
            let external = Task { await WebsiteProbe.measure(TestSite.internet.url) }
            externalTask = external
            localTask = Task {
                let link = await LocalNetwork.read()
                guard !Task.isCancelled else { return }
                local = link
                let sample = await external.value
                guard !Task.isCancelled else { return }
                internet = sample
                checking = false
            }
        }
        guard runWeb else { return }
        measuring = true
        let batch = sites
        let reuse = runLocal ? externalTask : nil
        webTask = Task {
            // Only system-network site predictions need the optional Surge integration.
            let predict = batch.contains { !$0.warp && $0.url.path == "/" }
            let surgeMode = predict ? await SurgeMonitor.mode() : nil
            guard !Task.isCancelled else { return }
            await withTaskGroup(of: (TestSite, SiteResult).self) { group in
                var pending = batch.makeIterator()
                func enqueue() {
                    if let site = pending.next(), !Task.isCancelled {
                        group.addTask {
                            (site, await SiteResult.measure(site, ports: ports, mode: surgeMode, external: reuse))
                        }
                    }
                }
                for _ in 0..<4 { enqueue() }
                for await (site, result) in group where !Task.isCancelled {
                    record(result, for: site)
                    enqueue()
                }
            }
            if !Task.isCancelled { measuring = false }
        }
    }
}
