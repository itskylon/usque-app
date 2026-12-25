import Foundation

enum EndpointTier: String, CaseIterable, Decodable, Sendable {
    case free, plus, zeroTrust = "zero_trust"
}

enum EndpointRefresh: String, CaseIterable, Decodable, Sendable {
    case off, daily, weekly
}

struct WarpEndpoint: Identifiable, Hashable, Sendable {
    let id: String
    let host: String
    let port: Int?
    let note: String
    let pinned: Bool
}

extension WarpEndpoint: Decodable {
    private enum CodingKeys: String, CodingKey { case id, host, port, note, pinned }
    private struct Host: Decodable { let value: String }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        host = try fields.decode(Host.self, forKey: .host).value
        port = try fields.decodeIfPresent(UInt16.self, forKey: .port).map(Int.init)
        note = try fields.decodeIfPresent(String.self, forKey: .note) ?? ""
        pinned = try fields.decode(Bool.self, forKey: .pinned)
    }
}

struct EndpointSource: Identifiable, Hashable, Decodable, Sendable {
    let id: String
    let revision: String
    let name: String
    let url: String
    let accountTier: EndpointTier
    let autoRefresh: EndpointRefresh
    let lastRefreshed: Date?
    let lastRefreshError: String?
    let skippedLineCount: Int
    let endpoints: [WarpEndpoint]
    let selectedEndpointID: String?
    let retainedMissingEndpoint: WarpEndpoint?

    private enum CodingKeys: String, CodingKey {
        case id, revision, name, url, endpoints
        case accountTier = "account_tier"
        case autoRefresh = "auto_refresh"
        case lastRefreshed = "last_refreshed_at_unix_ms"
        case lastRefreshError = "last_refresh_error"
        case skippedLineCount = "skipped_line_count"
        case selectedEndpointID = "selected_endpoint_id"
        case retainedMissingEndpoint = "retained_missing_endpoint"
    }
}

enum EndpointCommand: Sendable {
    case list
    case add(name: String, url: String, tier: EndpointTier, refresh: EndpointRefresh)
    case update(EndpointSource, name: String, url: String, tier: EndpointTier, refresh: EndpointRefresh)
    case delete(EndpointSource)
    case refresh(EndpointSource)
    case pin(EndpointSource, WarpEndpoint, Bool)
    case select(EndpointSource, WarpEndpoint, acknowledged: Bool)
    case deactivate

    fileprivate func fields() throws -> [String: Any] {
        switch self {
        case .list:
            return ["action": "list"]
        case let .add(name, url, tier, refresh):
            return ["action": "add", "name": name, "url": url,
                    "account_tier": tier.rawValue, "auto_refresh": refresh.rawValue]
        case let .update(source, name, url, tier, refresh):
            return ["action": "update", "id": source.id, "expected_revision": source.revision,
                    "name": name, "url": url, "account_tier": tier.rawValue, "auto_refresh": refresh.rawValue]
        case let .delete(source):
            return ["action": "delete", "id": source.id, "expected_revision": source.revision]
        case let .refresh(source):
            return ["action": "refresh", "id": source.id]
        case let .pin(source, endpoint, pinned):
            return ["action": "set_pinned", "subscription_id": source.id, "endpoint_id": endpoint.id,
                    "pinned": pinned]
        case let .select(source, endpoint, acknowledged):
            guard source.accountTier != .zeroTrust || acknowledged else {
                throw EngineError.rejected("SUBSCRIPTION_ZT_RISK_REQUIRED")
            }
            return ["action": "select_endpoint", "subscription_id": source.id, "endpoint_id": endpoint.id,
                    "operation_id": UUID().uuidString, "zero_trust_risk_acknowledged": acknowledged]
        case .deactivate:
            return ["action": "deactivate", "operation_id": UUID().uuidString]
        }
    }
}

struct EndpointCatalog: Sendable {
    var subscriptions: [EndpointSource] = []
    var activeAccountID: String?
    var activeAccountTier: EndpointTier?
    var activeSubscriptionID: String?
    var activeEndpointID: String?
    var refreshingIDs: [String] = []
    var applyStatus: String?

    private struct Page: Decodable {
        let catalogRevision: String
        let subscriptions: [EndpointSource]
        let nextOffset: Int?
        // Only the initial response includes account and operation state.
        let activeAccountID: String?
        let activeAccountTier: EndpointTier?
        let activeSubscriptionID: String?
        let activeEndpointID: String?
        let refreshingIDs: [String]?
        let applyStatus: String?

        enum CodingKeys: String, CodingKey {
            case subscriptions
            case catalogRevision = "catalog_revision"
            case nextOffset = "next_offset"
            case activeAccountID = "active_account_id"
            case activeAccountTier = "active_account_tier"
            case activeSubscriptionID = "active_subscription_id"
            case activeEndpointID = "active_endpoint_id"
            case refreshingIDs = "refreshing_subscription_ids"
            case applyStatus = "apply_status"
        }
    }

    static func run(_ command: EndpointCommand, on engine: Engine) async throws -> EndpointCatalog {
        try await run(command) { request in
            try await engine.call(54, request)
        }
    }

    static func run(_ command: EndpointCommand, send: (Wire) async throws -> Wire) async throws -> EndpointCatalog {
        func fetch(_ fields: [String: Any]) async throws -> Page {
            let data = try JSONSerialization.data(withJSONObject: fields)
            let response = try await send(Wire().setting(1, String(decoding: data, as: UTF8.self)))
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            guard let json = response.message(30)?.string(1),
                  let page = try? decoder.decode(Page.self, from: Data(json.utf8))
            else { throw EngineError.invalidResponse }
            return page
        }

        let first = try await fetch(command.fields())
        var sources = first.subscriptions
        var next = first.nextOffset
        // The engine pages even mutation results. Never replay a write to recover a stale page.
        while let offset = next {
            guard offset > 0, offset < 32, offset == sources.count else { throw EngineError.invalidResponse }
            let page = try await fetch(["action": "list_page", "catalog_revision": first.catalogRevision,
                                        "offset": offset])
            guard page.catalogRevision == first.catalogRevision else {
                throw EngineError.rejected("SUBSCRIPTION_STALE_REVISION")
            }
            guard !page.subscriptions.isEmpty else { throw EngineError.invalidResponse }
            sources += page.subscriptions
            next = page.nextOffset
        }
        guard sources.count <= 32, Set(sources.map(\.id)).count == sources.count,
              sources.allSatisfy({ $0.endpoints.count <= 512 }) else { throw EngineError.invalidResponse }
        return EndpointCatalog(subscriptions: sources, activeAccountID: first.activeAccountID,
                               activeAccountTier: first.activeAccountTier, activeSubscriptionID: first.activeSubscriptionID,
                               activeEndpointID: first.activeEndpointID, refreshingIDs: first.refreshingIDs ?? [],
                               applyStatus: first.applyStatus)
    }
}
