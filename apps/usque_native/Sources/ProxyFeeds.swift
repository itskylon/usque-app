import Foundation
import Darwin

/// Treat feeds as node data only. Rules, scripts and remote providers are never evaluated.
enum ProxyFeeds {
    private enum Failure: Error { case download, invalid, limit, duplicate }
    private typealias Fields = [String: String]
    private static let maxBytes = 4 * 1024 * 1024
    private static let maxNodes = 4096

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func fetch(_ url: URL) async throws -> [ProxyNode] {
        guard url.scheme?.lowercased() == "https", let host = url.host, validHost(unbracket(host)),
              url.user == nil, url.password == nil, url.fragment == nil, (1...65535).contains(url.port ?? 443),
              url.absoluteString.utf8.count <= 8192 else { throw Failure.invalid }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var data = Data()
        do {
            let (bytes, response) = try await session.bytes(from: url)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.expectedContentLength <= maxBytes else { throw Failure.download }
            for try await byte in bytes {
                guard data.count < maxBytes else { throw Failure.limit }
                data.append(byte)
            }
        } catch {
            // Foundation's underlying error may contain the entire subscription URL.
            throw Failure.download
        }
        try Task.checkCancellation()
        return try parse(data)
    }

    static func parse(_ data: Data) throws -> [ProxyNode] {
        guard data.count <= maxBytes, var text = String(data: data, encoding: .utf8) else { throw Failure.invalid }
        if text.first == "\u{feff}" { text.removeFirst() }
        if !text.contains(":"), let decoded = decode64(text) { text = decoded }
        let trimmed = trim(text)
        var nodes = [ProxyNode](), names = Set<String>()
        func append(_ fields: Fields) throws {
            guard let node = node(fields) else { return }
            guard nodes.count < maxNodes else { throw Failure.limit }
            guard names.insert(node.name).inserted else { throw Failure.duplicate }
            nodes.append(node)
        }
        if (trimmed.first == "{" || trimmed.first == "["),
           let object = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) {
            let proxies = (object as? [String: Any])?["proxies"] ?? object
            guard let list = proxies as? [[String: Any]], list.count <= maxNodes else { throw Failure.invalid }
            for item in list { try append(jsonFields(item)) }
        } else {
            guard text.utf8.lazy.filter({ $0 == 10 || $0 == 13 }).prefix(100_001).count <= 100_000 else {
                throw Failure.limit
            }
            let lines = text.split(whereSeparator: \.isNewline)
            guard lines.allSatisfy({ $0.utf8.count <= 16_384 }) else { throw Failure.limit }
            if let first = lines.firstIndex(where: { $0.hasPrefix("proxies:") }) {
                try clash(lines[first...], append)
            } else {
                func section(_ line: String) -> Bool { line.hasPrefix("[") && line.hasSuffix("]") && !line.contains("=") }
                var inProxy = !lines.contains(where: { section(trim($0)) })
                for raw in lines {
                    let line = trim(raw)
                    if section(line) { inProxy = line.lowercased() == "[proxy]"; continue }
                    guard inProxy, !line.isEmpty, !line.hasPrefix("#"), !line.hasPrefix(";") else { continue }
                    let link = line.firstIndex(of: ":").map { !line[..<$0].contains("=") } ?? false
                    if let fields = link && line.contains("://") ? uri(line) : surge(line) { try append(fields) }
                }
            }
        }
        guard !nodes.isEmpty else { throw Failure.invalid }
        return nodes
    }

    private static func trim<S: StringProtocol>(_ value: S) -> String {
        String(value).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decode64(_ input: String) -> String? {
        var text = input.filter { !$0.isWhitespace }.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: text) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func unbracket(_ host: String) -> String {
        host.first == "[" && host.last == "]" ? String(host.dropFirst().dropLast()) : host
    }

    private static func validHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253, !host.utf8.contains(0) else { return false }
        var addr = in_addr(), addr6 = in6_addr()
        if inet_aton(host, &addr) == 1 {
            let first = UInt32(bigEndian: addr.s_addr) >> 24
            return first != 127 && first != 0 && first < 224 && inet_pton(AF_INET, host, &addr) == 1
        }
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            let ip = withUnsafeBytes(of: addr6) { Array($0) }
            return ip[0] != 0xff && !ip.prefix(12).allSatisfy({ $0 == 0 }) &&
                !(ip.prefix(10).allSatisfy { $0 == 0 } && ip[10] == 0xff && ip[11] == 0xff)
        }
        return host.contains(".") && !host.lowercased().hasSuffix(".localhost")
            && host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
                (1...63).contains($0.utf8.count) && $0.first != "-" && $0.last != "-" &&
                $0.allSatisfy { $0.isASCII && ($0.isNumber || $0.isLetter || $0 == "-") }
            }
    }

    private static func node(_ fields: Fields) -> ProxyNode? {
        guard var type = fields["type"]?.lowercased(), let rawHost = fields["server"],
              let port = Int(fields["port"] ?? ""), (1...65535).contains(port),
              fields.values.allSatisfy({ $0.utf8.count <= 2048 && $0.rangeOfCharacter(from: .controlCharacters) == nil })
        else { return nil }
        let host = unbracket(rawHost)
        guard validHost(host) else { return nil }
        let name = trim(fields["name"] ?? "\(host):\(port)")
        guard !name.isEmpty, name.utf8.count <= 256,
              !["DIRECT", "REJECT", "REJECT-DROP", "WARP", "KNGROUP"].contains(name.uppercased()) else { return nil }
        let tls = ["true", "1", "tls"].contains(fields["tls"]?.lowercased())
        if type == "http", tls { type = "https" }
        if type == "socks" { type = "socks5" }
        if type == "shadowsocks" { type = "ss" }
        let username = fields["username"] ?? "", password = fields["password"] ?? ""
        var options = Fields()
        if tls { options["tls"] = "true" }
        options["plugin"] = fields["plugin"]
        options["reality"] = fields["reality"]
        options["servername"] = fields["servername"] ?? fields["sni"]
        options["network"] = fields["ws"]?.lowercased() == "true" ? "ws" : fields["network"]?.lowercased()
        // Retain incompatible settings so the engine can refuse them instead
        // of quietly changing the transport or sending plaintext.
        if let mode = fields["tls"]?.lowercased(), !["", "false", "0", "none", "tls", "1", "true"].contains(mode) {
            options["unsupported"] = "security"
        }
        if fields["vmess-aead"]?.lowercased() == "false" || fields["vmess-aead"] == "0" ||
            !["", "none", "plain"].contains(fields["obfs"] ?? "") ||
            (type == "vless" && !["", "none"].contains(fields["encryption"] ?? "")) {
            options["unsupported"] = "transport"
        }
        options["ws-path"] = fields["ws-opts.path"] ?? fields["ws-path"]
        options["ws-host"] = fields["ws-opts.headers.host"] ?? fields["ws-host"]
        switch type {
        case "http", "https", "socks5":
            guard type != "socks5" || !tls else { return nil }
        case "trojan": guard !password.isEmpty else { return nil }
        case "ss":
            guard let cipher = fields["cipher"] ?? fields["encrypt-method"], !cipher.isEmpty, !password.isEmpty else { return nil }
            options["cipher"] = cipher
        case "vmess", "vless":
            let id = fields["uuid"] ?? username
            guard UUID(uuidString: id) != nil else { return nil }
            options["uuid"] = id
            options["cipher"] = fields["cipher"] ?? fields["encrypt-method"]
            options["alterId"] = fields["alterid"] ?? fields["alter-id"]
            options["flow"] = fields["flow"]
        default: return nil
        }
        return ProxyNode(name: name, type: type, host: host, port: port,
                         username: username, password: password, options: options)
    }

    private static func jsonFields(_ record: [String: Any], prefix: String = "") -> Fields {
        var result = Fields()
        for (key, value) in record {
            let field = prefix + key.lowercased()
            if field == "reality-opts" { result["reality"] = "true" }
            else if let string = value as? String {
                result[field] = string
            } else if let number = value as? NSNumber {
                result[field] = CFGetTypeID(number) == CFBooleanGetTypeID() ? String(number.boolValue) : number.stringValue
            } else if ["ws-opts", "ws-opts.headers"].contains(field), let map = value as? [String: Any] {
                result.merge(jsonFields(map, prefix: field + ".")) { first, _ in first }
            }
        }
        return result
    }

    private static func uri(_ line: String) -> Fields? {
        guard let sep = line.range(of: "://") else { return nil }
        let scheme = line[..<sep.lowerBound].lowercased()
        var body = String(line[sep.upperBound...])
        if scheme == "vmess", let decoded = decode64(body),
           let object = try? JSONSerialization.jsonObject(with: Data(decoded.utf8)) as? [String: Any] {
            var fields = jsonFields(object)
            let headerType = fields["type"]
            fields["type"] = scheme
            fields["name"] = fields["ps"]
            fields["server"] = fields["add"]
            fields["uuid"] = fields["id"]
            fields["network"] = fields["net"]
            if !["", "none"].contains(headerType ?? "") { fields["obfs"] = "unsupported" }
            fields["ws-host"] = fields["host"]
            fields["ws-path"] = fields["path"]
            fields["alterid"] = fields["aid"]
            fields["cipher"] = fields["scy"]
            return fields
        }
        let packed = ["ss", "socks", "socks5"].contains(scheme)
        if packed, !body.prefix(while: { $0 != "#" }).contains("@") {
            let parts = body.split(separator: "#", maxSplits: 1)
            if let raw = parts.first, let decoded = decode64(String(raw)),
               let index = decoded.lastIndex(of: "@") {
                body = Data(decoded[..<index].utf8).base64EncodedString()
                    .replacingOccurrences(of: "/", with: "_") + decoded[index...]
                if parts.count > 1 { body += "#" + parts[1] }
            }
        }
        guard let url = URLComponents(string: scheme + "://" + body),
              let host = url.host, let port = url.port, ["", "/"].contains(url.path) else { return nil }
        var result = ["type": scheme, "server": host, "port": String(port)]
        result["name"] = url.fragment
        let user = url.user ?? ""
        switch scheme {
        case "ss", "socks", "socks5":
            let field = scheme == "ss" ? "cipher" : "username"
            if let password = url.password { result[field] = user; result["password"] = password }
            else if !user.isEmpty {
                guard let pair = decode64(user)?.split(separator: ":", maxSplits: 1), pair.count == 2 else { return nil }
                result[field] = String(pair[0])
                result["password"] = String(pair[1])
            }
        case "trojan": result["password"] = user
        case "vmess", "vless": result["uuid"] = user
        default:
            result["username"] = user
            result["password"] = url.password
        }
        for item in url.queryItems ?? [] {
            switch item.name {
            case "sni", "flow", "plugin", "encryption": result[item.name] = item.value
            case "security":
                if item.value == "reality" { result["reality"] = "true" }
                result["tls"] = item.value
            case "type": result["network"] = item.value
            case "path": result["ws-path"] = item.value
            case "host": result["ws-host"] = item.value
            default: break
            }
        }
        return result
    }

    // Split only at the current mapping level. Respect quoted commas, body fragments
    // and nested ws-opts. This is a data-only YAML subset, not a YAML interpreter.
    private static func split(_ text: String, at separator: Character) -> [String]? {
        var parts = [String](), part = "", quote: Character?, escaped = false, depth = 0
        for ch in text {
            if let active = quote {
                if escaped { escaped = false }
                else if ch == "\\" && active == "\"" { escaped = true }
                else if ch == active { quote = nil }
            } else if ch == "#", part.last?.isWhitespace ?? true {
                break
            } else if ch == "\"" || ch == "'" {
                if part.last == ":" || part.last == "=" || part.last?.isWhitespace ?? true { quote = ch }
            } else if ch == "{" || ch == "[" { depth += 1 }
            else if ch == "}" || ch == "]" { depth -= 1; if depth < 0 { return nil } }
            else if ch == separator && depth == 0 {
                parts.append(trim(part)); part = ""; continue
            }
            part.append(ch)
        }
        guard quote == nil, depth == 0 else { return nil }
        parts.append(trim(part))
        return parts
    }

    private static func scalar(_ input: String) -> String? {
        let value = trim(input)
        if value.first == "\"" {
            return try? JSONDecoder().decode(String.self, from: Data(value.utf8))
        }
        if value.first == "'", value.count > 1, value.last == "'" {
            return String(value.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        return value
    }

    private static func surge(_ line: String) -> Fields? {
        guard let eq = line.firstIndex(of: "="), let name = scalar(String(line[..<eq])),
              let values = split(String(line[line.index(after: eq)...]), at: ","), values.count >= 3,
              let host = scalar(values[1]) else { return nil }
        var fields = ["name": name, "type": values[0].lowercased(), "server": host, "port": values[2]]
        for (index, value) in values.dropFirst(3).enumerated() {
            if let eq = value.firstIndex(of: "="), !value.hasPrefix("\""), !value.hasPrefix("'") {
                let key = trim(value[..<eq]).lowercased()
                fields[key] = scalar(String(value[value.index(after: eq)...]))
            } else if index < 2 {
                fields[index == 0 ? "username" : "password"] = scalar(value)
            }
        }
        if let headers = fields["ws-headers"] {
            for header in headers.split(separator: "|") {
                guard let colon = header.firstIndex(of: ":"), trim(header[..<colon]).lowercased() == "host" else { continue }
                guard let host = scalar(String(header[header.index(after: colon)...])) else { return nil }
                fields["ws-host"] = host
            }
        }
        return fields
    }

    private static func clash(_ lines: ArraySlice<Substring>, _ append: (Fields) throws -> Void) throws {
        var fields = Fields(), parents = [(depth: Int, key: String)]()
        var listDepth: Int?
        if let first = lines.first {
            let body = trim(first.dropFirst("proxies:".count))
            if body.hasPrefix("["), body.last == "]" {
                guard let items = split(String(body.dropFirst().dropLast()), at: ",") else { throw Failure.invalid }
                for item in items where item.hasPrefix("{") {
                    var record = Fields()
                    try mapping(item, into: &record, prefix: "")
                    try append(record)
                }
                return
            }
        }
        for raw in lines.dropFirst() {
            let line = trim(raw)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let depth = raw.prefix(while: { $0.isWhitespace }).count
            if line.hasPrefix("- ") && (listDepth == nil || listDepth == depth) {
                if !fields.isEmpty { try append(fields) }
                fields = [:]
                parents = []
                listDepth = depth
                let body = trim(line.dropFirst(2))
                guard let text = split(body, at: "\0")?.first else { throw Failure.invalid }
                if text.hasPrefix("{") {
                    try mapping(text, into: &fields, prefix: "")
                } else {
                    try entry(text, into: &fields, prefix: "")
                }
            } else if depth == 0 {
                break
            } else if let listDepth, depth > listDepth {
                while let last = parents.last, last.depth >= depth { parents.removeLast() }
                guard let text = split(line, at: "\0")?.first else { throw Failure.invalid }
                if text.hasSuffix(":") {
                    guard parents.count < 8 else { throw Failure.limit }
                    let key = trim(text.dropLast()).lowercased()
                    parents.append((depth, key))
                    if key == "reality-opts" { fields["reality"] = "true" }
                } else if !text.hasPrefix("- ") {
                    try entry(text, into: &fields, prefix: parents.map { $0.key + "." }.joined())
                }
            }
        }
        if !fields.isEmpty { try append(fields) }
    }

    private static func mapping(_ text: String, into fields: inout Fields, prefix: String) throws {
        guard text.last == "}", let parts = split(String(text.dropFirst().dropLast()), at: ",") else { throw Failure.invalid }
        for part in parts where !part.isEmpty { try entry(part, into: &fields, prefix: prefix) }
    }

    private static func entry(_ text: String, into fields: inout Fields, prefix: String) throws {
        guard let colon = text.firstIndex(of: ":"), let key = scalar(String(text[..<colon])) else { throw Failure.invalid }
        let field = prefix + key.lowercased()
        let value = trim(text[text.index(after: colon)...])
        if value.hasPrefix("{") {
            if ["ws-opts", "ws-opts.headers"].contains(field) {
                try mapping(value, into: &fields, prefix: field + ".")
            } else if field == "reality-opts" { fields["reality"] = "true" }
        } else if let ch = value.first, !["!", "*", "&"].contains(ch) {
            guard fields[field] == nil, let decoded = scalar(value) else { throw Failure.invalid }
            fields[field] = decoded
        }
    }
}
