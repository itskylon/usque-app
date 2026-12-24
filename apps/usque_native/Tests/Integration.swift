import Foundation

@MainActor final class TestHost: EngineHosting {
    let socket: String
    var starts = 0
    var ownsProcess: Bool { starts > 1 }
    init(socket: String) { self.socket = socket }
    func start() async throws -> String {
        starts += 1
        return starts == 1 ? socket : socket + ".new"
    }
    func stop() async throws {}
}

// Always create the engine here. The write tests cannot target an existing socket.
@main @MainActor struct Integration {
    static func checkL4Timings() throws {
        let session = Wire().setting(1, 5).setting(19, 2)
        let legacy = Wire().setting(21, 54000)
        precondition(Session(raw: session.setting(20, legacy)).l4Timings == nil)
        let empty = Session(raw: session.setting(20, legacy.setting(24, Wire())))
        precondition(empty.l4Timings != nil && empty.l4Timings?.connect == nil)
        let dns = Wire().setting(1, 2).setting(2, 12345).setting(3, 456).setting(4, 12345).setting(5, 12801)
        let queue = Wire().setting(1, 1) // zero microseconds is a valid measurement
        let connect = Wire().setting(1, 1).setting(2, 72000).setting(3, 72000).setting(4, 72000).setting(5, 72000)
        let timings = Wire().setting(1, dns).setting(2, queue).setting(3, connect)
        let snapshot = session.setting(20, legacy.setting(24, timings))
        guard let current = Session(raw: try Wire(data: snapshot.data)).l4Timings,
              let resolved = current.dns else { throw EngineError.invalidResponse }
        precondition(resolved.samples == 2 && resolved.firstUS == 12345 && resolved.latestUS == 456)
        precondition(resolved.maxUS == 12345 && resolved.averageUS == 6400.5)
        precondition(current.queue?.averageUS == 0 && current.connect?.latestUS == 72000)
        let partial = snapshot.setting(1, 6).setting(20, legacy.setting(24, timings.removing(1).setting(2, Wire())))
        guard let limited = Session(raw: partial).l4Timings else { throw EngineError.invalidResponse }
        precondition(limited.dns == nil && limited.queue == nil && limited.connect?.samples == 1)
        precondition(Session(raw: snapshot.setting(19, 1)).l4Timings == nil)
        precondition(Session(raw: snapshot.setting(1, 7)).l4Timings == nil)
        print("PASS L4 timing stages, fractional means, empty samples, legacy engines and stale sessions")
    }

    static func main() async throws {
        try checkL4Timings()
        let stats = Wire().setting(4, 512).setting(5, 1536)
        let snapshot = Wire().setting(1, 5).setting(6, stats)
        precondition(Session(raw: snapshot).tunnelMode == nil)
        precondition(Session(raw: snapshot.setting(19, 1)).tunnelMode == .connectIP)
        precondition(Session(raw: snapshot.setting(19, 2)).transportLabel == "L4 / H3")
        precondition(Session(raw: snapshot.setting(19, 2).setting(1, 1)).tunnelMode == nil)
        precondition(Session(raw: snapshot).menuRate == "↓ 1.5 KB/s  ↑ 512 B/s")
        let idle = Session(raw: snapshot.setting(1, 6).setting(6, Wire()))
        precondition(idle.menuRate == "↓ 0 B/s  ↑ 0 B/s")
        for phase in [1, 3, 7, 8, 10] {
            precondition(Session(raw: snapshot.setting(1, phase)).menuRate == "—")
        }
        precondition(Session(raw: Wire().setting(1, 5)).menuRate == "—")
        print("PASS menu download, upload, idle, missing and stale rates")
        try checkLanguages()
        try await checkMonitor()
        try checkTrafficHistory()
        try checkRoutes()
        try await checkOrigin()
        guard EnrollmentAuthorization.team(" KnWork ") == "knwork",
              EnrollmentAuthorization.team("knwork.example") == nil,
              EnrollmentAuthorization.team("-knwork") == nil else { throw EngineError.invalidResponse }
        let callback = "com.cloudflare.warp://knwork.cloudflareaccess.com/auth?token=fixture"
        for (input, valid) in [
            (callback, true), (callback + "&token=second", false), (callback + "#fragment", false),
            (callback.replacingOccurrences(of: "knwork", with: "other"), false),
            (callback.replacingOccurrences(of: ".com/", with: ".com.invalid/"), false),
            (callback.replacingOccurrences(of: "com.cloudflare.warp:", with: "https:"), false)
        ] {
            guard let url = URL(string: input), EnrollmentAuthorization.accepts(url, for: "knwork") == valid
            else { throw EngineError.invalidResponse }
        }
        print("PASS synthetic Zero Trust callback checks")
        let name = EnrollmentAuthorization.accountName(team:existing:)
        precondition(name("knwork", ["Default"]) == "knwork")
        precondition(name("knwork", ["KnWork"]) == "knwork (macOS)")
        precondition(name("knwork", ["knwork", "knwork (macOS)"]) == "knwork (macOS 2)")
        let longTeam = String(repeating: "a", count: 63)
        precondition(name(longTeam, [longTeam]).count == 64)
        print("PASS separate local names for repeated Zero Trust enrollment")
        let path = URL(fileURLWithPath: "/private/tmp/usque-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let socket = path.appendingPathComponent("ctl.sock").path
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
        child.arguments = ["--socket", socket, "--config", path.appendingPathComponent("test.json").path, "--parent-pid", String(getpid())]
        child.environment = ["HOME": path.path, "CFFIXED_USER_HOME": path.path, "PATH": "/usr/bin:/bin"]
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
            try? FileManager.default.removeItem(at: path)
        }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: socket) {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard child.isRunning else { throw EngineError.unavailable }
        let engine = Engine(socketPath: socket)
        let store = Store()
        store.engine = engine
        store.caps = try await engine.call(24).message(15) ?? Wire()
        store.session = Session(raw: try await engine.call(10).message(11) ?? Wire())
        store.catalog = try await engine.call(11,Wire().setting(1,1)).message(12) ?? Wire()
        // The temporary profile is isolated, but macOS service recovery is host-wide.
        // Require an explicit expectation so a new recovery error still fails a normal run.
        let recovery = ProcessInfo.processInfo.environment["USQUE_TEST_EXPECT_RECOVERY"] == "1"
        func isIdle(_ session: Session) -> Bool {
            if !recovery { return session.phase == 1 }
            return session.phase == 10
                && session.raw.message(8)?.string(1) == "MACOS_AGENT_RECOVERY_UNCONFIRMED"
                && session.raw.messages(15).isEmpty
        }
        guard store.editable, isIdle(store.session) else { throw EngineError.invalidResponse }
        print("PASS isolated Rust startup", recovery ? "(host recovery pending)" : "(disconnected)")
        if !recovery {
            // A stale button must fetch the current state before requesting cleanup.
            let oldError = Wire().setting(1, EngineError.recoveryCode)
            store.session = Session(raw: Wire().setting(1, 10).setting(8, oldError))
            store.recoverNetwork()
            try await wait(store)
            guard isIdle(store.session), !store.recoveryFailed, store.notice == nil else {
                throw EngineError.invalidResponse
            }
            store.recoverNetwork()
            precondition(!store.busy)
            print("PASS stale recovery and idle action guard")
        }
        let active = store.accountID
        let usage = try await TrafficReport.load(engine: engine, profile: active, period: .week)
        precondition(usage.bytes == nil)
        let cleared = try await TrafficReport.load(engine: engine, profile: active, period: .week, clear: true)
        precondition(cleared.bytes == nil)
        let unavailable = try await engine.call(56, Wire().setting(1, active).setting(2, "https://example.com/"))
        precondition(unavailable.message(32)?.string(7) == "unavailable")
        print("PASS isolated traffic history and disconnected website probe")
        let extraID = UUID().uuidString.lowercased()
        let extra = store.profile.setting(1, extraID).setting(2, "Temporary")
        _ = try await engine.call(15, Wire().setting(1, extra))
        store.reload()
        try await wait(store)
        precondition(store.profiles.count == 2 && store.accountID == active)
        store.deleteAccount(id: active, name: store.current.string(2))
        precondition(!store.busy)
        // Simulate the original client renaming the account while the dialog is open.
        _ = try await engine.call(46, Wire().setting(1, extraID).setting(2, "Renamed"))
        store.deleteAccount(id: extraID, name: "Temporary")
        while store.busy { try await Task.sleep(for: .milliseconds(20)) }
        precondition(store.failed && store.profiles.count == 2)
        store.deleteAccount(id: extraID, name: "Renamed")
        try await wait(store)
        precondition(store.profiles.map { $0.string(1) } == [active] && store.accountID == active)
        store.deleteAccount(id: active, name: store.current.string(2))
        precondition(!store.busy)
        print("PASS account deletion, stale confirmation, active and last account guards")
        try await checkTunnelModes(store)
        let keep = store.value(.httpPort)
        for (key, value) in [(Setting.socksPort, 1088),(.transport,2),(.family,4),(.mtu,1400),(.http,1),(.socks,1)] {
            store.save(key, value)
            try await wait(store)
            guard store.value(key) == value && store.value(.httpPort) == keep else { throw EngineError.rejected(key.rawValue) }
            print("PASS save/read", key.rawValue)
        }
        let id = UUID().uuidString.lowercased()
        let rule = Wire().setting(1,id).setting(2,"domain").setting(3,"example.test").setting(4,"proxy")
        store.editRules(adding: rule)
        try await wait(store)
        guard store.profile.message(25)?.messages(1).first?.string(1) == id else { throw EngineError.invalidResponse }
        store.editRules(removing: id)
        try await wait(store)
        guard store.profile.message(25)?.messages(1).isEmpty != false else { throw EngineError.invalidResponse }
        print("PASS routing add and remove")
        let original = Wire().setting(13, Wire().appending(1,"[::1]:77").appending(1,"127.0.0.1:77").setting(90,35))
        let result = try Setting.socksPort.edit(original,to:1088)
        guard result.message(13)?.strings(1) == ["[::1]:1088","127.0.0.1:1088"],
              result.message(13)?.int(90) == 35 else { throw EngineError.invalidResponse }
        print("PASS dual-stack listener and unknown fields")
        // Move only our isolated endpoint to simulate losing the borrowed engine.
        let host = TestHost(socket: socket)
        let observer = Store(host: host)
        observer.start()
        for _ in 0..<100 where !observer.ready { try await Task.sleep(for: .milliseconds(30)) }
        guard observer.ready, !host.ownsProcess else { throw EngineError.invalidResponse }
        try FileManager.default.moveItem(atPath: socket, toPath: socket + ".new")
        for _ in 0..<150 where !observer.ready || !host.ownsProcess {
            try await Task.sleep(for: .milliseconds(30))
        }
        guard observer.ready, isIdle(observer.session), host.starts == 2 else { throw EngineError.unavailable }
        try await observer.stop()
        print("PASS engine handover without connecting")
    }

    static func checkTunnelModes(_ store: Store) async throws {
        let caps = store.caps
        let catalog = store.catalog
        let tun = try Setting.tun.edit(store.profile, to: 1)
        store.catalog = catalog.setting(4, tun)
        store.caps = caps.setting(27, 0)
        precondition(!store.supportsL4)
        store.caps = caps.setting(27, 1)
        precondition(store.supportsL4)
        store.catalog = catalog
        store.caps = caps.setting(26, 0)
        store.save(.dataPlane, 2)
        precondition(!store.busy && !store.canEditMode)
        store.caps = caps
        if store.enabled(.tun) {
            store.save(.socks, 1)
            try await wait(store)
            store.save(.kill, 0)
            try await wait(store)
            store.save(.tun, 0)
            try await wait(store)
        }
        for (key, value) in [(Setting.socksPort, 1088), (.httpPort, 1089), (.socks, 1), (.http, 1)] {
            store.save(key, value)
            try await wait(store)
            precondition(store.value(key) == value)
        }
        precondition(store.canEditMode && store.tunnelMode == .connectIP)
        let proxy = store.profile.message(13)?.data
        for transport in [1, 3] {
            store.save(.transport, transport)
            try await wait(store)
            for mode in [TunnelMode.l4, .connectIP] {
                store.save(.dataPlane, mode.rawValue)
                try await wait(store)
                precondition(store.tunnelMode == mode && store.current.int(19) == mode.rawValue)
                precondition(store.value(.transport) == transport && store.profile.message(13)?.data == proxy)
                precondition(store.session.tunnelMode == nil)
                if mode == .l4 {
                    store.save(.transport, 2)
                    precondition(!store.busy)
                    store.caps = caps.setting(26, 0)
                    precondition(store.canEditMode) // An older engine must still allow returning to CONNECT-IP.
                }
                store.caps = caps
            }
        }
        print("PASS CONNECT-IP / L4 round trips, capabilities, transport and listener preservation")
    }

    static func wait(_ store: Store) async throws {
        while store.busy { try await Task.sleep(for: .milliseconds(20)) }
        if store.failed { print(store.notice ?? "Failure"); throw EngineError.invalidResponse }
    }
}
