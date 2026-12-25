import Foundation

struct NetworkMode {
    let warp: Bool
    let systemProxy: Bool

    // Plan against the fresh profile, before disconnecting or requesting rights.
    // The engine's legacy system proxy points directly at its HTTP frontend.
    func plan(_ profile: Wire, caps: Wire) throws -> (profile: Wire, fields: [String]) {
        guard warp else { return (profile, []) }
        var next = profile, fields = [String]()
        func set(_ key: Setting, _ enabled: Bool) throws {
            let value = enabled ? 1 : 0
            guard key.value(in: next) != value else { return }
            next = try key.edit(next, to: value)
            fields.append(key.rawValue)
        }
        if systemProxy {
            guard Setting.kill.value(in: profile) == 0 else { throw EngineError.rejected("DISABLE_KILL_SWITCH_FIRST") }
            let proxy = profile.message(13) ?? Wire()
            guard proxy.string(7).isEmpty else { throw EngineError.rejected("POLICY_PROXY_AUTH") }
            let auto = Setting.socks.value(in: profile) == 0 && Setting.http.value(in: profile) == 0
            var available = false
            for (key, kind, port) in [(Setting.socks, 2, 1088), (.http, 3, 1089)] {
                guard caps.int(kind) == 1, auto || key.value(in: profile) == 1 else { continue }
                let addresses = proxy.strings(kind - 1)
                if addresses.isEmpty && auto {
                    let portKey: Setting = kind == 2 ? .socksPort : .httpPort
                    next = try portKey.edit(next, to: port)
                    fields.append(portKey.rawValue)
                } else {
                    guard addresses.contains(where: { $0.hasPrefix("127.0.0.1:") }),
                          addresses.allSatisfy({ ($0.hasPrefix("127.0.0.1:") || $0.hasPrefix("[::1]:")) &&
                              $0.split(separator: ":").last.flatMap({ Int($0) }) != 1090 }) else {
                        throw EngineError.rejected("POLICY_LOOPBACK_REQUIRED")
                    }
                }
                try set(key, true)
                available = true
            }
            guard available else { throw EngineError.rejected("POLICY_LOOPBACK_REQUIRED") }
        } else {
            for key in [Setting.socks, .http] where key.value(in: profile) == 1 {
                let addresses = profile.message(13)?.strings(key == .socks ? 1 : 2) ?? []
                guard !addresses.contains(where: { $0.split(separator: ":").last.flatMap { Int($0) } == 1090 })
                else { throw EngineError.rejected("POLICY_LOOPBACK_REQUIRED") }
            }
            guard caps.int(1) == 1, Setting.dataPlane.value(in: profile) != TunnelMode.l4.rawValue || caps.int(27) == 1
            else { throw EngineError.rejected("WARP_TUN_REQUIRED") }
        }
        try set(.tun, !systemProxy)
        try set(.system, false)
        guard fields.isEmpty || caps.int(25) == 1 else { throw EngineError.rejected("SETTINGS_UNAVAILABLE") }
        return (next, fields)
    }
}

extension Store {
    var warpOn: Bool { session.canStop }
    var systemProxyOn: Bool { proxyManaged || proxyRecoveryPending || session.active(4) }
    var modeBusy: Bool { changingMode || busy || starting || session.phase == 8 }
    var localWarpOnly: Bool {
        session.connected && !systemProxyOn && !session.active(1) && (session.active(2) || session.active(3))
    }
    var modeTitle: String {
        if proxyRecoveryPending { return L("代理待恢复") }
        if proxyManaged {
            guard policies.active else { return L("分流入口不可用") }
            if session.active(1) { return L("虚拟网卡") + " + " + L("系统代理") }
            if session.connected && policies.synchronized && policies.ports != PolicyPorts() { return L("智能分流") }
            return L("规则代理")
        }
        if session.connected && session.active(1) {
            return session.tunnelMode == .l4 ? L("全局 WARP") + " · TCP" : L("全局 WARP")
        }
        if localWarpOnly { return L("仅本地 WARP") }
        return session.outboundMode
    }

    var serviceNeedsRepair: Bool { caps.int(1) != 1 || caps.int(4) != 1 }
    private var serviceIdle: Bool {
        ready && host.ownsProcess && session.phase == 1 && !proxyManaged && !session.active(4)
            && (!proxyRecoveryPending || proxy.agentRecoveryOnly) && !policies.active && !policies.busy
    }
    var canRepairService: Bool { !modeBusy && serviceIdle && serviceNeedsRepair }

    // Only the local confirmation dialog can request maintenance. Never
    // replace a running tunnel or automatically start one after authorization.
    func repairService() async {
        guard canRepairService, let client = engine else { return }
        changingMode = true
        busy = true
        defer { changingMode = false; busy = false }
        do {
            try await refresh(client, full: false, sample: false)
            guard serviceIdle else { return }
        } catch {
            message(error.localizedDescription, error: true)
            return
        }
        engine = nil
        do {
            try await stop()
            #if !INTEGRATION && !UI_CHECK
            try await Task.detached { try AgentMaintenanceBridge.repair() }.value
            #endif
        } catch {
            // The authorization may have been cancelled. Restart the client
            // in either case and use the fresh engine capability as the result.
        }
        busy = false
        start(afterRepair: true)
    }

    func setWarp(_ value: Bool) {
        requestMode(warp: value, systemProxy: proxyManaged)
    }

    func setSystemProxy(_ value: Bool) {
        requestMode(warp: warpOn, systemProxy: value)
    }

    func requestMode(warp: Bool, systemProxy: Bool, background: Bool = false) {
        guard !modeBusy else { return }
        if warp && !ready && !proxyManaged { start(); return }
        Task {
            do { try await changeMode(warp: warp, systemProxy: systemProxy, background: background) }
            catch { message(error.localizedDescription, error: true) }
        }
    }

    func startProxyRecovery() async {
        policies.onStopped = { [weak self] in self?.proxyInterrupted() }
        guard proxy.pending else { proxyRecoveryPending = false; return }
        changingMode = true
        defer { changingMode = false }
        do {
            try await proxy.send(.recover)
            proxyRecoveryPending = false
        } catch { proxyRecoveryPending = true }
    }

    private func proxyInterrupted() {
        guard proxyManaged else { return }
        proxyManaged = false
        proxyRecoveryPending = true
        Task {
            while changingMode { try? await Task.sleep(for: .milliseconds(100)) }
            guard proxyRecoveryPending else { return }
            changingMode = true
            defer { changingMode = false }
            do {
                try await proxy.send(.recover)
                proxyRecoveryPending = false
                policies.disable()
                message(L("分流入口已停止，已恢复系统代理设置。"), error: true)
            } catch { message(error.localizedDescription, error: true) }
        }
    }

    func releaseProxy() async throws {
        guard proxyManaged || proxyRecoveryPending else { return }
        do {
            try await proxy.send(.disable)
        } catch EngineError.rejected(let code) where code != "SYSTEM_PROXY_RECOVERY_PENDING" {
            // An explicit refusal leaves the current lease in place.
            throw EngineError.rejected(code)
        } catch {
            // The Agent may have restored the settings before losing the reply.
            // Keep the listener available until a retry confirms cleanup.
            proxyRecoveryPending = true
            throw error
        }
        proxyManaged = false
        proxyRecoveryPending = false
        policies.disable()
    }

    private func acquireProxy() async throws {
        guard !policies.busy else { throw EngineError.rejected("POLICY_BUSY") }
        guard !policies.library.snapshot.groups.isEmpty else { throw EngineError.rejected("POLICY_IMPORT_REQUIRED") }
        try PolicyCenter.validate(policies.library.snapshot)
        let wasActive = policies.active
        await policies.setOutbound(.rules)
        if !policies.active { await policies.enable(probe: false) }
        guard policies.active, policies.outbound == .rules else { throw EngineError.rejected("POLICY_START_FAILED") }
        do {
            try await waitForPolicy()
            try await proxy.send(.enable)
            proxyManaged = true
            guard policies.active else {
                try await releaseProxy()
                throw EngineError.rejected("POLICY_START_FAILED")
            }
        } catch {
            proxyRecoveryPending = proxy.pending
            if !wasActive && !proxyRecoveryPending && !proxyManaged { policies.disable() }
            throw error
        }
    }

    private func waitForPolicy() async throws {
        for _ in 0..<100 {
            guard policies.active else { throw EngineError.rejected("POLICY_START_FAILED") }
            if policies.synchronized { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw EngineError.timeout
    }

    func changeMode(warp: Bool, systemProxy: Bool, background: Bool = false) async throws {
        guard !modeBusy else { throw EngineError.rejected("ENGINE_NOT_READY") }
        changingMode = true
        defer { changingMode = false }
        message(nil)
        // Recovery must work even if the engine has died or lost its account.
        if proxyRecoveryPending {
            try await releaseProxy()
            if !systemProxy && !warp && !warpOn && !session.active(4) { return }
        }
        if !warp && !warpOn && !session.active(4) {
            if systemProxy && !proxyManaged { try await acquireProxy() }
            if !systemProxy { try await releaseProxy() }
            return
        }
        let target = NetworkMode(warp: warp, systemProxy: systemProxy)
        try await performChecked { [self] client in
            guard host.ownsProcess else { throw EngineError.rejected("ENGINE_NOT_OWNED") }
            guard !session.needsNetworkRecovery else { throw EngineError.rejected(EngineError.recoveryCode) }
            let active = try Self.editableProfile(catalog, accountID: accountID)
            let plan = try target.plan(active, caps: caps)
            // Keep the old lease until TUN is confirmed. In the other direction,
            // bind and authorize before stopping a working global tunnel.
            if systemProxy && !proxyManaged && !session.active(4) { try await acquireProxy() }
            if session.canStop && (!warp || !plan.fields.isEmpty || session.active(4) ||
                                    (session.connected && session.active(1) == systemProxy)) {
                suppressWarpPorts = true
                defer { suppressWarpPorts = false }
                policies.updatePorts(PolicyPorts())
                if proxyManaged { try await waitForPolicy() }
                try await sendConnectionRequest(client, stop: true)
                try await waitForSession(client, connected: false)
            }
            if systemProxy && !proxyManaged { try await acquireProxy() }
            if warp {
                if !plan.fields.isEmpty {
                    let result = try await Self.saveNetworkSettings(client, profile: plan.profile, fields: plan.fields)
                    guard [1, 3, 4].contains(result.int(7)), !result.has(10) || result.int(10) == 1 else {
                        throw EngineError.rejected("MODE_NOT_SAVED")
                    }
                }
                if !session.canStop { try await sendConnectionRequest(client, stop: false, background: background) }
                try await waitForSession(client, connected: true)
                guard !session.active(4), session.active(1) != systemProxy else {
                    throw EngineError.rejected("MODE_NOT_APPLIED")
                }
                if systemProxy {
                    try await waitForPolicy()
                    guard proxyManaged, policies.ports != PolicyPorts() else { throw EngineError.rejected("POLICY_LOOPBACK_REQUIRED") }
                }
            }
            if !systemProxy { try await releaseProxy() }
        }
    }

    private func waitForSession(_ client: Engine, connected: Bool) async throws {
        for _ in 0..<150 {
            if connected ? session.connected : session.phase == 1 { return }
            if session.phase == 10 {
                let code = session.raw.message(8)?.string(1) ?? ""
                throw EngineError.rejected(code.isEmpty ? "MODE_NOT_APPLIED" : code)
            }
            try await Task.sleep(for: .milliseconds(200))
            try await refresh(client, full: false, sample: false)
        }
        throw EngineError.timeout
    }
}
