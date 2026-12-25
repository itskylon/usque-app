import AppKit
import SwiftUI

private enum RequestTab: String, CaseIterable {
    case all = "请求", active = "活动连接", ranks = "流量排行", dns = "DNS"
}

private enum RequestFilter: String, CaseIterable {
    case all = "全部", warp = "WARP", node = "订阅节点", mesh = "Tailscale", direct = "直连", failed = "失败"

    var color: Color {
        switch self {
        case .all: return .secondary
        case .direct: return OutletTint.direct
        case .warp: return OutletTint.warp
        case .node: return OutletTint.node
        case .mesh: return OutletTint.mesh
        case .failed: return OutletTint.failed
        }
    }
}

private extension RequestRow {
    var outlet: RequestFilter {
        switch exit {
        case "WARP", "KNGROUP": return .warp
        case "DIRECT": return .direct
        case "TAILSCALE", "Tailscale": return .mesh
        case "REJECT": return .failed
        case "": return .all
        default: return .node
        }
    }

    var outletTitle: String {
        switch exit {
        case "DIRECT": return L("直连")
        case "REJECT": return L("已阻断")
        case "TAILSCALE": return "Tailscale"
        default: return exit.orDash
        }
    }

    var dnsTitle: String {
        switch dns.uppercased() {
        case "LITERAL": return L("IP 地址")
        case "SYSTEM": return L("系统 DNS")
        case "POLICY DNS": return L("策略 DNS")
        case "DIRECT DNS": return L("直连 DNS")
        case "PROXY": return L("远端解析")
        case "TAILSCALE": return "Tailscale"
        default: return dns.orDash
        }
    }

    var stateTitle: String {
        switch state {
        case "active": return L("已连接")
        case "connecting": return L("连接中")
        case "closed": return L("连接已关闭")
        case "cancelled": return L("已取消")
        case "failed": return L("失败")
        default: return L("未知")
        }
    }

    var errorTitle: String {
        switch error {
        case "invalid HTTP request": return L("HTTP 请求无效")
        case "HTTP handshake failed", "handshake_failed": return L("HTTP 握手失败")
        case "HTTP exchange failed": return L("HTTP 传输失败")
        case "route unavailable or blocked": return L("线路不可用或已阻断")
        case "connection timed out": return L("连接超时")
        case "connection refused", "connection_refused": return L("连接被拒绝")
        case "connection failed", "connect", "dial_failed": return L("连接失败")
        case "transfer": return L("传输失败")
        case "routing_rejected": return L("已阻断")
        case "invalid_port": return L("端口无效")
        case "udp_unavailable": return L("UDP 不可用")
        case "budget_exhausted": return L("已达连接上限")
        case "host_unreachable": return L("主机不可达")
        case "network_unreachable": return L("网络不可达")
        case "pool_busy": return L("连接池繁忙")
        default: return error
        }
    }

    var appTitle: String { app.isEmpty ? L("未知") : app }
    var address: String {
        guard !host.isEmpty, port > 0 else { return host.orDash }
        return (host.contains(":") ? "[\(host)]" : host) + ":\(port)"
    }
    var duration: String { ms.map { "\($0) ms" } ?? "—" }
    var clock: String {
        Date(timeIntervalSince1970: Double(started) / 1000)
            .formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
    }

    var canCreateRule: Bool {
        !host.isEmpty && !host.contains(":") && host.contains(".") &&
            host.contains(where: { $0.isLetter }) &&
            host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }
    }
}

private extension View {
    func requestCard() -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return background(Color(nsColor: .controlBackgroundColor), in: shape)
            .clipShape(shape).overlay(shape.stroke(.primary.opacity(0.1)))
    }
}

struct RequestsPage: View {
    @ObservedObject var store: Store
    let width: CGFloat

    var body: some View {
        RequestDashboard(monitor: store.requests, center: store.policies, width: width)
            .padding(.horizontal, width < 800 ? 12 : 18).padding(.bottom, 16)
            .frame(maxWidth: 1600)
            .frame(maxWidth: .infinity)
    }
}

private struct RequestDashboard: View {
    @ObservedObject var monitor: RequestMonitor
    @ObservedObject var center: PolicyCenter
    let width: CGFloat
    @State private var tab = RequestTab.all
    @State private var filter = RequestFilter.all
    @State private var search = ""
    @State private var selected: String?
    @State private var drawer = false
    @State private var paused: [RequestRow]?
    @State private var ranking = "policy"
    @State private var draft: PriorityRow?
    @State private var clearing = false
    @State private var busy = false
    @State private var failed = false
    @State private var stale = false
    @State private var speed: (down: Double, up: Double)?
    @State private var now = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var compact: Bool { width < 800 }
    private var wide: Bool { width >= 1100 }
    private var rows: [RequestRow] { paused ?? monitor.rows }

    private func group(_ row: RequestRow) -> String {
        guard let item = center.priorities.first(where: { $0.id == row.group }) else { return row.group.orDash }
        return item.kind == .user ? item.name : L(item.name)
    }

    private var matches: [RequestRow] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows.filter { row in
            if tab == .active && !row.active { return false }
            if tab == .dns && row.dns.isEmpty { return false }
            if filter == .failed {
                guard row.state == "failed" || row.exit == "REJECT" else { return false }
            } else if filter != .all && row.outlet != filter { return false }
            return term.isEmpty || [row.address, row.appTitle, row.rule, group(row), row.outletTitle, row.dnsTitle, String(row.entry)]
                .contains { $0.localizedCaseInsensitiveContains(term) }
        }
    }

    var body: some View {
        let visible = matches
        let chosen = visible.first(where: { $0.id == selected }) ?? (wide ? visible.first : nil)
        VStack(spacing: 11) {
            toolbar
            if stale {
                Label(L("无法刷新请求记录"), systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            summary
            filters
            if tab == .ranks {
                rankingList(visible)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    requestList(visible, chosen?.id)
                    if wide, let chosen { inspector(chosen).frame(width: width >= 1220 ? 286 : 258) }
                }
                .overlay(alignment: .trailing) {
                    if !wide, !compact, drawer, let chosen {
                        inspector(chosen)
                            .padding(10)
                            .frame(width: 304)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                            .shadow(color: .black.opacity(0.21), radius: 14, x: -4, y: 2)
                            .transition(.move(edge: .trailing))
                    }
                }
                .clipped()
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: drawer)
            }
        }
        .allowsHitTesting(!compact || !drawer || chosen == nil)
        .accessibilityHidden(compact && drawer && chosen != nil)
        .overlay {
            if compact, drawer, let chosen, tab != .ranks {
                inspector(chosen).background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .onChange(of: tab) { _ in drawer = false }
        .onChange(of: width) { value in if value >= 1100 { drawer = false } }
        .onAppear {
            if monitor.openActiveOnAppear {
                tab = .active
                monitor.openActiveOnAppear = false
            }
            #if UI_CHECK
            if !rows.isEmpty { speed = (4_404_019, 317_440) }
            if width >= 800 && !wide { selected = visible.first?.id; drawer = true }
            #endif
        }
        .task(id: paused != nil) {
            #if !UI_CHECK
            guard paused == nil else { return }
            await poll()
            #endif
        }
        .sheet(item: $draft) { PriorityEditor(center: center, draft: $0) }
        .alert(L("清空请求记录？"), isPresented: $clearing) {
            Button(L("取消"), role: .cancel) {}
            Button(L("清空"), role: .destructive) {
                perform {
                    try await monitor.clear()
                    selected = nil
                    drawer = false
                    if paused != nil { paused = monitor.rows }
                }
            }
        } message: { Text(L("不会断开活动连接。")) }
        .alert(L("请求操作失败，请刷新后重试。"), isPresented: $failed) { Button(L("关闭")) {} }
    }

    // Compare cumulative counters by ID, excluding evicted rows and resets.
    // Only keep the previous counters here, never another history of requests.
    private func poll() async {
        var last = [String: (down: Int, up: Int)]()
        var previous: Date?
        while !Task.isCancelled {
            if !busy {
                do {
                    try await monitor.refresh()
                    try Task.checkCancellation()
                    stale = false
                    now = Date()
                    if let previous {
                        let elapsed = now.timeIntervalSince(previous)
                        var down = 0, up = 0
                        for row in monitor.rows {
                            let base = last[row.id]
                            guard base != nil || Double(row.started) >= previous.timeIntervalSince1970 * 1000 else { continue }
                            down += max(0, row.down - (base?.down ?? 0))
                            up += max(0, row.up - (base?.up ?? 0))
                        }
                        speed = elapsed > 0 ? (Double(down) / elapsed, Double(up) / elapsed) : nil
                    }
                    previous = now
                    last = Dictionary(uniqueKeysWithValues: monitor.rows.map { ($0.id, ($0.down, $0.up)) })
                } catch {
                    if Task.isCancelled { return }
                    stale = true
                    speed = nil
                    previous = nil
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await operation() }
            catch { failed = true }
        }
    }

    private var tabs: some View {
        Picker("", selection: $tab) {
            ForEach(RequestTab.allCases, id: \.self) { Text(L($0.rawValue)).tag($0) }
        }.labelsHidden().pickerStyle(.segmented).fixedSize()
    }

    private var controls: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(L("搜索域名、应用、规则"), text: $search).textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).help(L("清空搜索"))
                }
            }.padding(.horizontal, 9).frame(minWidth: 164, maxWidth: 290, minHeight: 26)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
            Button {
                if paused == nil { paused = monitor.rows }
                else { speed = nil; paused = nil }
            } label: {
                Label(paused == nil ? L("暂停") : L("继续"), systemImage: paused == nil ? "pause.fill" : "play.fill")
            }.fixedSize().disabled(busy)
            Button(L("清空")) { clearing = true }.disabled(busy || rows.isEmpty).fixedSize()
        }
    }

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { tabs; Spacer(minLength: 0); controls }
            VStack(alignment: .leading, spacing: 8) { tabs; controls }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var summary: some View {
        let cutoff = Int(now.addingTimeInterval(-300).timeIntervalSince1970 * 1000)
        let failures = rows.filter { $0.started >= cutoff && $0.state == "failed" }.count
        let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: compact ? 2 : 4)
        return LazyVGrid(columns: columns, spacing: 8) {
            metric(L("下载"), speed.map { byteRate($0.down, compact: true) } ?? "—", "arrow.down", .cyan)
            metric(L("上传"), speed.map { byteRate($0.up, compact: true) } ?? "—", "arrow.up", .purple)
            metric(L("活动连接"), String(rows.filter(\.active).count), "bolt.horizontal", .blue)
            metric(L("失败，近 5 分钟"), String(failures), "exclamationmark.triangle", failures > 0 ? .orange : .secondary)
        }
    }

    private func metric(_ title: String, _ value: String, _ icon: String, _ color: Color) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout).foregroundStyle(.secondary)
                Text(value).font(.system(size: compact ? 17 : 21, weight: .semibold)).monospacedDigit()
            }
            Spacer(minLength: 2)
            Image(systemName: icon).foregroundStyle(color).font(.title3)
        }.lineLimit(1).minimumScaleFactor(0.75)
            .padding(.horizontal, 13).padding(.vertical, compact ? 7 : 11).requestCard()
    }

    private var filters: some View {
        HStack {
            ViewThatFits(in: .horizontal) {
                exits.pickerStyle(.segmented).fixedSize()
                exits.pickerStyle(.menu).fixedSize()
            }
            Spacer(minLength: 4)
            Text(L("仅显示经过 Usque 的连接")).font(.callout).foregroundStyle(.secondary).fixedSize()
        }
    }

    private var exits: some View {
        Picker(L("出口"), selection: $filter) {
            ForEach(RequestFilter.allCases, id: \.self) { Text(L($0.rawValue)).tag($0) }
        }.labelsHidden()
    }

    private func inspector(_ row: RequestRow) -> some View {
        RequestInspector(row: row, group: group(row), wide: wide, compact: compact,
                         canAdd: row.canCreateRule && !center.busy,
                         canClose: row.active && !busy && paused == nil && !stale,
                         dismiss: { drawer = false },
                         addRule: {
                             let options = center.outletOptions
                             let target = [row.group, row.exit].first(where: options.contains) ?? "KNGROUP"
                             draft = .user(name: String(row.host.prefix(64)), target: target, entries: "DOMAIN," + row.host)
                         },
                         disconnect: { perform { try await monitor.close(row.id) } })
            .id(row.id)
    }

    private func requestList(_ visible: [RequestRow], _ id: String?) -> some View {
        GeometryReader { geometry in
            table(visible, id, geometry.size.width)
        }.requestCard()
    }

    private func table(_ visible: [RequestRow], _ id: String?, _ available: CGFloat) -> some View {
        VStack(spacing: 0) {
            columns(nil, available).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                .frame(height: 32).background(Color.primary.opacity(0.035))
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visible) { row in
                        Button {
                            selected = row.id
                            drawer = !wide
                        } label: {
                            columns(row, available)
                                .font(.system(size: 12)).monospacedDigit()
                                // Keep scroll offsets stable when switching to two lines.
                                .frame(height: 40)
                                .contentShape(Rectangle())
                                .background(id == row.id ? Color.accentColor.opacity(0.18) : Color.clear)
                                .overlay(alignment: .bottom) { Color.primary.opacity(0.12).frame(height: 0.5) }
                        }.buttonStyle(.plain)
                    }
                }
            }.overlay { if visible.isEmpty { Text(L("暂无数据")).foregroundStyle(.secondary) } }
        }
    }

    private func columns(_ row: RequestRow?, _ available: CGFloat) -> some View {
        HStack(spacing: available < 695 ? 6 : 8) {
            if !compact {
                Text(row?.clock ?? L("时间")).frame(width: 57, alignment: .leading)
                cell(row?.appTitle ?? L("来源应用")).frame(width: min(100, available * 0.105), alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 2) {
                cell(row?.address ?? L("目标"))
                if compact, let row {
                    cell([row.appTitle, group(row), row.clock].joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.frame(minWidth: 86, maxWidth: .infinity, alignment: .leading)
            if !compact {
                cell(row.map { tab == .dns ? $0.dnsTitle : group($0) } ?? (tab == .dns ? L("解析") : L("规则组")))
                    .frame(width: min(115, available * 0.13), alignment: .leading)
            }
            HStack(spacing: 5) {
                if let row {
                    Circle().fill(row.state == "failed" ? OutletTint.failed : row.outlet.color).frame(width: 8, height: 8)
                    cell(compact && tab == .dns ? row.dnsTitle : row.outletTitle)
                } else { Text(tab == .dns && compact ? L("解析") : L("出口")) }
            }.frame(width: compact ? 133 : min(140, available * 0.15), alignment: .leading)
            Text(row.map { TrafficSize(Double($0.down + $0.up)).label } ?? L("流量"))
                .frame(width: 75, alignment: .trailing)
            if !compact { Text(row?.duration ?? L("建连")).frame(width: 61, alignment: .trailing) }
        }.lineLimit(1).minimumScaleFactor(0.85).padding(.horizontal, 10)
    }

    private func cell(_ value: String) -> some View {
        Text(value).lineLimit(1).truncationMode(.middle).help(value).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rankingList(_ rows: [RequestRow]) -> some View {
        let ranks = RequestRow.ranking(rows, by: ranking)
        let maxBytes = max(1, (ranks.first?.up ?? 0) + (ranks.first?.down ?? 0))
        return VStack(spacing: 0) {
            HStack {
                Picker("", selection: $ranking) {
                    Text(L("策略")).tag("policy")
                    Text(L("来源应用")).tag("app")
                    Text(L("域名")).tag("domain")
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                Text(L("请求")).frame(width: 60, alignment: .trailing)
                Text(L("下载")).frame(width: 94, alignment: .trailing)
                Text(L("上传")).frame(width: 94, alignment: .trailing)
            }.padding(12)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(ranks) { rank in
                        HStack {
                            VStack(alignment: .leading, spacing: 5) {
                                cell(rank.name.isEmpty ? L("未知") : rank.name)
                                ProgressView(value: Double(rank.down + rank.up), total: Double(maxBytes))
                                    .progressViewStyle(.linear)
                            }
                            Text(String(rank.count)).frame(width: 60, alignment: .trailing)
                            Text(TrafficSize(Double(rank.down)).label).frame(width: 94, alignment: .trailing)
                            Text(TrafficSize(Double(rank.up)).label).frame(width: 94, alignment: .trailing)
                        }.monospacedDigit().padding(12)
                        Divider()
                    }
                }
            }.overlay { if ranks.isEmpty { Text(L("暂无数据")).foregroundStyle(.secondary) } }
        }.requestCard()
    }
}

private struct RequestInspector: View {
    let row: RequestRow
    let group: String
    let wide: Bool
    let compact: Bool
    let canAdd: Bool
    let canClose: Bool
    let dismiss: () -> Void
    let addRule: () -> Void
    let disconnect: () -> Void
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if compact {
                    Button(action: dismiss) { Label(L("返回"), systemImage: "chevron.left") }.buttonStyle(.link)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(row.host.orDash).font(.headline).lineLimit(1).truncationMode(.middle).help(row.host)
                        Spacer(minLength: 0)
                        if !wide && !compact {
                            Button(action: dismiss) { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(.secondary).help(L("关闭"))
                        }
                    }
                    HStack {
                        Text(row.appTitle).foregroundStyle(.secondary).lineLimit(1).help(row.appTitle)
                        Text(row.stateTitle).foregroundStyle(row.state == "failed" ? OutletTint.failed : Color.secondary)
                    }.font(.callout)
                    Divider()
                    field(L("时间"), row.clock)
                    field(L("命中规则"), row.rule.orDash)
                    field(L("规则组"), group)
                    field(L("出口"), row.outletTitle)
                    field(L("解析"), row.dnsTitle)
                    field(L("建连"), row.duration)
                    field(L("下载"), TrafficSize(Double(row.down)).label)
                    field(L("上传"), TrafficSize(Double(row.up)).label)
                    if !row.error.isEmpty {
                        Text(row.errorTitle).font(.callout).foregroundStyle(OutletTint.failed)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }.padding(12).requestCard()
                VStack(alignment: .leading, spacing: 7) {
                    Text(L("实际链路")).foregroundStyle(.secondary)
                    hop(L("本机") + " · " + L("入口") + " " + (row.entry == 0 ? "—" : String(row.entry)), .secondary)
                    ForEach(Array(row.chain.components(separatedBy: " → ").enumerated()), id: \.offset) { _, path in
                        hop(path.orDash, OutletTint.color(for: path == "Tailscale" ? "TAILSCALE" : path))
                    }
                    hop(row.address, row.state == "failed" ? OutletTint.failed : .secondary)
                }.padding(12).requestCard()
                VStack(alignment: .leading, spacing: 7) {
                    Text(L("操作")).foregroundStyle(.secondary)
                    action(L("断开此连接"), "xmark.circle", disconnect).disabled(!canClose)
                    action(L("为此域名新建规则"), "plus.circle", addRule).disabled(!canAdd)
                    action(copied ? L("已复制") : L("复制脱敏信息"), copied ? "checkmark" : "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(row.redacted, forType: .string)
                    }
                }.padding(12).requestCard()
            }.font(.callout).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func field(_ name: String, _ value: String) -> some View {
        HStack(spacing: 7) {
            Text(name).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 0)
            Text(value).lineLimit(1).truncationMode(.middle).help(value).textSelection(.enabled)
        }
    }

    private func hop(_ name: String, _ color: Color) -> some View {
        HStack {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(name).lineLimit(1).truncationMode(.middle).help(name)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func action(_ title: String, _ icon: String, _ handler: @escaping () -> Void) -> some View {
        Button(action: handler) {
            Label(title, systemImage: icon).frame(maxWidth: .infinity, alignment: .leading)
        }.buttonStyle(.bordered)
    }
}
