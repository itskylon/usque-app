import Foundation

struct RoutePoint: Equatable {
    let lon, lat: Double

    init(lon: Double, lat: Double) {
        self.lon = lon
        self.lat = lat
    }

    init?(_ wire: Wire) {
        guard wire.has(8), wire.has(9),
              (0...18_000_000).contains(wire.int(8)), (0...36_000_000).contains(wire.int(9)) else { return nil }
        self.init(lon: Double(wire.int(9)) / 100_000 - 180, lat: Double(wire.int(8)) / 100_000 - 90)
    }
}

struct RouteAtlas: Decodable {
    struct City: Decodable, Identifiable {
        let id, country: String
        let names: [String]
        let lon, lat: Double
        var point: RoutePoint { RoutePoint(lon: lon, lat: lat) }
        var name: String {
            let order: [AppLanguage] = [.en, .simplified, .traditional, .ja, .ko]
            return names[order.firstIndex(of: AppLanguage.current) ?? 0]
        }
        var region: String { AppLanguage.current.locale.localizedString(forRegionCode: country) ?? country }
        var label: String {
            switch AppLanguage.current {
            case .simplified, .traditional:
                if ["CN", "HK", "MO"].contains(country) {
                    return (AppLanguage.current == .simplified ? "中国" : "中國") + name
                }
                return country == "SG" || name == region ? name : region + name
            default: return ["HK", "MO", "SG"].contains(country) || name == region ? name : name + ", " + country
            }
        }
    }

    let land: [[Double]]
    let cities: [City]
    let airports: [String: String]

    static let shared: RouteAtlas = {
        if let url = Bundle.main.url(forResource: "RouteAtlas", withExtension: "json"),
           let data = try? Data(contentsOf: url), let atlas = try? JSONDecoder().decode(Self.self, from: data) {
            return atlas
        }
        return RouteAtlas(land: [], cities: [], airports: [:])
    }()

    func city(_ id: String?) -> City? {
        guard let id, !id.isEmpty else { return nil }
        return cities.first { $0.id == id }
    }

    func matching(_ name: String, country: String) -> City? {
        guard !name.isEmpty, !country.isEmpty else { return nil }
        let candidates = cities.filter { $0.country == country && $0.names.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }
        return candidates.count == 1 ? candidates[0] : nil
    }
}

// Changing a serving endpoint invalidates all site observations, even when the
// main tunnel is still up. Do not use configured-but-inactive chain settings.
struct ActiveChain: Decodable, Hashable {
    struct Profile: Decodable, Hashable { let name: String }
    struct Server: Decodable, Hashable {
        let ip, hostname: String
        let country_code, country_name: String?
    }
    let generation: UInt64
    let stage: String
    let current_profile: Profile?
    let current_server: Server?
    let active_endpoint: String?

    static func read(_ session: Session) -> ActiveChain? {
        guard session.connected, let json = session.raw.message(22)?.string(1),
              let chain = try? JSONDecoder().decode(ActiveChain.self, from: Data(json.utf8)),
              chain.stage == "connected" else { return nil }
        return chain
    }

    var title: String {
        if let cc = current_server?.country_code, let country = AppLanguage.current.locale.localizedString(forRegionCode: cc) {
            return country
        }
        return current_server?.country_name ?? current_profile?.name ?? current_server?.hostname ?? L("链式代理")
    }
}

struct RouteScope: Hashable {
    let account: String
    let instance: String
    let engine: ObjectIdentifier?
    let chain: ActiveChain?
    let ipv4, ipv6, family: String
    let reconnects: Int

    init(_ session: Session, account: String, engine: Engine? = nil) {
        self.account = account
        self.engine = engine.map(ObjectIdentifier.init)
        instance = session.connected ? session.raw.message(17)?.string(2) ?? "" : ""
        chain = ActiveChain.read(session)
        ipv4 = session.connected ? session.exit.string(1) : ""
        ipv6 = session.connected ? session.exit.string(2) : ""
        family = session.raw.string(3)
        reconnects = session.raw.int(11)
    }

    var canProbe: Bool { !instance.isEmpty && !account.isEmpty && engine != nil }

    func request(_ site: TestSite, locate: Bool) -> Wire {
        Wire().setting(1, account).setting(2, site.url.absoluteString).setting(3, instance).setting(4, locate ? 1 : 0)
    }
}

struct SiteObservation {
    let date: Date
    let response: Wire
    var status: Int { response.int(3) }
    var ok: Bool { response.string(7).isEmpty && (100...599).contains(status) }
    var ttfb: Double? { ok ? Double(response.int(4)) / 1000 : nil }
    var address: String { ok ? response.string(5) : "" }
    var withoutLocation: Self { Self(response: response.removing(6), date: date) }
    var detail: String {
        if ok { return "HTTP \(status)" }
        switch response.string(7) {
        case "stale": return L("连接已变化，请重新检测")
        case "invalid": return L("网站地址无效")
        case "timeout": return L("检测超时")
        case "dns": return L("无法解析域名")
        case "connect": return L("连接失败")
        case "tls": return L("TLS 握手失败")
        case "protocol": return L("无效响应")
        default: return L("暂无法检测")
        }
    }

    init(error: String) { self.init(response: Wire().setting(7, error)) }
    init(reply: Wire, scope: RouteScope) {
        guard let result = reply.message(32) else { self.init(error: "unavailable"); return }
        guard !scope.instance.isEmpty, result.string(1) == scope.account, result.string(2) == scope.instance else {
            self.init(error: "stale")
            return
        }
        self.init(response: result)
    }
    private init(response: Wire, date: Date = Date()) {
        self.response = response
        self.date = date
    }
}

// Keep only the latest session's estimate in memory. A failed lookup also
// gets a short cooldown so polling status never drives network requests.
struct RouteTrace {
    let scope: RouteScope
    let ports: TunnelPorts
    let code: String?
    let date = Date()
    var expires: Date { date.addingTimeInterval(code == nil ? 60 : 600) }
}

struct RouteNode: Identifiable, Equatable {
    enum Role: Int { case local, ingress, relay, exit, site }
    let role: Role
    let title: String
    let name: String
    var label: String?
    var point: RoutePoint?
    var address = ""
    var code = ""
    var date: Date?
    var id: Role { role }
    var host = ""
    var fromTrace = false
    var mapLabel: String {
        if role == .site && label == nil { return L("位置未知") }
        return label ?? name
    }

    var mapCaption: String {
        switch role {
        case .local: return L("起点")
        case .ingress:
            if code.isEmpty { return L("WARP 接入") }
            if point == nil { return L("WARP 接入 · 位置未知") }
            return String(format: L("WARP 接入（%@）"), code)
        case .relay: return L("链式代理")
        case .exit: return L("出口")
        case .site: return host
        }
    }

    var dashed: Bool { role == .relay || role == .exit || (role == .ingress && point == nil) }
    var symbol: String {
        switch role {
        case .local: return "desktopcomputer"
        case .ingress: return "antenna.radiowaves.left.and.right"
        case .relay: return "link"
        case .exit: return "cloud"
        case .site: return "globe"
        }
    }

    var ingressExplanation: String {
        if code.isEmpty { return L("本次连接未获得可用的机房代码。") }
        if fromTrace { return L("根据当前隧道的 Cloudflare trace 机房代码估算，可能与实际握手接入地不同。") }
        return L("接入地根据本次 WARP 握手返回的机房代码估算。")
    }

    static func validColo(_ code: String) -> String? {
        code.utf8.count == 3 && code.utf8.allSatisfy { (65...90).contains($0) } ? code : nil
    }

    static func handshake(_ session: Session) -> String? {
        guard session.connected, let quality = session.raw.message(17), !quality.string(2).isEmpty else { return nil }
        return validColo(quality.string(12))
    }

    static func nodes(session: Session, origin: RouteOrigin, site: TestSite?, observation: SiteObservation?,
                      trace: RouteTrace? = nil) -> [RouteNode] {
        let atlas = RouteAtlas.shared
        var result = [origin.node]
        guard session.connected else { return result }
        let hint = handshake(session)
        let code = hint ?? trace?.code ?? ""
        let fromTrace = hint == nil && !code.isEmpty
        let pop = atlas.city(atlas.airports[code])
        result.append(RouteNode(role: .ingress, title: L("WARP 接入"),
                                name: pop?.label ?? (code.isEmpty ? L("接入地未知") : code),
                                label: pop?.name, point: pop?.point, code: code,
                                date: fromTrace ? trace?.date : date(session.raw.message(17)?.int(1)),
                                fromTrace: fromTrace))
        if let relay = ActiveChain.read(session) {
            result.append(RouteNode(role: .relay, title: L("链式代理"), name: relay.title,
                                    address: relay.active_endpoint ?? relay.current_server?.ip ?? ""))
        }
        // An exit is an independent observation. Never pair a v6 peer with a v4 probe.
        let peer = site == nil ? "" : observation?.address ?? ""
        let v6 = peer.isEmpty ? session.exit.string(1).isEmpty : peer.contains(":")
        result.append(ipNode(.exit, address: session.exit.string(v6 ? 2 : 1), geo: session.exit.message(v6 ? 4 : 3),
                             fallback: L("位置未知"), date: date(session.exit.int(5))))
        if let site {
            var target = ipNode(.site, address: peer, geo: observation?.response.message(6),
                                fallback: site.url.host ?? site.title, date: observation?.date)
            target.host = site.url.host ?? L("目标网站")
            result.append(target)
        }
        return result
    }

    private static func date(_ ms: Int?) -> Date? {
        guard let ms, ms > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    private static func ipNode(_ role: Role, address: String, geo: Wire?, fallback: String, date: Date?) -> RouteNode {
        var node = RouteNode(role: role, title: role == .exit ? L("会话出口") : L("目标网站"),
                             name: fallback, address: address, date: date)
        guard !address.isEmpty, let geo, geo.string(1) == address else { return node }
        let country = geo.string(2).uppercased()
        let region = AppLanguage.current.locale.localizedString(forRegionCode: country) ?? geo.string(3)
        let rawCity = geo.string(5)
        let city = RouteAtlas.shared.matching(rawCity, country: country)
        let location = [rawCity, geo.string(4), region].first { !$0.isEmpty }
        guard let location else { return node }
        node = RouteNode(role: role, title: role == .exit ? L("出口 IP · 估算") : L("目标 IP · 估算"),
                         name: city?.label ?? location, label: city?.name ?? location,
                         point: RoutePoint(geo) ?? city?.point, address: address, date: date)
        return node
    }

    // Do not put the Mac's location, addresses, URLs or profile names on the clipboard.
    static func summary(_ nodes: [RouteNode]) -> String {
        nodes.map { node in
            if node.role == .local { return L("本机") }
            guard node.role != .relay, node.role != .site || node.point != nil else { return node.title }
            return node.title + " " + node.name
        }.joined(separator: " → ")
    }
}
