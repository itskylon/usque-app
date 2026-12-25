import Darwin
import Foundation

/// The listener owns the Agent lease through WARP reconnects. The marker only
/// records that cleanup needs confirmation. Proxy settings stay in the Agent.
@MainActor final class PolicyProxy {
    enum Command: String { case enable, disable, recover }
    enum Recovery { case legacy, legacyInteractive, agent }
    private let runtime: PolicyRuntime
    private let directory: URL
    private var ownerGeneration: Int?
    private var marker: URL { directory.appendingPathComponent("agent.pending") }
    private var legacy: URL { directory.appendingPathComponent("journal.json") }
    var pending: Bool { ownerGeneration != nil || exists(marker) || exists(legacy) }
    var agentRecoveryOnly: Bool { exists(marker) && !exists(legacy) && !runtime.canManageProxy }

    #if INTEGRATION
    var simulate: ((Command) throws -> Void)?
    var simulateRecovery: ((Recovery) throws -> Void)?
    #endif

    init(runtime: PolicyRuntime) {
        self.runtime = runtime
        #if INTEGRATION || UI_CHECK
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #else
        directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Usque/PolicyProxy")
        #endif
    }

    #if INTEGRATION
    var testDirectory: URL { directory }
    #endif

    private func exists(_ file: URL) -> Bool {
        var info = stat()
        return lstat(file.path, &info) == 0 || errno != ENOENT
    }

    private func mark() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw EngineError.untrustedPeer }
        // Never overwrite another running instance's recovery indicator.
        try Data("1\n".utf8).write(to: marker, options: .withoutOverwriting)
        ownerGeneration = runtime.generation
    }

    private func clear() throws {
        guard unlink(marker.path) == 0 || errno == ENOENT else {
            throw EngineError.rejected("SYSTEM_PROXY_RECOVERY_PENDING")
        }
        ownerGeneration = nil
    }

    func send(_ command: Command) async throws {
        #if INTEGRATION
        if let simulate { return try simulate(command) }
        #endif
        // The legacy helper alone can read its journal. Startup and acquisition
        // never request interactive authorization to migrate that old state.
        if exists(legacy) {
            try await recover(command == .disable ? .legacyInteractive : .legacy)
            guard !exists(legacy) else { throw EngineError.rejected("SYSTEM_PROXY_RECOVERY_PENDING") }
        }
        if command == .enable {
            guard !pending else { throw EngineError.rejected("SYSTEM_PROXY_RECOVERY_PENDING") }
            guard runtime.canManageProxy else { throw EngineError.rejected("MACOS_PROXY_AGENT_REQUIRED") }
            try mark()
            do {
                try Self.check(await runtime.systemProxy(enabled: true))
            } catch EngineError.rejected(let code) where code != "SYSTEM_PROXY_RECOVERY_PENDING" {
                // Only a definitive refusal proves that no lease was acquired.
                try clear()
                throw EngineError.rejected(code)
            }
        } else if pending {
            if ownerGeneration == runtime.generation && runtime.canManageProxy {
                try Self.check(await runtime.systemProxy(enabled: false))
            } else {
                // A different process cannot release an active owner's lease.
                try await recover(.agent)
            }
            try clear()
        }
    }

    private func recover(_ kind: Recovery) async throws {
        #if INTEGRATION
        guard let simulateRecovery else { throw EngineError.unavailable }
        try simulateRecovery(kind)
        #elseif UI_CHECK
        throw EngineError.unavailable
        #else
        let executable: URL
        if kind == .agent {
            guard let engine = await EngineHost.installedEngine() else {
                throw EngineError.rejected("MACOS_PROXY_AGENT_REQUIRED")
            }
            executable = engine
        } else {
            executable = PolicyRuntime.executable
        }
        let reply = try await Task.detached {
            let helper = Process(), input = Pipe(), output = Pipe()
            helper.executableURL = executable
            helper.arguments = kind == .agent ? ["--macos-policy-recover"] : ["system-proxy"]
            helper.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path]
            helper.standardInput = input
            helper.standardOutput = output
            helper.standardError = FileHandle.nullDevice
            try helper.run()
            defer { if helper.isRunning { helper.terminate() } }
            let writer = input.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            if kind != .agent {
                try writer.write(contentsOf: Data((kind == .legacyInteractive ? "disable\n" : "recover\n").utf8))
            }
            try writer.close()
            let response = try PolicyRuntime.readReply(output.fileHandleForReading)
            helper.waitUntilExit()
            guard helper.terminationStatus == 0 || response.starts(with: Data("ERR ".utf8)) else {
                throw EngineError.unavailable
            }
            return response
        }.value
        try Self.check(reply)
        #endif
    }

    private static func check(_ response: Data) throws {
        let reply = String(decoding: response, as: UTF8.self)
        if reply == "OK" { return }
        let code = String(reply.dropFirst(4))
        guard reply.hasPrefix("ERR "), (1...96).contains(code.count),
              code.utf8.allSatisfy({ (65...90).contains($0) || $0 == 95 }) else {
            throw EngineError.invalidResponse
        }
        throw EngineError.rejected(code)
    }
}
