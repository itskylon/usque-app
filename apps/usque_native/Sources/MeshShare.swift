import Darwin
import Foundation
import Network

struct MeshShareUsage: Decodable, Equatable {
    let upload, download: UInt64
    enum CodingKeys: String, CodingKey {
        case upload = "Upload", download = "Download"
    }
}

// Read original company predicates, never the final route of a user-selectable
// group. A ChatGPT rule choosing WARP does not become a shared company rule.
struct MeshShareDomains: Encodable, Equatable {
    let exact, suffix: [String]

    static func fromCompanyList(_ rule: PolicyRule) -> Bool {
        rule.target == "KNGROUP" && rule.bucket == PriorityKind.company.rawValue
    }

    private static func normalized(_ value: String) -> String {
        var host = value.lowercased()
        if host.last == "." { host.removeLast() }
        return host
    }

    // Older snapshots lost list provenance. Only annotate predicates that
    // exactly match the locally cached list, without changing routing or nodes.
    static func verifiedSnapshot(_ snapshot: PolicySnapshot, against rules: [PolicyRule]) -> PolicySnapshot? {
        guard let expected = Self(rules) else { return nil }
        let exact = Set(expected.exact), suffix = Set(expected.suffix)
        var result = snapshot
        for (i, rule) in snapshot.rules.enumerated() where rule.target == "KNGROUP" && rule.bucket == nil {
            let host = normalized(rule.value)
            if (rule.type == "DOMAIN" && exact.contains(host)) ||
                (rule.type == "DOMAIN-SUFFIX" && suffix.contains(host)) {
                result.rules[i].bucket = PriorityKind.company.rawValue
            }
        }
        return Self(result.rules) == expected ? result : nil
    }

    init?(_ rules: [PolicyRule]) {
        var exact = Set<String>(), suffix = Set<String>()
        for rule in rules where Self.fromCompanyList(rule) {
            let host = Self.normalized(rule.value)
            guard host.utf8.count <= 253, host.contains("."), IPv4Address(host) == nil,
                  host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                      (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                          label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                  }) else { return nil }
            switch rule.type {
            case "DOMAIN": exact.insert(host)
            case "DOMAIN-SUFFIX": suffix.insert(host)
            default: return nil
            }
        }
        guard !exact.isEmpty || !suffix.isEmpty else { return nil }
        self.exact = exact.sorted()
        self.suffix = suffix.sorted()
    }
}

struct MeshShareContext: Equatable, Encodable {
    let profile: UUID
    let socket: UInt64
    let names: MeshShareDomains

    static func privateInode(_ path: URL, kind: mode_t) -> UInt64? {
        var info = stat()
        guard lstat(path.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == kind, info.st_mode & 0o077 == 0 else { return nil }
        return UInt64(info.st_ino)
    }

    // Only the app, engine and mesh process for this launch share these paths.
    // Re-enabling always requires a new version, even for the same devices.
    func publish(at path: URL, ids: Set<String>) throws -> String {
        struct Grant: Encodable {
            let version, profile: UUID
            let socket: UInt64
            let names: MeshShareDomains
        }
        struct Allow: Encodable { let Version: UUID; let IDs: [String] }
        let version = UUID()
        let data = try JSONEncoder().encode(Grant(version: version, profile: profile, socket: socket, names: names))
        guard data.count <= 1_048_576, (1...128).contains(ids.count), !ids.contains(""),
              Self.privateInode(path.deletingLastPathComponent(), kind: S_IFDIR) != nil else {
            throw EngineError.unavailable
        }
        let command = try JSONEncoder().encode(Allow(Version: version, IDs: ids.sorted()))
        try data.write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        return "share-on " + String(decoding: command, as: UTF8.self)
    }
}
