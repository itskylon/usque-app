import SwiftUI

private struct Schedule: Equatable {
    let visible: Bool
    let interval: Int
    let ports: TunnelPorts
    let sites: [TestSite]
}

struct MonitorCards<Details: View>: View {
    @ObservedObject var store: Store
    @ObservedObject var monitor: NetworkMonitor
    @ViewBuilder let details: () -> Details
    private var session: Session { store.session }
    @State private var editing = false
    @State private var detail: TestSite?
    private var ports: TunnelPorts { TunnelPorts(session) }
    private var schedule: Schedule {
        Schedule(visible: monitor.visible, interval: monitor.interval, ports: ports, sites: monitor.sites)
    }

    var body: some View {
        VStack(spacing: 14) {
            OverviewActivity(store: store, monitor: monitor) {
                NetworkView(monitor: monitor, session: session, account: store.current) {
                    monitor.refresh(ports, websites: false)
                }.frame(height: 200)
            } sites: {
                SiteCard(monitor: monitor, editing: $editing, detail: $detail) {
                    monitor.refresh(ports, network: false)
                }
            }
            details()
        }
        .sheet(isPresented: $editing) { ManageSites(monitor: monitor) }
        .sheet(item: $detail) { site in
            TimingDetails(monitor: monitor, site: site, onPath: session.connected ? { store.showTraffic(site: $0) } : nil)
        }
        #if !UI_CHECK
        .task(id: schedule) {
            monitor.stop()
            guard monitor.visible, monitor.interval > 0 else { return }
            while !Task.isCancelled {
                monitor.refresh(ports)
                do { try await Task.sleep(for: .seconds(monitor.interval)) } catch { return }
            }
        }
        .onDisappear { monitor.stop() }
        #endif
    }
}

private let blue = Color(nsColor: .systemBlue)
private struct CardHeading<Actions: View>: View {
    let title: String
    let badge: String
    @ViewBuilder var actions: () -> Actions
    var body: some View {
        HStack(spacing: 9) {
            Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
            if !badge.isEmpty {
                Text(badge).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 5))
            }
            Spacer(minLength: 0)
            HStack(spacing: 14) { actions() }
                .foregroundStyle(blue).buttonStyle(.plain).font(.system(size: 15, weight: .medium))
        }.frame(height: 21)
    }
}

private struct Refresh: View {
    let active: Bool
    let action: () -> Void
    var body: some View {
        if active {
            ProgressView().controlSize(.small).frame(width: 20).accessibilityLabel(L("正在测试"))
        } else {
            Button(action: action) { Image(systemName: "arrow.clockwise").frame(width: 20) }
                .help(L("刷新")).accessibilityLabel(L("刷新"))
        }
    }
}

extension WebTiming {
    var failure: String? {
        switch error {
        case .timeout: return L("超时")
        case .certificate: return L("证书错误")
        case .unreachable: return L("连接失败")
        case .unavailable: return L("未就绪")
        case nil: return nil
        }
    }
    var tint: Color {
        if error != nil || (status ?? 0) >= 400 { return .red }
        if (ttfbMS ?? 0) > 300 { return .orange }
        return Color(red: 0.18, green: 0.80, blue: 0.41)
    }
}

extension TestSite {
    func route(_ result: SiteResult?, compact: Bool = false) -> String {
        if warp { return "Usque-WARP" }
        if let prediction = result?.prediction {
            if compact { return "≈ " + prediction }
            return L("预计") + " " + (prediction == "DIRECT" ? L("直接连接") : prediction)
        }
        return result?.timing.isProxy == true ? L("系统代理") : L("系统网络")
    }
}

func ms(_ value: Double?) -> String {
    guard let value else { return "—" }
    return (value > 0 && value < 1 ? "<1" : String(Int(value.rounded()))) + " ms"
}

private struct SiteCard: View {
    @ObservedObject var monitor: NetworkMonitor
    @Binding var editing: Bool
    @Binding var detail: TestSite?
    let refresh: () -> Void
    private var step: Int {
        let peak = monitor.sites.compactMap { monitor.history[$0]?.last?.timing.ttfbMS }.max() ?? 0
        return max(1, Int(ceil(peak / 500))) * 100
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CardHeading(title: L("网站访问耗时"), badge: L("首字节")) {
                Button { editing = true } label: { Image(systemName: "plus").frame(width: 20) }
                    .help(L("添加或管理网站")).accessibilityLabel(L("添加或管理网站"))
                Menu {
                    ForEach(NetworkMonitor.Order.allCases, id: \.self) { order in
                        Button { monitor.order = order } label: {
                            let title = L(["按添加顺序", "按耗时升序", "按耗时降序"][order.rawValue])
                            if order == monitor.order { Label(title, systemImage: "checkmark") }
                            else { Text(title) }
                        }
                    }
                } label: { Image(systemName: "arrow.up.arrow.down") }
                    .menuStyle(.borderlessButton).tint(blue).menuIndicator(.hidden).frame(width: 22)
                    .help(L("按耗时排序")).accessibilityLabel(L("按耗时排序"))
                Refresh(active: monitor.measuring, action: refresh)
            }.padding(.bottom, 10)
            if monitor.sites.isEmpty {
                Button(L("添加网站")) { editing = true }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if monitor.sites.count > 5 {
                    ScrollView { rows }
                } else {
                    rows
                    Spacer(minLength: 0)
                }
                GeometryReader { geo in
                    ForEach(0...5, id: \.self) { i in
                        Text(String(i * step)).font(.system(size: 11, weight: .medium)).monospacedDigit()
                            .foregroundStyle(.secondary).position(x: max(4, geo.size.width * CGFloat(i) / 5), y: 10)
                    }
                }.frame(height: 18).padding(.trailing, 80)
            }
        }.modifier(OverviewSurface())
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(monitor.sorted) { site in
                let sample = monitor.history[site]?.last
                Button { detail = site } label: {
                    SiteRow(site: site, result: sample, maximum: step * 5, busy: monitor.measuring)
                }.buttonStyle(.plain)
            }
        }
    }
}

private struct SiteRow: View {
    let site: TestSite
    let result: SiteResult?
    let maximum: Int
    let busy: Bool
    private var timing: WebTiming? { result?.timing }
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(site.title).font(.system(size: 14, weight: .medium)).truncationMode(.middle)
                        .minimumScaleFactor(0.85).layoutPriority(1).help(site.url.absoluteString)
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.turn.up.right").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                    ViewThatFits(in: .horizontal) {
                        Text(site.route(result)).fixedSize()
                        Text(site.route(result, compact: true)).minimumScaleFactor(0.85)
                    }.font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
                        .accessibilityLabel(site.route(result))
                        .help(result?.prediction == nil ? site.route(result) : site.route(result) + " · " + L("按 Surge 规则推算，实际出口可能不同。"))
                }.lineLimit(1)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.primary.opacity(0.105)).frame(height: 3)
                        ForEach(1...4, id: \.self) { j in
                            Rectangle().fill(.primary.opacity(0.19)).frame(width: 1, height: 10)
                                .offset(x: geo.size.width * CGFloat(j) / 5)
                        }
                        if let timing, let value = timing.ttfbMS {
                            let point = geo.size.width * CGFloat(value) / CGFloat(maximum)
                            Capsule().fill(timing.tint.opacity(0.46)).frame(width: point, height: 3)
                            Circle().fill(timing.tint.opacity(0.22)).frame(width: 16, height: 16).offset(x: point - 8)
                            Circle().fill(timing.tint).frame(width: 9, height: 9).offset(x: point - 4.5)
                        }
                    }.frame(height: 14)
                }.frame(height: 14)
            }
            Group {
                if let value = timing?.ttfbMS {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(value > 0 && value < 1 ? "<1" : String(Int(value.rounded()))).font(.system(size: 18, weight: .semibold, design: .rounded)).monospacedDigit()
                        Text("ms").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    }
                } else {
                    Text(timing?.failure ?? (busy ? "…" : "—")).font(.caption)
                        .foregroundColor(timing?.failure == nil ? .secondary : .red)
                }
            }.lineLimit(1).minimumScaleFactor(0.68).frame(width: 68, alignment: .trailing)
        }.frame(height: 54).contentShape(Rectangle())
    }
}

private struct NetworkView: View {
    @ObservedObject var monitor: NetworkMonitor
    let session: Session
    let account: Wire
    let refresh: () -> Void
    private var link: LocalNetwork { monitor.local }
    private func row(_ title: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 2)
            Text(value).fontWeight(.medium).monospacedDigit().truncationMode(.middle)
                .help(value).textSelection(.enabled)
        }.font(.system(size: 12)).lineLimit(1).minimumScaleFactor(0.8)
    }

    var body: some View {
        let dns = SessionDNS(session: session, account: account)
        VStack(alignment: .leading, spacing: 0) {
            CardHeading(title: L("网络环境"), badge: link.ip.map { $0.contains(":") ? "IPv6" : "IPv4" } ?? "") {
                Refresh(active: monitor.checking, action: refresh)
            }
            Spacer()
            row(L("网络接口"), link.kind == "wifi" ? link.ssid ?? L("无线网络") : link.kind == "ethernet" ? L("有线网络") : L("未知"))
            Spacer()
            row(L("本机 IP"), link.ip ?? "—")
            Spacer()
            row(L("网关"), [link.gateway, link.gatewayMS.map { ms($0) }].compactMap { $0 }.joined(separator: "  ·  ").orDash)
            Spacer()
            row(L("外网"), monitor.internet?.failure ?? ms(monitor.internet?.ttfbMS))
                .help(L("通过系统网络测量 www.cloudflare.com 的首字节耗时。"))
            Spacer()
            Divider()
            Spacer()
            DNSRow(dns: dns, connected: session.connected).id(dns)
        }.modifier(OverviewSurface())
    }
}
