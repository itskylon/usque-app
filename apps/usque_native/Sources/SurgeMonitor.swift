import AppKit
import Darwin

enum SurgeMonitor {
    static func mode() async -> String? {
        switch await query(["mode", "get"], field: "mode")?.lowercased() {
        case "rule": return "rule"
        case "direct": return "direct"
        case "proxy", "global", "global proxy": return "global"
        default: return nil
        }
    }

    /// Simulate the active rules for a public test URL. This does not observe a connection.
    static func expectedPolicy(_ url: URL) async -> String? {
        guard url.scheme == "https", url.query == nil, url.fragment == nil, url.path == "/",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return await query(["rule", "match", url.absoluteString], field: "policy")
    }

    private static func query(_ arguments: [String], field: String) async -> String? {
        guard let data = await response(arguments),
              let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = result[field] as? String else { return nil }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    static func response(_ arguments: [String], limit: Int = 64 * 1024) async -> Data? {
        guard !Task.isCancelled,
              NSRunningApplication.runningApplications(withBundleIdentifier: "com.nssurge.surge-mac")
                .contains(where: { !$0.isTerminated }) else { return nil }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/Applications/Surge.app/Contents/Applications/surge-cli")
        process.arguments = ["--raw"] + arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { return nil }
        let deadline = ContinuousClock.now + .seconds(2)
        do {
            try process.run()
            defer { if process.isRunning { process.terminate() } }

            // Drain while the CLI runs so even a large reply cannot block on a full pipe.
            var data = Data()
            var bytes = [UInt8](repeating: 0, count: 4096)
            while ContinuousClock.now < deadline && !Task.isCancelled {
                let running = process.isRunning
                let count = read(fd, &bytes, bytes.count)
                if count > 0 {
                    guard data.count + count <= limit else { return nil }
                    data.append(contentsOf: bytes.prefix(count))
                    continue
                }
                if count < 0 && errno != EAGAIN && errno != EINTR { return nil }
                if !running && count == 0 {
                    return process.terminationStatus == 0 ? data : nil
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        } catch { return nil }
        return nil
    }
}
