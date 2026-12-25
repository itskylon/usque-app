import Foundation
import Darwin

enum PriorityKind: String, Codable { case company, mesh, custom, apps, direct, user, final }

struct PriorityRow: Identifiable, Codable, Equatable {
    let id: String
    let kind: PriorityKind
    var name: String
    var enabled = true
    var target = ""
    var entries = ""

    static func user(name: String, target: String, entries: String) -> Self {
        Self(id: UUID().uuidString, kind: .user, name: name, target: target, entries: entries)
    }

    static let defaults: [Self] = [
        Self(id: "company", kind: .company, name: "企业网络", target: "KNGROUP"),
        Self(id: "mesh", kind: .mesh, name: "Tailscale", target: "TAILSCALE"),
        Self(id: "custom", kind: .custom, name: "自定义规则"),
        Self(id: "apps", kind: .apps, name: "应用分流"),
        Self(id: "direct", kind: .direct, name: "直连规则"),
        Self(id: "final", kind: .final, name: "其他流量")
    ]

    static func reset(_ rows: [Self]) -> [Self] {
        var result = defaults
        result.insert(contentsOf: rows.filter { $0.kind == .user }, at: 3)
        return result
    }

    // Legacy libraries have no priorities. Never trust a stored ordering to
    // remove, disable or move either boundary, or introduce a second FINAL.
    static func valid(_ rows: [Self]) -> Bool {
        guard rows.count <= 128, rows.first == defaults.first, rows.last?.kind == .final,
              rows.last?.enabled == true, Set(rows.map(\.id)).count == rows.count else { return false }
        for base in defaults {
            guard let row = rows.first(where: { $0.kind == base.kind }), row.id == base.id,
                  row.name == base.name, row.entries.isEmpty,
                  row.kind != .mesh || row.target == base.target else { return false }
        }
        return rows.filter { $0.kind != .user }.count == defaults.count &&
            rows.filter { $0.kind == .user }.allSatisfy {
                UUID(uuidString: $0.id) != nil && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                $0.name.count <= 64 && !$0.target.isEmpty && $0.entries.utf8.count <= 262144
            }
    }
}

struct PolicyPreview: Decodable {
    let index: Int
    let target: String
    let candidates: [String]
    var path: [String]?
}

enum PriorityPlan {
    enum Failure: Error { case invalid, entries, tooLarge }

    static let initialRules = (try? compile(PolicyLibrary().snapshot, rows: PriorityRow.defaults)) ?? []

    private static func userRule(_ text: String, target: String) throws -> PolicyRule {
        let fields = text.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard fields.count <= 2, var value = fields.last?.lowercased(), !value.isEmpty else { throw Failure.entries }
        var v4 = in_addr(), v6 = in6_addr()
        let type: String
        if fields.count == 2 {
            type = fields[0].uppercased()
        } else if value.contains("/") {
            type = value.contains(":") ? "IP-CIDR6" : "IP-CIDR"
        } else if inet_pton(AF_INET, value, &v4) == 1 {
            type = "IP-CIDR"
            value += "/32"
        } else if inet_pton(AF_INET6, value, &v6) == 1 {
            type = "IP-CIDR6"
            value += "/128"
        } else {
            type = "DOMAIN-SUFFIX"
            if value.hasPrefix("*.") { value.removeFirst(2) }
            else if value.hasPrefix(".") { value.removeFirst() }
        }
        switch type {
        case "DOMAIN", "DOMAIN-SUFFIX":
            if value.hasSuffix(".") { value.removeLast() }
            guard !value.isEmpty, value.utf8.count <= 253,
                  value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                      !label.isEmpty && label.utf8.count <= 63 && label.allSatisfy {
                          $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
                      }
                  }) else { throw Failure.entries }
        case "IP-CIDR", "IP-CIDR6":
            let parts = value.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, let prefix = Int(parts[1]), String(prefix) == parts[1] else { throw Failure.entries }
        default: throw Failure.entries
        }
        guard let rule = PolicyResolver.parse(type + "," + value, domainSet: false, target: target) else { throw Failure.entries }
        return rule
    }

    private static func classify(_ rule: PolicyRule) -> PriorityKind {
        if rule.type == "FINAL" { return .final }
        if rule.target.uppercased() == "KNGROUP" { return .company }
        if rule.bucket == PriorityKind.custom.rawValue { return .custom }
        if ["DIRECT", "🚀 DIRECT"].contains(rule.target.uppercased()) { return .direct }
        return .apps
    }

    static func compile(_ snapshot: PolicySnapshot, rows: [PriorityRow]) throws -> [PolicyRule] {
        guard PriorityRow.valid(rows) else { throw Failure.invalid }
        let groups = Dictionary(grouping: snapshot.rules, by: classify)
        var rules = [PolicyRule]()
        rules.reserveCapacity(snapshot.rules.count + 3)
        for row in rows {
            // Choosing KNGROUP for an ordinary row selects the WARP transport
            // without promoting the entire row into the protected company set.
            let override = row.target.uppercased() == "KNGROUP" ? "WARP" : row.target
            func add(_ source: PolicyRule) {
                var rule = source
                rule.bucket = row.id
                if !override.isEmpty && row.kind != .company { rule.target = override }
                rules.append(rule)
            }
            if row.kind == .user {
                var count = 0
                for line in row.entries.split(whereSeparator: \.isNewline) {
                    let text = line.trimmingCharacters(in: .whitespaces)
                    if text.isEmpty { continue }
                    let rule = try userRule(text, target: override)
                    count += 1
                    guard count <= 4096 else { throw Failure.tooLarge }
                    if row.enabled { add(rule) }
                }
                guard count > 0 else { throw Failure.entries }
                continue
            }
            guard row.enabled else { continue }
            switch row.kind {
            case .company:
                add(PolicyRule(type: "DOMAIN-SUFFIX", value: "kn.work", target: "KNGROUP"))
                for rule in groups[.company] ?? [] where rule.type != "DOMAIN-SUFFIX" || rule.value != "kn.work" { add(rule) }
            case .mesh:
                add(PolicyRule(type: "TAILSCALE", value: "", target: "TAILSCALE"))
            case .final:
                let fallback = groups[.final]?.first?.target ?? snapshot.groups.first {
                    ["OTHERS", "⚓ OTHERS", "⚓️ OTHERS"].contains($0.name.uppercased())
                }?.name ?? "REJECT"
                add(PolicyRule(type: "FINAL", value: "", target: fallback))
            default:
                for rule in groups[row.kind] ?? [] { add(rule) }
            }
        }
        guard rules.count <= 250_000 else { throw Failure.tooLarge }
        return rules
    }
}
