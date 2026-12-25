import Foundation

enum PolicyResolver {
    // A Surge policy can itself be a group. Resolve a snapshot once, never on
    // the connection path. Only actual supported node names are eligible.
    static func routes(groups: [PolicyGroup], nodes: Set<String>, latency: [String: Int],
                       chains: Set<String> = [], fixedNodes: [String: String] = [:]) -> [String: [String]] {
        let byName = Dictionary(grouping: groups, by: \.name)
        var result = Dictionary(uniqueKeysWithValues: nodes.map { ($0, [$0]) })
        for name in byName.keys { result[name] = nil }
        for id in chains { result[id] = [id] }
        result["DIRECT"] = ["DIRECT"]
        result["REJECT"] = ["REJECT"]
        for name in ["KNGROUP", "WARP", "WARP · HTTP", "WARP · SOCKS5", "Usque-WARP",
                     "Usque-WARP-Auto", "Usque-WARP-HTTP", "Usque-WARP-SOCKS5"] {
            result[name] = ["WARP"]
        }
        var stack = Set<String>()
        func resolve(_ name: String) -> [String] {
            if let resolved = result[name] { return resolved }
            guard let matches = byName[name], matches.count == 1, let group = matches.first,
                  stack.count < 64, stack.insert(name).inserted else { return [] }
            defer { stack.remove(name) }
            let choices: [String]
            // A Claude selection must be one concrete outlet, even when a
            // stale import points to a group that currently has just one node.
            if group.isClaude && (group.type != "select" || group.selected.hasPrefix("chain:") ||
                (group.selected != "KNGROUP" && byName[group.selected] != nil)) { return [] }
            switch group.type {
            case "select":
                // A vanished or unsupported selection must never fall through to DIRECT.
                choices = group.options.contains(group.selected) ? resolve(group.selected) : []
            case "url-test", "smart", "fallback":
                if let node = fixedNodes[name] {
                    choices = group.options.contains(node) && nodes.contains(node) && byName[node] == nil ? [node] : []
                    break
                }
                var seen = Set<String>()
                let healthy = group.options.flatMap(resolve).filter {
                    $0 != "WARP" && !$0.hasPrefix("chain:") && seen.insert($0).inserted && (latency[$0] ?? 0) >= 0
                }
                if group.type == "fallback" {
                    choices = healthy
                } else {
                    // Stable order for ties and untested nodes.
                    choices = healthy.sorted { (latency[$0] ?? Int.max) < (latency[$1] ?? Int.max) }
                }
            default: choices = []
            }
            result[name] = choices
            return choices
        }
        for group in groups { _ = resolve(group.name) }
        for group in groups where result[group.name]?.isEmpty != false { result[group.name] = ["REJECT"] }
        return result
    }

    enum Failure: Error { case invalidList, tooLarge }

    private static let fileLimit = 8 * 1024 * 1024
    private static let totalLimit = 24 * 1024 * 1024
    private static let ruleLimit = 250_000

    static func expand(_ rules: [PolicyRule]) async throws -> [PolicyRule] {
        try await expandWithStats(rules).rules
    }

    static func expandWithStats(_ rules: [PolicyRule]) async throws -> (rules: [PolicyRule], skipped: Int) {
        var lists = [String: Data]()
        var size = 0
        for rule in rules where rule.type == "RULE-SET" || rule.type == "DOMAIN-SET" {
            try Task.checkCancellation()
            guard lists[rule.value] == nil else { continue }
            guard lists.count < 128 else { throw Failure.tooLarge }
            let data: Data
            if rule.value.hasPrefix("surge-cache://") {
                guard let contents = try PolicyImport.cachedRules(rule.value) else { throw Failure.invalidList }
                data = contents
            } else {
                data = try await fetch(rule.value)
            }
            size += data.count
            guard data.count <= fileLimit, size <= totalLimit else { throw Failure.tooLarge }
            lists[rule.value] = data
        }
        return try materialize(rules, lists: lists)
    }

    // File content may supply match predicates only. It cannot override the
    // target, initiate a second fetch, or install a catch-all rule.
    static func materialize(_ rules: [PolicyRule], lists: [String: Data]) throws -> (rules: [PolicyRule], skipped: Int) {
        var skipped = 0
        var expanded = [PolicyRule]()
        var seen = Set<String>()
        func append(_ rule: PolicyRule) throws {
            guard seen.insert("\(rule.bucket ?? "")\0\(rule.type)\0\(rule.value)\0\(rule.target)").inserted else { return }
            guard expanded.count < ruleLimit else { throw Failure.tooLarge }
            expanded.append(rule)
        }
        for rule in rules {
            guard rule.type == "RULE-SET" || rule.type == "DOMAIN-SET" else {
                try append(rule)
                continue
            }
            guard let data = lists[rule.value], !data.isEmpty, data.count <= fileLimit,
                  let source = String(data: data, encoding: .utf8), !source.utf8.contains(0) else { throw Failure.invalidList }
            var recognized = false
            for line in source.split(whereSeparator: \.isNewline) {
                guard line.utf8.count <= 8192 else { throw Failure.tooLarge }
                let entry = line.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}")))
                guard !entry.isEmpty, !entry.hasPrefix("#"), !entry.hasPrefix("//"),
                      !entry.hasPrefix(";"), entry != "[Rule]" else { continue }
                guard var match = parse(entry, domainSet: rule.type == "DOMAIN-SET", target: rule.target) else {
                    // Never accept a partial company list which could send the
                    // unmatched remainder through a less restrictive rule.
                    if rule.target == "KNGROUP" { throw Failure.invalidList }
                    skipped += 1
                    // Surge has lists made entirely of process or application
                    // predicates. Count those separately from a corrupt file.
                    if let prefix = entry.split(separator: ",", maxSplits: 1).first,
                       ["USER-AGENT", "PROCESS-NAME", "AND", "OR", "NOT", "URL-REGEX",
                        "SRC-IP", "IP-ASN", "PROTOCOL", "GEOIP"].contains(prefix.uppercased()) {
                        recognized = true
                    }
                    continue
                }
                recognized = true
                match.bucket = rule.bucket
                try append(match)
            }
            guard recognized else { throw Failure.invalidList }
        }
        return (expanded, skipped)
    }

    static func parse(_ line: String, domainSet: Bool, target: String) -> PolicyRule? {
        let type: String
        let value: String
        if domainSet {
            type = line.hasPrefix(".") ? "DOMAIN-SUFFIX" : "DOMAIN"
            value = line.hasPrefix(".") ? String(line.dropFirst()) : line
        } else {
            let fields = line.split(separator: ",", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count >= 2 else { return nil }
            type = fields[0].trimmingCharacters(in: .whitespaces).uppercased()
            value = fields[1].trimmingCharacters(in: .whitespaces)
        }
        guard !value.isEmpty, value.utf8.count <= 512, !value.contains(","), !value.contains("://"), !value.contains("@"),
              !value.contains(where: \.isWhitespace) else { return nil }
        switch type {
        case "DOMAIN", "DOMAIN-SUFFIX":
            guard !value.contains("/"), !value.contains("*"), !value.hasPrefix(".") else { return nil }
        case "DOMAIN-KEYWORD", "DOMAIN-WILDCARD": break
        case "IP-CIDR", "IP-CIDR6":
            let parts = value.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let bits = Int(parts[1]), bits >= 0 else { return nil }
            if type == "IP-CIDR" {
                var address = in_addr()
                guard bits <= 32, inet_pton(AF_INET, String(parts[0]), &address) == 1 else { return nil }
            } else {
                var address = in6_addr()
                guard bits <= 128, inet_pton(AF_INET6, String(parts[0]), &address) == 1 else { return nil }
            }
        case "DEST-PORT":
            guard let port = UInt16(value), port > 0 else { return nil }
        default: return nil
        }
        return PolicyRule(type: type, value: value, target: target)
    }

    static func publicURL(_ address: String) -> URL? {
        guard let url = URL(string: address), url.scheme == "https", url.host == "raw.githubusercontent.com",
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              url.path.split(separator: "/").count >= 4 else { return nil }
        return url
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    private static func fetch(_ address: String) async throws -> Data {
        guard let url = publicURL(address) else { throw Failure.invalidList }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 20
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= fileLimit else {
            throw Failure.invalidList
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < fileLimit else { throw Failure.tooLarge }
            data.append(byte)
        }
        return data
    }
}
