import Foundation

@MainActor enum PolicyModeChecks {
    // Exercise the actual Store state machine without granting system
    // permissions, binding the user's listener, or connecting a WARP account.
    private final class Fixture {
        var profile = Wire().setting(1, "demo").setting(19, 1)
            .setting(13, Wire().setting(1, "127.0.0.1:1088").setting(2, "127.0.0.1:1089").setting(3, 1))
        var session = Wire().setting(1, 1)
        var events = [String]()
        var failConnect = false
        var catalog: Wire { Wire().setting(1, profile).setting(2, "demo").setting(4, profile) }
        func call(_ field: Int, _ body: Wire) throws -> Wire {
            switch field {
            case 10: break
            case 11: return Wire().setting(12, catalog)
            case 41:
                precondition(session.int(1) == 1)
                profile = body.message(3)!
                precondition(Setting.system.value(in: profile) == 0)
                return Wire().setting(22, Wire().setting(7, 1).setting(10, 1))
            case 12:
                if failConnect { throw EngineError.rejected("CONNECT_FAILED") }
                session = Wire().setting(1, 5).setting(19, profile.int(19))
                for kind in 1...3 where profile.message(15)?.int(kind) == 1 {
                    let address = profile.message(13)?.string(kind - 1) ?? ""
                    session = session.appending(15, Wire().setting(1, kind).setting(2, 3).setting(3, address))
                }
                events.append(Setting.tun.value(in: profile) == 1 ? "tun" : "local")
            case 13:
                events.append("stop")
                session = Wire().setting(1, 1)
            default: throw EngineError.invalidResponse
            }
            return Wire().setting(11, session)
        }
    }

    // The fake listener checks that the recovery marker precedes acquisition.
    // No integration process can open the installed engine or change preferences.
    private static func checkAgentProxy() async throws {
        let runtime = PolicyRuntime(), config = PolicyConfig(rules: [], routes: [:], nodes: [],
                                                             warpSocks: 0, warpHTTP: 0)
        let proxy = PolicyProxy(runtime: runtime)
        let dir = proxy.testDirectory, legacy = dir.appendingPathComponent("journal.json")
        defer {
            runtime.stop()
            try? FileManager.default.removeItem(at: dir)
        }
        do { try await proxy.send(.enable); preconditionFailure("An ordinary listener cannot acquire a lease") }
        catch EngineError.rejected("MACOS_PROXY_AGENT_REQUIRED") {}
        precondition(!proxy.pending)

        var launches = 0
        runtime.makeTestService = {
            launches += 1
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/sh")
            helper.arguments = ["-c", """
            count=0
            while IFS= read -r line; do
                case "$line" in
                    proxy-enable)
                        [ -f "$1/agent.pending" ] && [ ! -e "$1/journal.json" ] || exit 1
                        count=$((count+1))
                        case "$count" in
                            1|2) echo OK ;;
                            3) echo ERR SYSTEM_PROXY_CONFLICT ;;
                            4) echo ERR SYSTEM_PROXY_RECOVERY_PENDING ;;
                            5) echo UNKNOWN ;;
                            *) exit 1 ;;
                        esac ;;
                    proxy-disable) echo OK ;;
                    *dashboard*) echo '{}' ;;
                    '{'*) echo READY ;;
                    *) exit 1 ;;
                esac
            done
            """, "fixture", dir.path]
            return helper
        }
        try await runtime.apply(config)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Data("legacy".utf8).write(to: legacy)
        var recoveries = [PolicyProxy.Recovery]()
        proxy.simulateRecovery = { kind in
            recoveries.append(kind)
            guard kind == .legacyInteractive else { throw EngineError.rejected("SYSTEM_PROXY_PERMISSION_REQUIRED") }
            try FileManager.default.removeItem(at: legacy)
        }
        do { try await proxy.send(.enable); preconditionFailure("Must recover the old journal first") }
        catch EngineError.rejected("SYSTEM_PROXY_PERMISSION_REQUIRED") {}
        precondition(proxy.pending)
        try await proxy.send(.disable)
        precondition(!proxy.pending && recoveries == [.legacy, .legacyInteractive])
        for _ in 0..<2 {
            try await proxy.send(.enable)
            precondition(proxy.pending)
            try await runtime.apply(config)
            let journal = try await runtime.journal(after: 0, close: "", clear: false)
            precondition(journal == Data("{}".utf8))
            try await proxy.send(.disable)
            precondition(!proxy.pending)
        }
        precondition(launches == 1)
        do { try await proxy.send(.enable); preconditionFailure() }
        catch EngineError.rejected("SYSTEM_PROXY_CONFLICT") {}
        precondition(!proxy.pending)
        do { try await proxy.send(.enable); preconditionFailure() }
        catch EngineError.rejected("SYSTEM_PROXY_RECOVERY_PENDING") {}
        precondition(proxy.pending)
        try await proxy.send(.recover)
        do { try await proxy.send(.enable); preconditionFailure() }
        catch EngineError.invalidResponse {}
        precondition(proxy.pending)
        try await proxy.send(.disable)
        do { try await proxy.send(.enable); preconditionFailure() }
        catch EngineError.unavailable {}
        runtime.stop()
        precondition(proxy.pending && proxy.agentRecoveryOnly)
        do { try await proxy.send(.recover); preconditionFailure() }
        catch EngineError.rejected("SYSTEM_PROXY_PERMISSION_REQUIRED") {}
        precondition(proxy.pending && recoveries.last == .agent)
        proxy.simulateRecovery = { kind in precondition(kind == .agent) }
        try await proxy.send(.recover)
        precondition(!proxy.pending)
        print("PASS Agent lease across two toggles, legacy migration, refusal, malformed reply, EOF and recovery")
    }

    static func run() async throws {
        try await checkAgentProxy()
        let fixture = Fixture()
        let host = TestHost(socket: "/nonexistent")
        host.starts = 2
        let store = Store(host: host), engine = Engine(socketPath: host.socket)
        await engine.simulate { field, body in
            try await MainActor.run { try fixture.call(field, body) }
        }
        store.caps = Wire().setting(1, 1).setting(2, 1).setting(3, 1).setting(25, 1)
        store.engine = engine
        store.catalog = fixture.catalog
        store.session = Session(raw: fixture.session)
        store.caps = store.caps.setting(1, 0)
        precondition(store.canRepairService)
        store.caps = store.caps.setting(1, 1)
        precondition(store.canRepairService, "System proxy support is independent of TUN")
        store.caps = store.caps.setting(4, 1)
        precondition(!store.canRepairService)
        let global = NetworkMode(warp: true, systemProxy: false)
        let mixed = NetworkMode(warp: true, systemProxy: true)
        let original = fixture.profile
        for (mode, profile, errorCode) in [
            (global, original.setting(19, 2), "WARP_TUN_REQUIRED"),
            (global, try Setting.socksPort.edit(Setting.socks.edit(original, to: 1), to: 1090), "POLICY_LOOPBACK_REQUIRED"),
            (mixed, original.setting(11, 1), "DISABLE_KILL_SWITCH_FIRST"),
            (mixed, try Setting.socksPort.edit(original, to: 1090), "POLICY_LOOPBACK_REQUIRED"),
            (mixed, original.setting(13, Wire().setting(1,"0.0.0.0:1088")), "POLICY_LOOPBACK_REQUIRED"),
            (mixed, original.setting(13, Wire().setting(7,"user")), "POLICY_PROXY_AUTH")
        ] {
            do { _ = try mode.plan(profile, caps: store.caps); preconditionFailure(errorCode) }
            catch EngineError.rejected(let code) { precondition(code == errorCode) }
        }
        let custom = try mixed.plan(Setting.httpPort.edit(original, to: 4567), caps: store.caps)
        precondition(Setting.httpPort.value(in: custom.profile) == 4567)
        let company = PolicyRule(type: "DOMAIN-SUFFIX", value: "corp.example", target: "KNGROUP")
        let group = PolicyGroup(name: "test", type: "select", options: ["DIRECT"], selected: "DIRECT")
        let snapshot = PolicySnapshot(groups: [group], rules: [company], skipped: 0)
        let center = store.policies
        center.fixture(PolicyLibrary(snapshot: snapshot), times: [:], file: URL(fileURLWithPath: "/nonexistent/library"))
        defer { center.shutdown() }
        await store.startProxyRecovery()
        center.runtime.simulateApply = { config in
            fixture.events.append(config.warpSocks == 0 ? "block" : "forward")
        }
        var fail: PolicyProxy.Command?
        var failure = EngineError.rejected("DENIED")
        store.proxy.simulate = { command in
            if command == fail { throw failure }
            fixture.events.append(command.rawValue)
        }
        try await store.changeMode(warp: false, systemProxy: true)
        precondition(center.active && !store.warpOn && store.systemProxyOn)
        precondition(fixture.events == ["block", "enable"])
        let preview = try await center.preview(host: "git.corp.example", port: 443)
        precondition(preview.candidates == ["WARP"])
        fixture.profile = fixture.profile.setting(19, 2)
        store.caps = store.caps.setting(1, 0)
        try await store.changeMode(warp: true, systemProxy: true)
        precondition(store.warpOn && store.systemProxyOn && !store.session.active(1))
        precondition(center.ports == PolicyPorts(socks: 1088, http: 1089))
        precondition(fixture.events.suffix(2) == ["local", "forward"])
        // A proxy-only WARP listener cannot take over system traffic.
        let beforeOff = fixture.events
        precondition(store.session.tunnelMode == .l4)
        for tun in [0, 1] {
            store.caps = store.caps.setting(1, tun)
            do { try await store.changeMode(warp: true, systemProxy: false); preconditionFailure() }
            catch EngineError.rejected("WARP_TUN_REQUIRED") {}
            precondition(store.systemProxyOn && center.active && fixture.events == beforeOff)
        }
        let modeTool = MCPEngineTools.tools.first { $0.name == "network_mode_set" }!
        do {
            try modeTool.validate(["warp": true, "system_proxy": false, "allow_local_only": true])
            preconditionFailure("A local-only fallback would leave apps outside WARP")
        } catch is MCPError {}
        store.caps = store.caps.setting(27, 1)
        try await store.changeMode(warp: true, systemProxy: false)
        precondition(store.session.active(1) && store.session.tunnelMode == .l4)
        precondition(!store.systemProxyOn && !center.active && !store.localWarpOnly)
        precondition(fixture.events.suffix(4) == ["block", "stop", "tun", "disable"])
        try await store.changeMode(warp: true, systemProxy: true)
        precondition(store.systemProxyOn && center.synchronized && !store.session.active(1))
        store.caps = store.caps.setting(27, 0)
        print("PASS L4 holds rule proxy until WARP TUN is active, with no local-only fallback")
        try await store.changeMode(warp: false, systemProxy: true)
        precondition(fixture.events.suffix(2) == ["block", "stop"])
        precondition(!store.warpOn && store.systemProxyOn && center.synchronized)
        fail = .disable
        do { try await store.changeMode(warp: false, systemProxy: false); preconditionFailure() }
        catch EngineError.rejected("DENIED") {}
        precondition(store.proxyManaged && !store.proxyRecoveryPending && center.active)
        for problem in [EngineError.rejected("SYSTEM_PROXY_RECOVERY_PENDING"), .unavailable, .invalidResponse] {
            failure = problem
            do { try await store.changeMode(warp: false, systemProxy: false); preconditionFailure() }
            catch { precondition(store.proxyRecoveryPending && store.modeTitle == L("代理待恢复")) }
            precondition(store.systemProxyOn && center.active)
            fail = nil
            try await store.changeMode(warp: false, systemProxy: false)
            precondition(!store.systemProxyOn && !center.active)
            try await store.changeMode(warp: false, systemProxy: true)
            fail = .disable
        }
        failure = .rejected("DENIED")
        fail = nil
        try await store.changeMode(warp: false, systemProxy: false)
        precondition(!store.warpOn && !store.systemProxyOn && !center.active)
        do {
            try await store.changeMode(warp: true, systemProxy: false)
            preconditionFailure()
        } catch EngineError.rejected("WARP_TUN_REQUIRED") {}
        fixture.profile = fixture.profile.setting(19, 1)
        try await store.changeMode(warp: true, systemProxy: false)
        precondition(store.session.active(1) && !store.systemProxyOn)
        fail = .enable
        do { try await store.changeMode(warp: true, systemProxy: true); preconditionFailure() }
        catch EngineError.rejected("DENIED") {}
        precondition(store.session.active(1) && !store.systemProxyOn && !center.active)
        fail = nil
        try await store.changeMode(warp: true, systemProxy: true)
        precondition(store.systemProxyOn && !store.session.active(1))
        store.caps = store.caps.setting(1, 0)
        do { try await store.changeMode(warp: true, systemProxy: false); preconditionFailure() }
        catch EngineError.rejected("WARP_TUN_REQUIRED") {}
        precondition(store.session.tunnelMode == .connectIP && store.systemProxyOn && center.active)
        store.caps = store.caps.setting(1, 1)
        fixture.failConnect = true
        do { try await store.changeMode(warp: true, systemProxy: false); preconditionFailure() }
        catch EngineError.rejected("CONNECT_FAILED") {}
        precondition(store.systemProxyOn && center.active && !store.warpOn)
        fixture.failConnect = false
        try await store.changeMode(warp: true, systemProxy: false)
        precondition(store.session.active(1) && !store.systemProxyOn)
        precondition(fixture.events.last == "disable")
        try await store.changeMode(warp: false, systemProxy: false)
        try await store.changeMode(warp: false, systemProxy: true)
        store.caps = store.caps.setting(1, 0)
        precondition(!store.canRepairService)
        center.disable()
        for _ in 0..<50 where store.systemProxyOn { try await Task.sleep(for: .milliseconds(5)) }
        precondition(!store.systemProxyOn && fixture.events.last == "recover")
        center.runtime.simulateApply = { _ in throw EngineError.unavailable }
        let oldEvents = fixture.events
        do { try await store.changeMode(warp: false, systemProxy: true); preconditionFailure() }
        catch EngineError.rejected("POLICY_START_FAILED") {}
        precondition(!store.systemProxyOn && !center.active && fixture.events == oldEvents)
        print("PASS dual switches, company guard, TUN capability, proxy ordering, rollback and failures")
    }
}
