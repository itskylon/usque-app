import SwiftUI

struct ActiveCounts: Equatable {
    let connections, apps, domains, policies: Int

    init(_ rows: [RequestRow]) {
        let active = rows.filter(\.active)
        connections = active.count
        apps = Set(active.map(\.app)).subtracting([""]).count
        domains = Set(active.map(\.host)).subtracting([""]).count
        policies = Set(active.map { $0.group.isEmpty ? $0.exit : $0.group }).subtracting([""]).count
    }
}

struct OverviewActivity<Network: View, Sites: View>: View {
    @Environment(\.dashboardWidth) private var width
    @Environment(\.windowTier) private var tier
    @ObservedObject var store: Store
    @ObservedObject var monitor: NetworkMonitor
    @ViewBuilder let network: () -> Network
    @ViewBuilder let sites: () -> Sites
    @State private var stale = false
    @State private var counts: ActiveCounts?
    @State private var ranks: [RequestRank] = []
    @State private var ranking = "domain"

    var body: some View {
        let spacious = width >= 1280
        VStack(spacing: 14) {
            tier.cards {
                VStack(spacing: 14) {
                    activeCard.frame(height: 146)
                    network()
                }
                sites().frame(height: 360)
                if spacious {
                    VStack(spacing: 10) {
                        TrafficHistoryCard(store: store, overview: true).frame(height: 139)
                        Divider()
                        rankingHeader
                        rankingList
                    }.modifier(OverviewSurface()).frame(height: 360)
                }
            }
            if !spacious {
                tier.cards {
                    TrafficHistoryCard(store: store, overview: true).modifier(OverviewSurface()).frame(height: 200)
                    VStack(spacing: 10) {
                        rankingHeader
                        rankingList
                    }.modifier(OverviewSurface()).frame(height: 200)
                }
            }
        }
        .onChange(of: ranking) { _ in
            if counts != nil { updateSummary() }
        }
        #if UI_CHECK
        .onAppear { updateSummary() }
        #else
        .task(id: monitor.visible) {
            guard monitor.visible else { return }
            while !Task.isCancelled {
                do {
                    try await store.requests.refresh()
                    try Task.checkCancellation()
                    updateSummary()
                    stale = false
                } catch {
                    guard !Task.isCancelled else { return }
                    stale = true
                    counts = nil
                    ranks = []
                }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        #endif
    }

    private func updateSummary() {
        let rows = store.requests.rows
        counts = ActiveCounts(rows)
        ranks = Array(RequestRow.ranking(rows, by: ranking).prefix(4))
    }

    private var activeCard: some View {
        Button {
            store.requests.openActiveOnAppear = true
            store.section = .requests
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L("活动连接")).font(.system(size: 14, weight: .semibold))
                    Spacer()
                    if stale { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
                Text(counts.map { String($0.connections) } ?? "—")
                    .font(.system(size: 30, weight: .semibold)).monospacedDigit()
                Spacer(minLength: 4)
                HStack(spacing: 12) {
                    OverviewMetric(title: L("来源应用"), value: counts.map { String($0.apps) } ?? "—")
                    Divider().frame(height: 34)
                    OverviewMetric(title: L("域名或 IP"), value: counts.map { String($0.domains) } ?? "—")
                    Divider().frame(height: 34)
                    OverviewMetric(title: L("策略"), value: counts.map { String($0.policies) } ?? "—")
                }
            }.modifier(OverviewSurface()).contentShape(Rectangle())
        }.buttonStyle(.plain).help(L(stale ? "无法刷新请求记录" : "仅显示经过 Usque 的连接"))
    }

    private var rankingHeader: some View {
        HStack {
            Text(L("最近请求")).font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 2)
            Picker(L("流量排行"), selection: $ranking) {
                Text(L("来源应用")).tag("app")
                Text(L("域名")).tag("domain")
                Text(L("策略")).tag("policy")
            }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(maxWidth: 195, alignment: .trailing)
        }.help(L("仅显示经过 Usque 的连接"))
    }

    private func rankTitle(_ name: String) -> String {
        guard !name.isEmpty else { return L("未知") }
        guard ranking == "policy", let policy = store.policies.priorities.first(where: { $0.id == name }) else { return name }
        return policy.kind == .user ? policy.name : L(policy.name)
    }

    @ViewBuilder private var rankingList: some View {
        if let first = ranks.first {
            let peak = Double(max(1, first.up + first.down))
            VStack(spacing: 7) {
                ForEach(ranks) { item in
                    let total = Double(item.up + item.down)
                    let title = rankTitle(item.name)
                    VStack(spacing: 4) {
                        HStack {
                            Text(verbatim: title).lineLimit(1).truncationMode(.middle).help(title)
                            Spacer(minLength: 6)
                            Text(TrafficSize(total).label).monospacedDigit().fixedSize()
                        }.font(.system(size: 12, weight: .medium))
                        GeometryReader { g in
                            Capsule().fill(.primary.opacity(0.08))
                            Capsule().fill(Color.blue.opacity(0.68)).frame(width: g.size.width * total / peak)
                        }.frame(height: 3).accessibilityHidden(true)
                    }.accessibilityElement(children: .combine)
                }
            }.frame(maxHeight: .infinity, alignment: .top)
        } else {
            Text(L(stale ? "无法刷新请求记录" : counts == nil ? "正在更新…" : "无记录"))
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
