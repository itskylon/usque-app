import Foundation
import AppKit
import Darwin

@MainActor protocol EngineHosting: AnyObject {
    var ownsProcess: Bool { get }
    func start() async throws -> String
    func stop() async throws
}

/// The Flutter client and the native client share one current-user Rust engine.
/// Rust holds engine.lock through detach. Never unlink or replace its sockets.
@MainActor
final class EngineHost: EngineHosting {
    private var child: Process?
    private var starting: Task<String, Error>?
    private var stopping: Task<Void, Error>?

    var ownsProcess: Bool { child?.isRunning == true }

    func start() async throws -> String {
        guard stopping == nil else { throw EngineError.unavailable }
        if let starting { return try await starting.value }
        let task = Task { try await self.attachOrLaunch() }
        starting = task
        defer { starting = nil }
        return try await task.value
    }

    func stop() async throws {
        if let stopping { return try await stopping.value }
        let pending = starting
        pending?.cancel()
        let task = Task {
            _ = await pending?.result
            guard let process = child else { return }
            // SIGTERM asks Rust to detach and clean up local state. Only an
            // explicit user disconnect should stop a persistent VPN session.
            if process.isRunning { process.terminate() }
            let deadline = ContinuousClock.now + .seconds(15)
            while process.isRunning {
                guard ContinuousClock.now < deadline else { throw EngineError.timeout }
                try await Task.sleep(for: .milliseconds(50))
            }
            child = nil
            guard process.terminationStatus == 0 else { throw EngineError.unavailable }
        }
        stopping = task
        defer { stopping = nil }
        try await task.value
    }

    private func attachOrLaunch() async throws -> String {
        try Task.checkCancellation()
        guard geteuid() != 0, let home = ProcessInfo.processInfo.environment["HOME"],
              home.hasPrefix("/") else { throw EngineError.untrustedPeer }
        let runtime = home + "/Library/Caches/Usque"
        let endpoint = runtime + "/engine-\(getpid()).sock"
        guard (endpoint + ".events").utf8.count <= 100 else {
            throw EngineError.rejected("SOCKET_PATH_TOO_LONG")
        }
        if ownsProcess { return try await verify(endpoint) }
        child = nil

        // Only consider endpoints named for a live Usque UI. A stale socket,
        // or another application with a socket in the cache, is not a peer.
        let identifiers = Set(["io.github.georgexie2333.usque", Foundation.Bundle.main.bundleIdentifier].compactMap { $0 })
        for identifier in identifiers {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            where app.processIdentifier != getpid() && !app.isTerminated {
                let path = runtime + "/engine-\(app.processIdentifier).sock"
                if isPrivate(path, kind: S_IFSOCK) {
                    return try await verify(path)
                }
            }
        }

        let contents = Foundation.Bundle.main.bundleURL.appendingPathComponent("Contents")
        let executable = try await Task.detached { try Self.resolveEngine(in: contents) }.value
        try Task.checkCancellation()
        let profile = URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/Usque")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: PolicyRuntime.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let process = Process()
        process.executableURL = executable
        process.environment = ProcessInfo.processInfo.environment.merging(["USQUE_MESH_DIR": Mesh.runtime.path,
            "USQUE_WARP_SHARE_SOCKET": PolicyRuntime.shareSocket.path,
            "USQUE_COMPANY_NAMES": PolicyRuntime.company.path]) { _, new in new }
        process.arguments = ["--config", profile.appendingPathComponent("config.json").path,
                             "--socket", endpoint, "--parent-pid", String(getpid())]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        child = process
        do {
            let deadline = ContinuousClock.now + .seconds(30)
            while process.isRunning {
                try Task.checkCancellation()
                if isPrivate(endpoint, kind: S_IFSOCK) && isPrivate(endpoint + ".events", kind: S_IFSOCK) {
                    do { return try await verify(endpoint) }
                    catch EngineError.timeout { /* Rust may still be recovering the proxy journal. */ }
                    catch EngineError.unavailable { /* Socket created before the accept loop. */ }
                }
                guard ContinuousClock.now < deadline else { throw EngineError.timeout }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw EngineError.rejected("ENGINE_START_FAILED")
        } catch {
            if process.isRunning && !Task.isCancelled { process.terminate() }
            throw error
        }
    }

    private func isPrivate(_ path: String, kind: mode_t) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_uid == geteuid()
            && info.st_mode & S_IFMT == kind && info.st_mode & 0o077 == 0
    }

    private func verify(_ path: String) async throws -> String {
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent().path
        guard isPrivate(directory, kind: S_IFDIR), isPrivate(path, kind: S_IFSOCK) else {
            throw EngineError.untrustedPeer
        }
        // Engine checks getpeereid before sending the read-only GetStatus.
        let reply = try await Engine(socketPath: path).call(10)
        try Task.checkCancellation()
        guard reply.message(11) != nil else { throw EngineError.invalidResponse }
        return path
    }

    private nonisolated static let serviceRoot = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/com.usque.agent")

    // A policy listener may acquire a system lease only from the pinned copy.
    nonisolated static func installedEngine() async -> URL? {
        #if INTEGRATION || UI_CHECK
        return nil
        #else
        let contents = Bundle.main.bundleURL.appendingPathComponent("Contents")
        return await Task.detached { () -> URL? in
            guard let engine = try? resolveEngine(in: contents),
                  engine == serviceRoot.appendingPathComponent("usque-engine") else { return nil }
            return engine
        }.value
        #endif
    }

    /// Match the installed pair exactly, as in the Flutter macOS runner's
    /// matchesInstalledMacosService. Identical version labels are insufficient.
    private nonisolated static func resolveEngine(in contents: URL) throws -> URL {
        let files = FileManager.default
        let root = serviceRoot
        let bundled = contents.appendingPathComponent("MacOS/usque-engine")
        let agent = contents.appendingPathComponent("Helpers/usque-agent")
        guard files.isExecutableFile(atPath: bundled.path) else {
            throw EngineError.rejected("ENGINE_BINARY_MISSING")
        }
        if [bundled, agent].allSatisfy({ source in
            let installed = root.appendingPathComponent(source.lastPathComponent)
            return files.isExecutableFile(atPath: installed.path)
                && files.contentsEqual(atPath: installed.path, andPath: source.path)
        }) {
            return root.appendingPathComponent("usque-engine")
        }
        return bundled
    }
}
