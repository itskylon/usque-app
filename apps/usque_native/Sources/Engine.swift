import Foundation
import Darwin

enum EngineError: LocalizedError {
    case unavailable, invalidResponse, untrustedPeer, timeout, frameTooLarge
    case rejected(String)

    static let recoveryCode = "MACOS_AGENT_RECOVERY_UNCONFIRMED"

    var errorDescription: String? {
        switch self {
        case .unavailable: return L("无法连接本机 Usque 网络引擎。")
        case .invalidResponse: return L("网络引擎返回的数据无效，请检查版本。")
        case .untrustedPeer: return L("无法确认网络引擎属于当前用户，已停止通信。")
        case .timeout: return L("网络引擎响应超时，请刷新状态。")
        case .frameTooLarge: return L("网络引擎消息超出大小限制。")
        case .rejected("MACOS_PROXY_AGENT_REQUIRED"): return L("开启系统代理前，请在“代理设置”中修复后台服务。")
        case .rejected("WARP_TUN_REQUIRED"): return L("全局 WARP 需要虚拟网卡，请先检查 macOS 后台服务。")
        case .rejected("POLICY_IMPORT_REQUIRED"): return L("从 Surge 导入策略组后即可启用分流。")
        case .rejected("POLICY_START_FAILED"): return L("分流入口启动失败或已停止，请检查端口。")
        case .rejected("DISABLE_KILL_SWITCH_FIRST"): return L("切换到规则代理前，请先关闭断网保护。")
        case .rejected("POLICY_LOOPBACK_REQUIRED"), .rejected("POLICY_PROXY_AUTH"):
            return L("请使用无需认证的本机回环监听地址，并避开分流保留端口。")
        case .rejected("SYSTEM_PROXY_RECOVERY_PENDING"): return L("系统代理尚未恢复，请关闭系统代理重试。")
        case .rejected("SYSTEM_PROXY_PERMISSION_CANCELLED"): return L("已取消系统代理授权。")
        case .rejected("ENGINE_NOT_OWNED"): return L("请先退出共用引擎的其他客户端。")
        case .rejected(Self.recoveryCode):
            return L("macOS 后台服务未能确认网络已恢复。请重试恢复，若仍失败请修复后台服务。")
        case .rejected(let code): return String(format: L("网络引擎未能完成操作（%@）。"), code)
        }
    }
}

/// One request per Unix connection, matching the Rust engine's control service.
/// Dispatch blocking kernel calls off Swift's cooperative executor.
actor Engine {
    private let socketPath: String
    private let io = DispatchQueue(label: "usque.native.control", qos: .userInitiated)
    // A bounded HTTPS probe must not stall status polling or disconnect.
    private let subscriptionIO = DispatchQueue(label: "usque.native.subscriptions", qos: .userInitiated)
    private let probeIO = DispatchQueue(label: "usque.native.probe", qos: .utility)

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    #if INTEGRATION
    private var simulation: (@Sendable (Int, Wire) async throws -> Wire)?
    func simulate(_ handler: @escaping @Sendable (Int, Wire) async throws -> Wire) { simulation = handler }
    #endif

    func call(_ field: Int, _ payload: Wire = Wire()) async throws -> Wire {
        try Task.checkCancellation()
        #if INTEGRATION
        if let simulation { return try await simulation(field, payload) }
        #endif
        let requestID = UUID().uuidString
        let request = Wire().setting(1, requestID).setting(field, payload)
        let timeout: TimeInterval
        switch field {
        case 10, 11, 24, 38...40, 42, 50, 55, 57: timeout = 5
        case 23, 26, 34, 35, 49, 51, 54: timeout = 90
        default: timeout = 30
        }
        let path = socketPath
        let response: Wire = try await withCheckedThrowingContinuation { continuation in
            let queue = field == 54 ? subscriptionIO : (field == 56 ? probeIO : io)
            queue.async {
                continuation.resume(with: Result {
                    try ControlSocket.exchange(path: path, request: request.data, timeout: timeout)
                })
            }
        }
        guard response.string(1) == requestID else { throw EngineError.invalidResponse }
        if response.has(2) {
            guard let failure = response.message(2) else { throw EngineError.invalidResponse }
            // Only surface the structured code. The free-form message may contain secrets.
            let code = failure.string(1)
            let valid = (1...96).contains(code.utf8.count) && code.utf8.allSatisfy {
                (65...90).contains($0) || (48...57).contains($0) || $0 == 95
            }
            throw EngineError.rejected(valid ? code : "ENGINE_ERROR")
        }
        return response
    }
}

private struct ControlSocket {
    private static let frameLimit = 4 * 1024 * 1024
    let fd: Int32
    let deadline: TimeInterval

    static func exchange(path: String, request: Data, timeout: TimeInterval) throws -> Wire {
        guard request.count <= frameLimit else { throw EngineError.frameTooLarge }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw EngineError.unavailable }
        defer { Darwin.close(fd) }
        var yes: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { throw EngineError.unavailable }

        let socket = ControlSocket(fd: fd, deadline: ProcessInfo.processInfo.systemUptime + timeout)
        try socket.connect(path)
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { throw EngineError.untrustedPeer }

        var size = UInt32(request.count).bigEndian
        var frame = withUnsafeBytes(of: &size) { Data($0) }
        frame.append(request)
        try socket.write(frame)
        let length = try socket.read(4).reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0 else { throw EngineError.invalidResponse }
        guard length <= frameLimit else { throw EngineError.frameTooLarge }
        return try Wire(data: socket.read(length))
    }

    private func connect(_ path: String) throws {
        var address = sockaddr_un()
        let bytes = path.utf8CString
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              bytes.count <= MemoryLayout.size(ofValue: address.sun_path)
        else { throw EngineError.unavailable }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            bytes.withUnsafeBytes { destination.copyBytes(from: $0) }
        }
        let result = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result == 0 { return }
        guard errno == EINPROGRESS || errno == EINTR else { throw EngineError.unavailable }
        try wait(for: POLLOUT)
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0
        else { throw EngineError.unavailable }
    }

    private func wait(for events: Int32) throws {
        var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw EngineError.timeout }
            let ready = Darwin.poll(&descriptor, 1, Int32(ceil(remaining * 1000)))
            if ready > 0 { return }
            if ready == 0 { throw EngineError.timeout }
            if errno != EINTR { throw EngineError.unavailable }
        }
    }

    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { throw EngineError.invalidResponse }
            var offset = 0
            while offset < buffer.count {
                try wait(for: POLLOUT)
                let sent = Darwin.send(fd, base.advanced(by: offset), buffer.count - offset, 0)
                if sent < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard sent > 0 else { throw EngineError.unavailable }
                offset += sent
            }
        }
    }

    private func read(_ count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { throw EngineError.invalidResponse }
            var offset = 0
            while offset < count {
                try wait(for: POLLIN)
                let received = Darwin.recv(fd, base.advanced(by: offset), count - offset, 0)
                if received < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard received > 0 else { throw EngineError.unavailable }
                offset += received
            }
        }
        return data
    }
}
