import Foundation
import Combine

struct RequestRank: Identifiable, Codable {
    let name: String
    var id: String { name }
    var up = 0, down = 0, count = 0
}

struct RequestRow: Identifiable, Codable, Hashable {
    let id: String
    let started, entry, peer, bridge: Int
    let app, host: String
    let port: Int
    let rule, group, exit, chain: String
    var dns: String
    let up, down: Int
    let ms: Int?
    let state, error: String
    var active: Bool { state == "connecting" || state == "active" }

    // Allowlist diagnostics. Rules, chains and node names can also identify a host.
    var redacted: String {
        let route = ["DIRECT", "WARP", "KNGROUP", "REJECT", "TAILSCALE"].contains(exit) ? exit : "proxy"
        return "Usque · \(entry) → \(route) · \(state) · \(ms.map { "\($0) ms" } ?? "—") · ↑\(up) B ↓\(down) B"
    }

    static func ranking(_ rows: [Self], by key: String) -> [RequestRank] {
        var totals = [String: RequestRank]()
        for row in rows {
            let name: String
            switch key {
            case "app": name = row.app
            case "domain": name = row.host
            default: name = row.group.isEmpty ? row.exit : row.group
            }
            totals[name, default: RequestRank(name: name)].up += row.up
            totals[name]?.down += row.down
            totals[name]?.count += 1
        }
        return totals.values.sorted {
            let a = $0.up + $0.down, b = $1.up + $1.down
            return a == b ? $0.name < $1.name : a > b
        }
    }
}

struct RequestJournal {
    private struct Delta: Decodable {
        let cursor: Int
        let rows: [RequestRow]
        let ids: [String]
        let accepted: Bool
    }
    private(set) var cursor = 0
    private(set) var items = [String: RequestRow]()

    // Byte counts are cumulative. Replace by UUID and drop evicted rows.
    mutating func merge(_ data: Data) throws -> Bool {
        let delta = try JSONDecoder().decode(Delta.self, from: data)
        let retained = Set(delta.ids)
        items = items.filter { retained.contains($0.key) }
        for row in delta.rows { items[row.id] = row }
        cursor = delta.cursor
        return delta.accepted
    }

    static func combined(engine: Self, policy: Self) -> [RequestRow] {
        // A local WARP hop is the second half of a 1090 request. Its peer
        // port is the policy helper's outbound port, not the app's port.
        let bridges = Dictionary(grouping: policy.items.values.filter { $0.bridge > 0 }, by: \.bridge)
        var merged = policy.items
        for row in engine.items.values {
            if let parent = bridges[row.peer]?.first(where: {
                row.started >= $0.started && row.started - $0.started < 30_000 &&
                ($0.chain.hasPrefix("WARP → ") || ($0.host == row.host && $0.port == row.port))
            }) {
                // For a direct WARP hop the engine knows the resolver. A chain's
                // first hop resolves the relay, not the final target.
                if parent.exit == "WARP", !row.dns.isEmpty { merged[parent.id]?.dns = row.dns }
            } else {
                merged[row.id] = row
            }
        }
        let all = merged.values
        return Array(all.sorted {
            $0.started == $1.started ? $0.id < $1.id : $0.started > $1.started
        }.prefix(2000))
    }
}

@MainActor final class RequestMonitor: ObservableObject {
    private weak var store: Store?
    @Published private(set) var rows = [RequestRow]()
    private weak var engine: Engine?
    private var generation = -1
    private var warp = RequestJournal(), policy = RequestJournal()
    private var pending: Task<Void, Error>?
    var openActiveOnAppear = false
    init(store: Store) { self.store = store }

    #if UI_CHECK
    private var preview = false
    func fixture(_ values: [RequestRow]) { preview = true; rows = values }
    #endif

    func refresh() async throws {
        if let pending { return try await pending.value }
        try await perform()
    }

    func clear() async throws { try await perform(clear: true) }
    func close(_ id: String) async throws {
        guard UUID(uuidString: id) != nil else { throw EngineError.invalidResponse }
        try await perform(close: id)
    }

    private func perform(close: String = "", clear: Bool = false) async throws {
        #if UI_CHECK
        if preview { return }
        #endif
        let previous = pending
        let task = Task { @MainActor in
            _ = await previous?.result
            try await self.update(close: close, clear: clear)
        }
        pending = task
        defer { if pending == task { pending = nil } }
        try await task.value
    }

    private func update(close: String, clear: Bool) async throws {
        guard let store else { throw EngineError.unavailable }
        let runtime = store.policies.runtime
        if engine !== store.engine {
            warp = RequestJournal()
            engine = store.engine
        }
        if generation != runtime.generation || !store.policies.active {
            policy = RequestJournal()
            generation = runtime.generation
        }
        var failure: Error?
        var accepted = close.isEmpty
        if let engine {
            do {
                let id = warp.items[close] == nil ? "" : close
                let query = Wire().setting(1, warp.cursor).setting(2, id).setting(3, clear ? 1 : 0)
                guard let body = try await engine.call(57, query).message(33) else { throw EngineError.invalidResponse }
                if try warp.merge(Data(body.string(1).utf8)) { accepted = true }
            } catch { failure = error }
        }
        if store.policies.active {
            do {
                let id = policy.items[close] == nil ? "" : close
                let data = try await runtime.journal(after: policy.cursor, close: id, clear: clear)
                if try policy.merge(data) { accepted = true }
            } catch { failure = error }
        }
        let current = RequestJournal.combined(engine: warp, policy: policy)
        if rows != current { rows = current }
        if let failure, close.isEmpty || !accepted { throw failure }
        if !accepted { throw EngineError.unavailable }
    }
}
