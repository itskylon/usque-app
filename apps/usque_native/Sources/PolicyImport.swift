import CryptoKit
import Darwin
import Foundation

enum PolicyImport {
    enum Failure: Error { case unavailable, invalid, protectedRule }
    private struct Section: Decodable {
        let exists: Bool
        let content: String
        let revision: String
    }
    private struct Runtime: Decodable {
        struct Group: Decodable {
            struct Option: Decodable {
                let name: String
                let enabled: Bool?
            }
            let name: String
            let selected: String?
            let options: [Option]
        }
        let groups: [Group]
    }

    private static func section(_ name: String) async throws -> Section {
        guard let data = await SurgeMonitor.response(["profile", "section", "get", name], limit: 8 << 20),
              let result = try? JSONDecoder().decode(Section.self, from: data), result.exists else {
            throw Failure.unavailable
        }
        return result
    }

    static func load() async throws -> PolicySnapshot {
        try await load(includeNodes: false).snapshot
    }

    static func load(includeNodes: Bool) async throws -> (snapshot: PolicySnapshot, proxySection: String?) {
        // The runtime command expands include-all-proxies and policy-path, but
        // returns groups alphabetically. The profile provides order and kind.
        let profile = try await section("Proxy Group")
        let rules = try await section("Rule")
        let proxies = includeNodes ? try await proxySection() : nil
        guard let runtime = await SurgeMonitor.response(["policy-group", "list"], limit: 8 << 20),
              try await section("Proxy Group").revision == profile.revision,
              try await section("Rule").revision == rules.revision else { throw Failure.unavailable }
        return (try parse(groups: profile.content, rules: rules.content, runtime: runtime), proxies)
    }

    // This is a separate, explicit import. Group synchronization never requests
    // the Proxy section or persists Surge resource URLs and authorization.
    static func proxySection() async throws -> String {
        let source = try await section("Proxy").content
        let proxies = lines(source).filter { line in
            let fields = line.split(separator: "=", maxSplits: 1)
            guard fields.count == 2 else { return false }
            let components = fields[1].split(separator: ",", maxSplits: 2)
            guard components.count == 3,
                  ["http","https","socks5","ss","vmess","vless","trojan"].contains(clean(components[0]).lowercased())
            else { return false }
            let host = clean(components[1]).lowercased()
            return !host.hasPrefix("127.") && !["localhost", "::1", "[::1]"].contains(host)
        }
        return "[Proxy]\n" + proxies.joined(separator: "\n")
    }

    private static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter {
            !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix(";") && !$0.hasPrefix("//")
        }
    }

    private static func clean(_ field: Substring) -> String {
        let value = field.trimmingCharacters(in: .whitespaces)
        if value.count >= 2, value.first == "\"", value.last == "\"" { return String(value.dropFirst().dropLast()) }
        return value
    }

    static func parse(groups: String, rules: String, runtime: Data) throws -> PolicySnapshot {
        let live = try JSONDecoder().decode(Runtime.self, from: runtime)
        let byName = Dictionary(grouping: live.groups, by: \.name)
        var seen = Set<String>()
        var snapshot = PolicySnapshot(groups: [], rules: [], skipped: 0)
        for line in lines(groups) {
            let fields = line.split(separator: "=", maxSplits: 1)
            guard fields.count == 2, let first = fields[1].split(separator: ",", maxSplits: 1).first else {
                throw Failure.invalid
            }
            let name = clean(fields[0]), type = clean(first).lowercased()
            guard !name.isEmpty, seen.insert(name).inserted, let matches = byName[name], matches.count == 1,
                  let group = matches.first else { throw Failure.invalid }
            guard ["select", "url-test", "fallback", "smart"].contains(type) else {
                snapshot.skipped += 1
                continue
            }
            var added = Set<String>()
            let options = group.options.filter { $0.enabled != false && added.insert($0.name).inserted }.map(\.name)
            snapshot.groups.append(PolicyGroup(name: name, type: type, options: options, selected: group.selected ?? ""))
        }
        guard !snapshot.groups.isEmpty else { throw Failure.invalid }
        for line in lines(rules) {
            let fields = line.split(separator: ",", maxSplits: 3, omittingEmptySubsequences: false).map(clean)
            let type = fields[0].uppercased()
            if type == "FINAL", fields.count >= 2, !fields[1].isEmpty {
                snapshot.rules.append(PolicyRule(type: type, value: "", target: fields[1]))
                continue
            }
            if fields.count >= 3, !fields[2].isEmpty {
                let value = fields[1], target = fields[2].uppercased() == "KNGROUP" ? "KNGROUP" : fields[2]
                if type == "RULE-SET" || type == "DOMAIN-SET" {
                    if let rule = listRule(type, value, target) {
                        snapshot.rules.append(rule)
                        continue
                    }
                } else if let rule = PolicyResolver.parse(type + "," + value, domainSet: false, target: target) {
                    snapshot.rules.append(rule)
                    continue
                }
                if target == "KNGROUP" { throw Failure.protectedRule }
            }
            snapshot.skipped += 1
        }
        return snapshot
    }

    private static func listRule(_ type: String, _ value: String, _ target: String) -> PolicyRule? {
        guard let reference = cacheReference(value) else { return nil }
        let origin: PriorityKind?
        switch URL(string: value)?.lastPathComponent.lowercased() {
        case "customdomain.list": origin = .custom
        case "company.list" where target == "KNGROUP": origin = .company
        default: origin = nil
        }
        return PolicyRule(type: type, value: reference, target: target, bucket: origin?.rawValue)
    }

    // Old snapshots lack the resource reference. Prefer the active Rule section.
    // Offline, require a single unambiguous source across local Surge profiles.
    static func companySource() async throws -> PolicyRule {
        if let active = try? await section("Rule") {
            return try companySource(in: ["[Rule]\n" + active.content])
        }
        let fm = FileManager.default
        let directory = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Surge/Profiles")
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .filter { $0.pathExtension.lowercased() == "conf" }
        guard files.count <= 32 else { throw Failure.invalid }
        var remaining = 24 << 20
        return try companySource(in: files.map { file in
            guard let data = try readLocalFile(file), data.count <= remaining,
                  let text = String(data: data, encoding: .utf8) else { throw Failure.unavailable }
            remaining -= data.count
            return text
        })
    }

    static func companySource(in profiles: [String]) throws -> PolicyRule {
        var source: PolicyRule?
        for profile in profiles {
            var inRules = false
            for line in lines(profile) {
                if line.hasPrefix("[") { inRules = line.lowercased() == "[rule]"; continue }
                guard inRules else { continue }
                let fields = line.split(separator: ",", maxSplits: 3, omittingEmptySubsequences: false).map(clean)
                guard fields.count >= 3, ["RULE-SET", "DOMAIN-SET"].contains(fields[0].uppercased()),
                      fields[2].uppercased() == "KNGROUP",
                      URL(string: fields[1])?.lastPathComponent.lowercased() == "company.list" else { continue }
                guard let rule = listRule(fields[0].uppercased(), fields[1], "KNGROUP"),
                      source == nil || source == rule else { throw Failure.protectedRule }
                source = rule
            }
        }
        guard let source else { throw Failure.unavailable }
        return source
    }

    // Surge indexes External Resource using the MD5 of the exact URL. This is
    // only a cache filename, never a signature. The URL may contain credentials.
    private static func cacheReference(_ raw: String) -> String? {
        guard let url = URL(string: raw), url.scheme == "https", url.host == "raw.githubusercontent.com",
              url.port == nil, url.fragment == nil, url.path.split(separator: "/").count >= 4 else { return nil }
        let key = Insecure.MD5.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
        return "surge-cache://\(key)/rules"
    }

    static func cachedRules(_ reference: String) throws -> Data? {
        guard let url = URL(string: reference), url.scheme == "surge-cache", let key = url.host,
              key.utf8.count == 32, key.allSatisfy(\.isHexDigit) else { return nil }
        let file = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/com.nssurge.surge-mac/External Resource")
            .appendingPathComponent(key)
        return try readLocalFile(file)
    }

    private static func readLocalFile(_ file: URL) throws -> Data? {
        let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        let limit = 8 << 20
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_size > 0, info.st_size <= limit,
              let data = try handle.read(upToCount: limit + 1), data.count == info.st_size else { return nil }
        return data
    }
}
