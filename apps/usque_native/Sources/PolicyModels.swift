import Foundation

struct ProxyNode: Codable, Equatable, Identifiable {
    var name, type, host: String
    var port: Int
    var username = ""
    var password = ""
    var options: [String: String] = [:]
    var id: String { name }
}

struct PolicyGroup: Codable, Equatable, Identifiable {
    var name, type: String
    var options: [String]
    var selected: String
    var isClaude: Bool { name.localizedCaseInsensitiveContains("claude") }
    var id: String { name }
}

struct PolicyRule: Codable, Equatable {
    var type, value, target: String
    var bucket: String? = nil
}

// These overrides affect only the local policy listener. Keep the mandatory
// company rules and any enabled private mesh route ahead of the new default.
enum PolicyOutbound: CaseIterable {
    case rules, warp, direct

    func project(_ rules: [PolicyRule]) -> [PolicyRule] {
        guard self != .rules else { return rules }
        var locked = rules.filter { $0.target == "KNGROUP" || $0.type == "TAILSCALE" }
        locked.append(PolicyRule(type: "FINAL", value: "", target: self == .warp ? "WARP" : "DIRECT", bucket: "final"))
        return locked
    }
}

struct PolicySnapshot: Codable, Equatable {
    var groups: [PolicyGroup]
    var rules: [PolicyRule]
    var skipped: Int
}

struct NodeFeed: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var url: URL?
    var nodes: [ProxyNode]
    var daily: Bool
    var updated = Date()
}

struct PolicyLibrary: Codable, Equatable {
    var feeds: [NodeFeed] = []
    var snapshot = PolicySnapshot(groups: [], rules: [], skipped: 0)
    var imported: Date?
    var priorityRows: [PriorityRow]?
    var chains: [ProxyChain]?

    // Surge refers to nodes by exact name. Do not silently change the selected
    // egress when two providers publish a node with the same name.
    var nodes: [ProxyNode] {
        var seen = Set<String>()
        return feeds.flatMap(\.nodes).filter { seen.insert($0.name).inserted }
    }

    func save(to file: URL) throws {
        let folder = file.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let temp = folder.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: temp) }
        try JSONEncoder().encode(self).write(to: temp, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        guard rename(temp.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

struct PolicyPorts: Equatable {
    var socks = 0
    var http = 0
}

struct PolicyConfig: Encodable {
    let rules: [PolicyRule]
    let routes: [String: [String]]
    let nodes: [ProxyNode]
    let warpSocks, warpHTTP: Int
    var chains: [String: CompiledChain] = [:]
}

enum ChainEntry: String, Codable { case direct, warp, mesh }

struct ProxyChain: Identifiable, Codable, Equatable {
    var id = UUID()
    var name = ""
    var via: ChainEntry = .direct
    var peer = ProxyNode(name: "Tailscale", type: "socks5", host: "", port: 1080)
    var hops: [String] = ["", ""]
    var target: String { "chain:" + id.uuidString }

    // Keep each hop separate. A missing hop invalidates the whole chain, never
    // shorten a route after an automatic subscription refresh.
    func compile(routes: [String:[String]], nodes: Set<String>) -> CompiledChain? {
        let bounds = via == .direct ? 2...4 : via == .mesh ? 0...3 : 1...4
        guard bounds.contains(hops.count), Set(hops).count == hops.count else { return nil }
        if via == .mesh {
            guard ["socks5","http"].contains(peer.type), (1...65535).contains(peer.port),
                  !peer.host.isEmpty, peer.host.utf8.count <= 255, !peer.name.isEmpty,
                  !peer.host.contains(where: { $0.isWhitespace || "/@?#".contains($0) }),
                  peer.options.isEmpty else { return nil }
        }
        var resolved = [[String]]()
        var fixed = Set<String>()
        for hop in hops {
            guard let choices = routes[hop], !choices.isEmpty, choices.allSatisfy(nodes.contains),
                  choices.count > 1 || fixed.insert(choices[0]).inserted else { return nil }
            resolved.append(choices)
        }
        var entry = peer
        entry.name = peer.host + ":" + String(peer.port)
        return CompiledChain(via: via, peer: via == .mesh ? entry : nil, hops: resolved)
    }
}

struct CompiledChain: Encodable, Equatable {
    let via: ChainEntry
    let peer: ProxyNode?
    let hops: [[String]]
}
