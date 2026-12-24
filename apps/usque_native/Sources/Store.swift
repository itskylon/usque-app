import SwiftUI

extension String {
    var orDash: String { isEmpty ? "—" : self }
}

// usque.v1.DataPlaneMode is independent of the saved CONNECT-IP transport.
enum TunnelMode: Int {
    case connectIP = 1, l4 = 2
    var title: String { self == .l4 ? "L4 TCP" : "CONNECT-IP" }
}

struct Session {
    let raw: Wire
    var phase: Int { raw.int(1) }
    var connected: Bool { phase == 5 || phase == 6 }
    var tunnelMode: TunnelMode? { connected ? TunnelMode(rawValue: raw.int(19)) : nil }
    var transportLabel: String { tunnelMode == .l4 ? "L4 / H3" : raw.string(2).orDash }
    var canStop: Bool { (2...7).contains(phase) }
    var needsNetworkRecovery: Bool {
        phase == 10 && raw.message(8)?.string(1) == EngineError.recoveryCode
            && !raw.messages(15).contains { $0.int(2) == 3 }
    }
    var label: String {
        L([1: "未连接", 2: "准备中", 3: "连接中", 4: "连接中", 5: "已连接", 6: "连接受限",
           7: "重连中", 8: "断开中", 10: "连接错误"][phase] ?? "等待引擎")
    }
    var protection: String {
        L([1: "代理模式不适用", 2: "未开启", 3: "保护中", 5: "保护异常"][raw.int(9)] ?? "—")
    }
    var stats: Wire { raw.message(6) ?? Wire() }
    var exit: Wire { raw.message(7) ?? Wire() }
    var address: String { exit.string(1).isEmpty ? exit.string(2) : exit.string(1) }
    var geo: Wire { exit.message(3) ?? exit.message(4) ?? Wire() }
    var duration: String {
        let t = stats.int(1)
        return connected ? String(format: "%02d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : "—"
    }
    func frontend(_ kind: Int) -> Wire? { raw.messages(15).first { $0.int(1) == kind } }
    func active(_ kind: Int) -> Bool { frontend(kind)?.int(2) == 3 }
}

enum Setting: String {
    case tun = "frontends.tunnel", socks = "frontends.socks5", http = "frontends.http"
    case system = "proxy.system_proxy", chain = "chain_exit", kill = "kill_switch"
    case dataPlane = "data_plane", transport, family = "ip_policy", mtu, auto = "auto_connect"
    case socksPort = "proxy.socks5_listeners", httpPort = "proxy.http_listeners"

    var keys: (Int,Int) {
        switch self {
        case .tun: return (15,1)
        case .socks: return (15,2)
        case .http: return (15,3)
        case .system: return (13,3)
        case .chain: return (22,1)
        case .kill: return (0,11)
        case .dataPlane: return (0,19)
        case .transport: return (0,4)
        case .family: return (0,6)
        case .mtu: return (0,7)
        case .auto: return (0,12)
        case .socksPort: return (13,1)
        case .httpPort: return (13,2)
        }
    }
    var isPort: Bool { self == .socksPort || self == .httpPort }
    func value(in profile: Wire) -> Int {
        let (parent, field) = keys
        let data = parent == 0 ? profile : (profile.message(parent) ?? Wire())
        if isPort {
            let port = data.strings(field).first?.split(separator: ":").last
            return port.flatMap { Int($0) } ?? 0
        }
        return data.int(field)
    }

    func edit(_ profile: Wire, to value: Int) throws -> Wire {
        let (parent, field) = keys
        if parent == 0 { return profile.setting(field, value) }
        let data = profile.message(parent) ?? Wire()
        if isPort {
            guard (1...65535).contains(value) else { throw EngineError.rejected("INVALID_PORT") }
            let current = data.strings(field)
            var next = data.removing(field)
            for address in current.isEmpty ? ["127.0.0.1:0"] : current {
                guard let split = address.lastIndex(of: ":") else { throw EngineError.invalidResponse }
                next = next.appending(field, String(address[...split]) + String(value))
            }
            return profile.setting(parent, next)
        }
        return profile.setting(parent, data.setting(field, value))
    }
}

@MainActor final class Store: ObservableObject {
    let monitor = NetworkMonitor()
    let host: EngineHosting
    init(host: EngineHosting? = nil) { self.host = host ?? EngineHost() }
    @Published var engine: Engine?
    @Published var session = Session(raw: Wire()) {
        didSet { if recoveryFailed && !session.needsNetworkRecovery { recoveryFailed = false } }
    }
    @Published private(set) var recoveryFailed = false
    @Published var caps = Wire()
    @Published var catalog = Wire()
    @Published var samples: [(down: Double, up: Double)] = []
    @Published var busy = false
    @Published var starting = false
    // Resolve a visible notice again when the interface language changes.
    @Published private var noticeText: (() -> String?)?
    var notice: String? { noticeText?() }
    @Published var failed = false
    @Published var diagnostic = Wire()
    @Published var section = SectionID.home
    var requestedSite: TestSite?
    @Published var routeTrace: RouteTrace?
    #if UI_CHECK
    var routePreview: (origin: RouteOrigin, site: TestSite?, result: SiteObservation?, period: TrafficPeriod)?
    #endif

    func showTraffic(site: TestSite? = nil) {
        requestedSite = site
        section = .traffic
    }
    private var polling: Task<Void, Never>?
    private var generation = 0

    var accountID: String { catalog.string(2) }
    var profiles: [Wire] { catalog.messages(1) }
    var current: Wire { profiles.first(where: { $0.string(1) == accountID }) ?? Wire() }
    var profile: Wire { catalog.message(4) ?? current }
    var ready: Bool { engine != nil && session.phase != 0 && !accountID.isEmpty }
    var editable: Bool { ready && !busy && caps.int(25) == 1 }
    var tunnelMode: TunnelMode { TunnelMode(rawValue: value(.dataPlane)) ?? .connectIP }
    var supportsL4: Bool {
        // Proxy-only sessions do not require the privileged macOS TUN helper.
        caps.int(26) == 1 && caps.int(28) == 1 && (!enabled(.tun) || caps.int(27) == 1)
    }
    var canEditMode: Bool {
        editable && (session.connected || session.phase == 1 || session.phase == 10)
            && (supportsL4 || tunnelMode == .l4)
    }
    var checking: Bool { (1...3).contains(diagnostic.int(2)) }
    var actionTitle: String {
        if starting { return L("启动中") }
        if !ready { return L("重新加载") }
        return session.canStop ? (session.connected ? L("断开") : L("取消连接")) : (session.phase == 10 ? L("重试") : L("连接"))
    }
    func value(_ key: Setting) -> Int { key.value(in: profile) }
    func enabled(_ key: Setting) -> Bool { value(key) == 1 }
    func binding(_ key: Setting) -> Binding<Bool> {
        Binding(get: { self.enabled(key) }, set: { self.save(key, $0 ? 1 : 0) })
    }
    func addresses(_ kind: Int) -> [String] {
        let live = session.frontend(kind)?.strings(3) ?? []
        return live.isEmpty ? profile.message(13)?.strings(kind == 2 ? 1 : 2) ?? [] : live
    }
    func message(_ text: @autoclosure @escaping () -> String?, error: Bool = false) {
        failed = error
        noticeText = text
    }

    func start() {
        guard !starting, !busy else { return }
        starting = true
        polling?.cancel()
        message(nil)
        polling = Task {
            var takingOver = false
            while !Task.isCancelled {
                var borrowed = false
                do {
                    let path = try await host.start()
                    try Task.checkCancellation()
                    borrowed = !host.ownsProcess
                    let client = Engine(socketPath: path)
                    guard let capabilities = try await client.call(24).message(15) else {
                        throw EngineError.invalidResponse
                    }
                    caps = capabilities
                    engine = client
                    try await refresh(client, full: true)
                    try Task.checkCancellation()
                    starting = false
                    if !takingOver && host.ownsProcess && enabled(.auto) && session.phase == 1 {
                        toggle(background: true)
                    }
                    var tick = 0
                    while !Task.isCancelled {
                        try await Task.sleep(for: .seconds(1))
                        if busy { continue }
                        tick += 1
                        try await refresh(client, full: tick % 10 == 0)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    engine = nil
                    session = Session(raw: Wire())
                    samples = []
                    // A borrowed engine exits with its original owner. Allow its
                    // lock to drain, then reattach once. Never replay a user action.
                    if case EngineError.unavailable = error, borrowed, !takingOver {
                        takingOver = true
                        starting = true
                        diagnostic = Wire()
                        try? await Task.sleep(for: .seconds(1))
                        continue
                    }
                    starting = false
                    message(error.localizedDescription, error: true)
                    return
                }
            }
        }
    }

    private func refresh(_ client: Engine, full: Bool, sample: Bool = true) async throws {
        let previous = generation
        // Opt in to resolver and handshake location only on the local status
        // channel. Older engines safely ignore these fields.
        let next = try await client.call(10, Wire().setting(1, 1).setting(2, 1)).message(11)
        guard let next else { throw EngineError.invalidResponse }
        let list = full ? try await Self.readProfiles(client) : nil
        guard !Task.isCancelled, previous == generation else { return }
        if let list { catalog = list }
        let newSession = Session(raw: next)
        if !newSession.connected || newSession.stats.int(1) < session.stats.int(1) { samples = [] }
        session = newSession
        if sample && session.connected {
            samples.append((Double(session.stats.int(5)), Double(session.stats.int(4))))
            if samples.count > 60 { samples.removeFirst() }
        }
        if checking, let result = try? await client.call(38).message(19) { diagnostic = result }
    }

    private static func readProfiles(_ client: Engine) async throws -> Wire {
        guard let list = try await client.call(11, Wire().setting(1, 1)).message(12) else {
            throw EngineError.invalidResponse
        }
        return list
    }

    func perform(_ action: @escaping (Engine) async throws -> Void) {
        guard let engine, !busy, !starting else { return }
        generation += 1
        busy = true
        message(nil)
        Task {
            defer { busy = false }
            do {
                try await action(engine)
                try await refresh(engine, full: true, sample: false)
            } catch EngineError.rejected(EngineError.recoveryCode) {
                // A failed disconnect may already have stopped local listeners.
                do {
                    try await refresh(engine, full: false, sample: false)
                    if session.needsNetworkRecovery {
                        recoveryFailed = true
                    } else if session.phase == 10 {
                        message(EngineError.rejected(EngineError.recoveryCode).localizedDescription, error: true)
                    }
                } catch { message(error.localizedDescription, error: true) }
            } catch { message(error.localizedDescription, error: true) }
        }
    }

    func deleteAccount(id: String, name: String) {
        guard ready, !id.isEmpty, id != accountID, profiles.count > 1 else { return }
        perform { [self] client in
            // The original client may have renamed or switched accounts during confirmation.
            catalog = try await Self.readProfiles(client)
            guard !accountID.isEmpty, id != accountID, profiles.count > 1,
                  profiles.contains(where: { $0.string(1) == id && $0.string(2) == name }) else {
                message(L("账号列表已变更，请重新确认。"), error: true)
                return
            }
            do {
                _ = try await client.call(16, Wire().setting(1, id))
            } catch {
                // The engine persists removal before cleaning up credentials.
                if let latest = try? await Self.readProfiles(client) { catalog = latest }
                throw error
            }
        }
    }

    func reload() {
        if ready { perform { _ in } } else { start() }
    }

    // Only an explicit user action may ask the agent to restore host settings.
    // Reject a stale action if a different client has connected meanwhile.
    func recoverNetwork() {
        guard session.needsNetworkRecovery else { return }
        perform { [self] engine in
            try await refresh(engine, full: false, sample: false)
            guard session.needsNetworkRecovery else { return }
            recoveryFailed = false
            try await sendConnectionRequest(engine, stop: true)
            recoveryFailed = session.needsNetworkRecovery
        }
    }

    func toggle(background: Bool = false) {
        guard ready else { start(); return }
        let stop = session.canStop
        perform { [self] engine in
            try await sendConnectionRequest(engine, stop: stop, background: background)
        }
    }

    private func sendConnectionRequest(_ engine: Engine, stop: Bool, background: Bool = false) async throws {
        let request = Wire().setting(1, accountID).setting(2, caps.int(51)).setting(3, background ? 1 : 0)
        let response = try await engine.call(stop ? 13 : 12, stop ? Wire() : request)
        guard let state = response.message(11) else { throw EngineError.invalidResponse }
        session = Session(raw: state)
    }

    func save(_ key: Setting, _ value: Int) {
        guard editable, self.value(key) != value else { return }
        if key == .dataPlane {
            guard let mode = TunnelMode(rawValue: value), canEditMode, mode != tunnelMode,
                  mode != .l4 || supportsL4 else { return }
        }
        if key == .transport && tunnelMode == .l4 { return }
        if key == .tun && value == 1 && tunnelMode == .l4 && caps.int(27) != 1 { return }
        update { active in
            var fields = [key.rawValue]
            var next = try key.edit(active, to: value)
            if key == .http && value == 0 && Setting.system.value(in: active) == 1 {
                next = try Setting.system.edit(next, to: 0)
                fields.append(Setting.system.rawValue)
            }
            if key == .tun && value == 0 && Setting.kill.value(in: active) == 1 {
                throw EngineError.rejected("DISABLE_KILL_SWITCH_FIRST")
            }
            return (next, fields)
        }
    }

    func editRules(adding rule: Wire? = nil, removing id: String? = nil) {
        update { active in
            let routing = active.message(25) ?? Wire()
            var next = routing.removing(1)
            for old in routing.messages(1) where old.string(1) != id {
                next = next.appending(1, old)
            }
            if let rule { next = next.appending(1, rule) }
            return (active.setting(25, next), ["routing"])
        }
    }

    private func update(_ transform: @escaping (Wire) throws -> (Wire, [String])) {
        guard editable else { return }
        let id = accountID
        perform { [self] engine in
            let fresh = try await Self.readProfiles(engine)
            guard fresh.string(2) == id, let active = fresh.messages(1).first(where: { $0.string(1) == id })
            else { throw EngineError.rejected("PROFILE_CHANGED") }
            let (next, fields) = try transform(active)
            var request = Wire().setting(1, UUID().uuidString).setting(2, id).setting(3, next)
            for field in fields { request = request.appending(4, field) }
            guard let result = try await engine.call(41, request).message(22) else {
                throw EngineError.invalidResponse
            }
            if result.has(10) && result.int(10) == 0 { message(L("设置未保存，请刷新后重试。"), error: true); return }
            switch result.int(7) {
            case 1, 3: break
            case 2:
                // The tunnel selector reports the live mode while the engine reconnects.
                if !fields.contains(Setting.dataPlane.rawValue) { message(L("设置已保存，正在应用。")) }
            case 4: message(L("已保存，重新连接后生效。"))
            default: message(L("未确认新设置已生效，请检查运行状态。"), error: true)
            }
        }
    }

    func runDiagnostics() {
        perform { [self] client in
            let reply = try await client.call(checking ? 37 : 36, checking ?
                Wire().setting(1, diagnostic.string(1)) : Wire().setting(1, 1))
            guard let result = reply.message(19) else { throw EngineError.invalidResponse }
            diagnostic = result
        }
    }

    func stop() async throws {
        polling?.cancel()
        try await host.stop()
    }
}
