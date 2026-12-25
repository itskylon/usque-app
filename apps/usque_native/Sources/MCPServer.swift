import Darwin
import Foundation

private typealias JSONObject = [String: Any]

/// Stdio discovery does not need AppKit, a Store, or a running engine.
enum MCPStdio {
    private static let legacy = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    private static let modern = "2026-07-28"
    private static let info = ["name": "usque-native",
        "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.4.0"]
    private static let capabilities: JSONObject = ["tools": JSONObject()]

    // Keep reading ping and cancellation notifications while the user reviews a change.
    private static let serial = DispatchQueue(label: "usque.mcp.stdio")
    private static let calls = DispatchGroup()
    private static var pending: [AnyHashable: Int32] = [:]

    static func run() {
        defer { calls.wait() }
        // readLine() would allocate the entire line before we could reject oversized requests.
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 {
                if !line.isEmpty { serial.sync { process(line) } }
                return
            }
            for byte in buffer.prefix(n) {
                if byte == 10 {
                    autoreleasepool { serial.sync { process(line) } }
                    line.removeAll(keepingCapacity: true)
                } else if line.count <= MCPSocket.requestLimit {
                    line.append(byte)
                }
            }
        }
    }

    private static func process(_ line: Data) {
        var id: Any = NSNull()
        func reply(_ key: String, _ value: JSONObject) {
            guard var data = try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, key: value],
                                                          options: [.withoutEscapingSlashes]) else { return }
            data.append(10)
            do { try FileHandle.standardOutput.write(contentsOf: data) } catch { exit(0) }
        }
        func error(_ code: Int, _ message: String) {
            reply("error", ["code": code, "message": message])
        }
        guard line.count <= MCPSocket.requestLimit else { return error(-32600, "Request too large") }
        guard let object = try? JSONSerialization.jsonObject(with: line, options: .fragmentsAllowed)
        else { return error(-32700, "Parse error") }
        guard let request = object as? JSONObject, request["jsonrpc"] as? String == "2.0",
              let method = request["method"] as? String else { return error(-32600, "Invalid request") }
        // Never answer or execute a notification, including an id-less tools/call.
        guard let requestID = request["id"] else {
            if method == "notifications/cancelled", let params = request["params"] as? JSONObject,
               let key = params["requestId"] as? AnyHashable, let fd = pending[key], fd >= 0 {
                pending[key] = -1
                shutdown(fd, SHUT_RDWR)
            }
            return
        }
        let number = requestID as? NSNumber
        guard requestID is String || (number != nil && CFGetTypeID(number) != CFBooleanGetTypeID()
            && requestID is Int) else { return error(-32600, "Invalid request ID") }
        id = requestID
        guard let params = (request["params"] ?? JSONObject()) as? JSONObject
        else { return error(-32602, "Invalid params") }
        let meta = params["_meta"] as? JSONObject
        let version = meta?["io.modelcontextprotocol/protocolVersion"] as? String
        let versions = [modern] + legacy
        if let version, !versions.contains(version) {
            return reply("error", ["code": -32022, "message": "Unsupported protocol version",
                                   "data": ["supported": versions, "requested": version] as JSONObject])
        }
        func result(_ body: JSONObject) {
            var value = body
            if version == modern || method == "server/discover" { value["resultType"] = "complete" }
            reply("result", value)
        }
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            result(["protocolVersion": legacy.contains(requested) ? requested : legacy[0],
                    "serverInfo": info, "capabilities": capabilities])
        case "server/discover":
            result(["supportedVersions": versions, "capabilities": capabilities,
                    "_meta": ["io.modelcontextprotocol/serverInfo": info]])
        case "ping":
            result([:])
        case "tools/list":
            guard params["cursor"] == nil else { return error(-32602, "Invalid cursor") }
            result(["tools": MCPRegistry.definitions])
        case "tools/call":
            guard let name = params["name"] as? String,
                  MCPRegistry.definitions.contains(where: { $0["name"] as? String == name }),
                  let arguments = (params["arguments"] ?? JSONObject()) as? JSONObject
            else { return error(-32602, "Unknown tool or invalid arguments") }
            guard let key = requestID as? AnyHashable, pending[key] == nil, pending.count < 4
            else { return error(-32600, "Duplicate ID or too many pending calls") }
            do {
                let fd = try MCPSocket.startCall(["name": name, "arguments": arguments])
                pending[key] = fd
                DispatchQueue.global().async(group: calls) { [result] in
                    let response = try? MCPSocket.read(fd, limit: MCPSocket.responseLimit, timeout: 120)
                    serial.sync {
                        Darwin.close(fd)
                        guard pending.removeValue(forKey: key) == fd else { return }
                        result(response ?? toolResult("No reply. Check the current state before retrying.", failed: true))
                    }
                }
            } catch {
                result(toolResult("Usque Native unavailable. Open the app and enable MCP in Preferences.", failed: true))
            }
        default:
            error(-32601, "Method not found")
        }
    }
}

private func toolResult(_ text: String, failed: Bool) -> JSONObject {
    ["content": [["type": "text", "text": text]], "isError": failed]
}

/// One newline-delimited tool call per connection. The GUI owns all authorization and execution.
@MainActor
final class MCPServer {
    private let store: Store
    private let listener: DispatchSourceRead
    private var clients: [Int32: Task<Void, Never>] = [:]

    init(store: Store) throws {
        self.store = store
        let fd = try MCPSocket.listen()
        listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        listener.setCancelHandler { Darwin.close(fd) }
        listener.setEventHandler { [weak self] in self?.accept(fd) }
        listener.resume()
    }

    func stop() {
        guard !listener.isCancelled else { return }
        listener.cancel()
        unlink(MCPSocket.path)
        for (fd, task) in clients {
            task.cancel()
            shutdown(fd, SHUT_RDWR)
        }
    }

    private func accept(_ listenerFD: Int32) {
        guard !listener.isCancelled else { return }
        let fd = Darwin.accept(listenerFD, nil, nil)
        guard fd >= 0 else { return }
        guard clients.count < 4, MCPSocket.configure(fd), MCPSocket.trusted(fd) else {
            Darwin.close(fd)
            return
        }
        clients[fd] = Task { [self] in
            defer { clients[fd] = nil }
            let request = await Task.detached { try? MCPSocket.read(fd, limit: MCPSocket.requestLimit, timeout: 3) }.value
            guard let request, let name = request["name"] as? String,
                  let arguments = request["arguments"] as? JSONObject,
                  let task = clients[fd], !task.isCancelled, UserDefaults.standard.bool(forKey: "mcpEnabled") else {
                Darwin.close(fd)
                return
            }

            // Once the request is read, any further input or EOF ends this connection.
            // Monitor on a background queue so cancellation also works during an AppKit modal loop.
            let monitorFD = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            guard monitorFD >= 0 else { Darwin.close(fd); return }
            defer { Darwin.close(fd) }
            let disconnect = DispatchSource.makeReadSource(fileDescriptor: monitorFD, queue: .global())
            disconnect.setEventHandler { task.cancel(); disconnect.cancel() }
            disconnect.setCancelHandler { Darwin.close(monitorFD) }
            disconnect.resume()
            defer { disconnect.cancel() }
            let response: JSONObject
            do {
                let value = try await MCPRegistry.call(name, arguments: arguments, store: store)
                guard JSONSerialization.isValidJSONObject(value) else { throw MCPSocket.Failure.invalid }
                let data = try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])
                response = toolResult(String(decoding: data, as: UTF8.self), failed: false)
            } catch {
                response = toolResult((error as? MCPError)?.message ?? "Tool call failed.", failed: true)
            }
            guard !Task.isCancelled else { return }
            await Task.detached { try? MCPSocket.write(fd, response, limit: MCPSocket.responseLimit) }.value
        }
    }
}

private enum MCPSocket {
    enum Failure: Error { case invalid, refused }
    static let requestLimit = 64 * 1024
    static let responseLimit = 4 * 1024 * 1024
    #if INTEGRATION
    static let directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path + "/test-mcp"
    #else
    static let directory = NSHomeDirectory() + "/Library/Caches/Usque-MCP"
    #endif
    static let path = directory + "/control.sock"

    private static func owned(_ path: String, mode: mode_t) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_uid == geteuid() && info.st_mode == mode
    }

    static func trusted(_ fd: Int32) -> Bool {
        var uid: uid_t = 0, gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == geteuid()
    }

    static func configure(_ fd: Int32) -> Bool {
        var yes: Int32 = 1
        return fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0
            && setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    private static func open(server: Bool) throws -> Int32 {
        var address = sockaddr_un()
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.invalid }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { dest in bytes.withUnsafeBytes { dest.copyBytes(from: $0) } }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.invalid }
        do {
            guard configure(fd) else { throw Failure.invalid }
            let size = socklen_t(MemoryLayout<sockaddr_un>.size)
            let rc = withUnsafePointer(to: &address) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    server ? Darwin.bind(fd, $0, size) : Darwin.connect(fd, $0, size)
                }
            }
            if rc != 0 {
                if !server && errno == ECONNREFUSED { throw Failure.refused }
                guard !server, errno == EINPROGRESS else { throw Failure.invalid }
                try wait(fd, POLLOUT, until: ProcessInfo.processInfo.systemUptime + 3)
            }
            guard server || trusted(fd) else { throw Failure.invalid }
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    static func listen() throws -> Int32 {
        guard mkdir(directory, 0o700) == 0 || errno == EEXIST,
              owned(directory, mode: S_IFDIR | 0o700) else { throw Failure.invalid }
        // Only clean up our own private socket after an unclean shutdown.
        if owned(path, mode: S_IFSOCK | 0o600) {
            do {
                let active = try open(server: false)
                Darwin.close(active)
                throw Failure.invalid
            } catch Failure.refused {
                guard unlink(path) == 0 else { throw Failure.invalid }
            }
        }
        let fd = try open(server: true)
        guard chmod(path, 0o600) == 0, Darwin.listen(fd, 4) == 0 else {
            Darwin.close(fd)
            unlink(path)
            throw Failure.invalid
        }
        return fd
    }

    static func startCall(_ request: JSONObject) throws -> Int32 {
        guard owned(directory, mode: S_IFDIR | 0o700), owned(path, mode: S_IFSOCK | 0o600)
        else { throw Failure.invalid }
        let fd = try open(server: false)
        do {
            try write(fd, request, limit: requestLimit)
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    private static func wait(_ fd: Int32, _ event: Int32, until deadline: TimeInterval) throws {
        var descriptor = pollfd(fd: fd, events: Int16(event), revents: 0)
        while true {
            let left = deadline - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { throw Failure.invalid }
            let ready = Darwin.poll(&descriptor, 1, Int32(ceil(left * 1000)))
            if ready > 0 { return }
            if ready == 0 || errno != EINTR { throw Failure.invalid }
        }
    }

    static func read(_ fd: Int32, limit: Int, timeout: TimeInterval) throws -> JSONObject {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while data.count <= limit {
            try wait(fd, POLLIN, until: deadline)
            let n = Darwin.recv(fd, &buffer, buffer.count, 0)
            if n < 0 && (errno == EAGAIN || errno == EINTR) { continue }
            guard n > 0 else { throw Failure.invalid }
            data.append(contentsOf: buffer.prefix(n))
            if data.last == 10, data.count <= limit + 1,
               let object = try JSONSerialization.jsonObject(with: data) as? JSONObject { return object }
        }
        throw Failure.invalid
    }

    static func write(_ fd: Int32, _ object: JSONObject, limit: Int) throws {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        guard data.count <= limit else { throw Failure.invalid }
        data.append(10)
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw Failure.invalid }
            var offset = 0
            while offset < bytes.count {
                try wait(fd, POLLOUT, until: deadline)
                let n = Darwin.send(fd, base.advanced(by: offset), bytes.count - offset, 0)
                if n < 0 && (errno == EAGAIN || errno == EINTR) { continue }
                guard n > 0 else { throw Failure.invalid }
                offset += n
            }
        }
    }
}
