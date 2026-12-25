import Foundation
import Darwin

/// One listener owned by the app. Snapshots go through pipes, never argv or a shared profile.
@MainActor final class PolicyRuntime {
    static let directory = URL(fileURLWithPath: "/private/tmp/usque-policy-" + UUID().uuidString)
    static let company = directory.appendingPathComponent("company.json")
    static let shareSocket = directory.appendingPathComponent("warp-share.sock")
    static let shareGrant = directory.appendingPathComponent("warp-share.json")
    nonisolated static var executable: URL {
        #if INTEGRATION
        URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("usque-policy")
        #else
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/usque-policy")
        #endif
    }
    private var process: Process?
    private(set) var canManageProxy = false
    private(set) var generation = 0
    private let pipeIO = DispatchQueue(label: "usque.policy.commands")
    private var stopping: Task<Void, Never>?
    private var input: FileHandle?
    private var output: FileHandle?
    var onExit: (() -> Void)?

    #if INTEGRATION
    var simulateApply: ((PolicyConfig) throws -> Void)?
    var makeTestService: (() -> Process)?
    #endif

    func apply(_ config: PolicyConfig) async throws {
        #if INTEGRATION
        if let simulateApply { try simulateApply(config); return }
        #endif
        let data = try JSONEncoder().encode(config) + Data([10])
        if process == nil {
            // A WARP port change can stop and relaunch the listener in one turn.
            // Wait for the previous process to release 1090 off the main actor.
            let expected = generation
            await stopping?.value
            let engine = await EngineHost.installedEngine()
            guard generation == expected, process == nil else { throw CancellationError() }
            stopping = nil
            let task: Process
            #if INTEGRATION
            let service = makeTestService?()
            task = service ?? Process()
            let usesAgent = service != nil
            #else
            task = Process()
            let usesAgent = engine != nil
            #endif
            if let engine {
                task.executableURL = engine
                task.arguments = ["--macos-policy-service"]
            } else if !usesAgent {
                // Ordinary routing still works without the macOS service.
                task.executableURL = Self.executable
            }
            let commands = Pipe(), replies = Pipe()
            task.standardInput = commands
            task.standardOutput = replies
            task.standardError = FileHandle.nullDevice
            task.environment = ["USQUE_MESH_DIR": Mesh.runtime.path]
            task.terminationHandler = { [weak self] child in
                Task { @MainActor in
                    guard let self, self.process === child else { return }
                    self.stop()
                    self.onExit?()
                }
            }
            try task.run()
            process = task
            canManageProxy = usesAgent
            input = commands.fileHandleForWriting
            output = replies.fileHandleForReading
            _ = fcntl(commands.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        }
        guard let child = process else { throw EngineError.unavailable }
        let reply = try await exchange(data)
        guard reply == Data("READY".utf8), process === child, child.isRunning else { throw EngineError.unavailable }
    }

    // Only the process holding the real listener can acquire its Agent lease.
    func systemProxy(enabled: Bool) async throws -> Data {
        guard canManageProxy, let child = process, child.isRunning else {
            throw EngineError.rejected("MACOS_PROXY_AGENT_REQUIRED")
        }
        let reply = try await exchange(Data((enabled ? "proxy-enable\n" : "proxy-disable\n").utf8), timeout: 45)
        guard child.isRunning else { throw EngineError.unavailable }
        return reply
    }

    func journal(after: Int, close: String, clear: Bool) async throws -> Data {
        let fields: [String: Any] = ["after": after, "close": close, "clear": clear]
        let data = try JSONSerialization.data(withJSONObject: ["dashboard": fields])
        return try await exchange(data + Data([10]))
    }

    // Snapshot, dashboard and proxy control share one pipe. Only one command
    // may be in flight, including the complete newline-terminated reply.
    private func exchange(_ data: Data, timeout: Int = 12) async throws -> Data {
        guard let child = process, let input, let output else { throw EngineError.unavailable }
        let reply: Data = try await withCheckedThrowingContinuation { continuation in
            pipeIO.async { [child] in
                continuation.resume(with: Result {
                    // A queued snapshot or dashboard request must not cut short
                    // an Agent operation. Time only the current pipe exchange.
                    let watchdog = DispatchWorkItem { [weak process = child] in
                        if let process, process.isRunning { process.terminate() }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(timeout), execute: watchdog)
                    defer { watchdog.cancel() }
                    try input.write(contentsOf: data)
                    return try Self.readReply(output)
                })
            }
        }
        guard process === child else { throw EngineError.unavailable }
        return reply
    }

    // On Darwin, FileHandle.read(upToCount:) can wait for the entire buffer
    // on a pipe that stays open. A single read(2) returns the available bytes.
    // Only one command is outstanding, so a newline ends the whole reply.
    nonisolated static func readReply(_ output: FileHandle) throws -> Data {
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while response.count < 4 * 1024 * 1024 {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(output.fileDescriptor, $0.baseAddress, $0.count)
            }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw EngineError.unavailable }
            response.append(contentsOf: buffer.prefix(count))
            if response.last == 10 {
                response.removeLast()
                return response
            }
        }
        throw EngineError.frameTooLarge
    }

    func stop() {
        generation += 1
        let child = process
        process = nil
        canManageProxy = false
        if let child, child.isRunning {
            child.terminate()
            stopping = Task.detached { child.waitUntilExit() }
        }
        input = nil
        output = nil
    }

    // A separate read-only invocation uses the same Rust snapshot and matcher
    // without binding a listener, making DNS requests or forwarding traffic.
    nonisolated static func preview(_ config: PolicyConfig, host: String, port: Int,
                                    directory: URL, helper: URL = executable) async throws -> PolicyPreview {
        guard (1...65535).contains(port), !host.isEmpty, host.utf8.count <= 255 else {
            throw EngineError.invalidResponse
        }
        let query = try JSONSerialization.data(withJSONObject: [host, port])
        let reply = try await queryHelper("preview", query, config, directory, helper)
        let result = try JSONDecoder().decode(PolicyPreview.self, from: reply)
        guard config.rules.indices.contains(result.index) else { throw EngineError.invalidResponse }
        return result
    }

    nonisolated static func probeChain(_ config: PolicyConfig, id: String, directory: URL,
                                       helper: URL = executable) async throws -> String {
        let reply = try await queryHelper("probe-chain", JSONEncoder().encode(id), config, directory, helper)
        guard let pair = try JSONSerialization.jsonObject(with: reply) as? [Any], pair.count == 2,
              let ip = pair[0] as? String, let ms = pair[1] as? Int else { throw EngineError.invalidResponse }
        return "\(ip) · \(ms) ms"
    }

    private nonisolated static func queryHelper(_ command: String, _ query: Data, _ config: PolicyConfig,
                                                 _ directory: URL, _ helper: URL) async throws -> Data {
        return try await Task.detached {
            let task = Process(), input = Pipe(), output = Pipe()
            task.executableURL = helper
            task.arguments = [command]
            task.environment = ["USQUE_MESH_DIR": directory.path]
            task.standardInput = input
            task.standardOutput = output
            task.standardError = FileHandle.nullDevice
            try task.run()
            defer { if task.isRunning { task.terminate() } }
            let handle = input.fileHandleForWriting
            _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
            try handle.write(contentsOf: query + Data([10]))
            try handle.write(contentsOf: JSONEncoder().encode(config))
            try handle.close()
            let reply = output.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { throw EngineError.invalidResponse }
            return reply
        }.value
    }

    // Ask the same Rust transport registry used for forwarding. This does not
    // open a listener, resolve hosts, or probe nodes.
    nonisolated static func capabilities(_ nodes: [ProxyNode], helper: URL = executable) async throws -> Set<String> {
        guard !nodes.isEmpty else { return [] }
        return try await Task.detached {
            let data = try JSONEncoder().encode(nodes)
            let task = Process(), input = Pipe(), output = Pipe()
            task.executableURL = helper
            task.arguments = ["capabilities"]
            task.environment = [:]
            task.standardInput = input
            task.standardOutput = output
            task.standardError = FileHandle.nullDevice
            try task.run()
            defer { if task.isRunning { task.terminate() } }
            let handle = input.fileHandleForWriting
            _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
            try handle.write(contentsOf: data)
            try handle.close()
            let reply = output.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0,
                  let flags = try? JSONDecoder().decode([Bool].self, from: reply),
                  flags.count == nodes.count else { throw EngineError.invalidResponse }
            return Set(zip(nodes, flags).compactMap { node, enabled in enabled ? node.name : nil })
        }.value
    }

    nonisolated static func probe(_ node: ProxyNode) -> Int {
        let task = Process(), input = Pipe(), output = Pipe()
        task.executableURL = executable
        task.arguments = ["probe"]
        task.environment = [:]
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            defer { if task.isRunning { task.terminate() } }
            let handle = input.fileHandleForWriting
            _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
            try handle.write(contentsOf: JSONEncoder().encode(node))
            try handle.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
        } catch { return -1 }
    }
}
