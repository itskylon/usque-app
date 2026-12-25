import SwiftUI

struct TrafficRoutePage: View {
    @ObservedObject var store: Store
    private var origin: OriginLocator { store.origin }

    var body: some View {
        let scope = RouteScope(store.session, account: store.accountID, engine: store.engine)
        VStack(spacing: 15) {
            ConnectionPathCard(store: store, scope: scope, origin: origin, monitor: store.monitor)
                .id(scope)
            TrafficHistoryCard(store: store)
        }
        #if !UI_CHECK
        .onAppear { origin.start() }
        .onDisappear { origin.stop() }
        .onChange(of: OriginNetwork(store.session, systemProxy: store.systemProxyOn)) { _ in origin.networkChanged() }
        #endif
    }
}

private struct ConnectionPathCard: View {
    @ObservedObject var store: Store
    let scope: RouteScope
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("routeAnimationEnabled") private var motionEnabled = true
    @ObservedObject var origin: OriginLocator
    @ObservedObject var monitor: NetworkMonitor
    @State private var site: TestSite?
    @State private var observation: SiteObservation?
    @State private var pending: UUID?
    @State private var locate = false
    @State private var pickingSite = false
    @State private var editing = false
    @State private var info = false
    @State private var expanded = false
    @State private var choosingCity = false

    private var dark: Bool { scheme == .dark }
    private var isTesting: Bool { pending != nil }
    private var tracePorts: TunnelPorts? {
        guard scope.canProbe, RouteNode.handshake(store.session) == nil else { return nil }
        let ports = TunnelPorts(store.session)
        return ports.socks != nil || ports.http != nil ? ports : nil
    }

    private var currentTrace: RouteTrace? {
        guard let trace = store.routeTrace, trace.scope == scope, trace.ports == tracePorts,
              trace.expires > Date() else { return nil }
        return trace
    }

    private var nodes: [RouteNode] {
        #if UI_CHECK
        if let preview = store.routePreview {
            return RouteNode.nodes(session: store.session, origin: preview.origin, site: preview.site, observation: preview.result)
        }
        #endif
        return RouteNode.nodes(session: store.session, origin: origin.state, site: site, observation: observation,
                               trace: currentTrace)
    }

    var body: some View {
        let path = nodes
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        VStack(spacing: 0) {
            ZStack(alignment: .leading) {
                map(path, expanded: false)
                controls(path).padding(.leading, 17)
            }.frame(height: 330)
            Divider()
            strip(path)
        }
        .background(dark ? Color(red: 0.128, green: 0.146, blue: 0.18) : .white)
        .clipShape(shape)
        .overlay(shape.stroke(Color.primary.opacity(0.13), lineWidth: 1))
        .sheet(isPresented: $expanded) {
            VStack(spacing: 0) {
                map(path, expanded: true).frame(height: 476)
                Divider()
                strip(path)
            }.frame(width: 904)
            .environment(\.locale, AppLanguage.current.locale)
        }
        .sheet(isPresented: $editing) { RouteSiteEditor(locate: $locate) { select($0) } }
        .sheet(isPresented: $choosingCity) { OriginSheet(locator: origin, network: OriginNetwork(store.session, systemProxy: store.systemProxyOn)) }
        .onAppear {
            #if UI_CHECK
            site = store.routePreview?.site
            observation = store.routePreview?.result
            #else
            if let initial = store.requestedSite {
                store.requestedSite = nil
                select(initial)
            }
            #endif
        }
        .task(id: monitor.visible ? tracePorts : nil) {
            guard monitor.visible, let ports = tracePorts else { return }
            while !Task.isCancelled {
                if let cached = currentTrace {
                    do { try await Task.sleep(for: .seconds(max(0, cached.expires.timeIntervalSinceNow))) }
                    catch { return }
                }
                guard !Task.isCancelled, monitor.visible, ports == tracePorts else { return }
                let code = await WebsiteProbe.traceColo(ports)
                guard !Task.isCancelled, ports == tracePorts,
                      RouteScope(store.session, account: store.accountID, engine: store.engine) == scope else { return }
                store.routeTrace = RouteTrace(scope: scope, ports: ports, code: code)
            }
        }
        .task(id: pending) {
            guard let token = pending, let site, let client = store.engine else { return }
            let result: SiteObservation
            do {
                let reply = try await client.call(56, scope.request(site, locate: locate))
                result = SiteObservation(reply: reply, scope: scope)
            } catch EngineError.timeout {
                result = SiteObservation(error: "timeout")
            } catch {
                result = SiteObservation(error: "unavailable")
            }
            guard !Task.isCancelled, pending == token,
                  RouteScope(store.session, account: store.accountID, engine: store.engine) == scope else { return }
            observation = locate ? result : result.withoutLocation
            pending = nil
        }
        .onChange(of: locate) { enabled in
            if !enabled { observation = observation?.withoutLocation }
        }
    }

    private func select(_ target: TestSite?) {
        pending = nil
        site = target
        observation = nil
        guard target != nil else { return }
        guard scope.canProbe else {
            observation = SiteObservation(error: "unavailable")
            return
        }
        pending = UUID()
    }

    private func strip(_ path: [RouteNode]) -> some View {
        RouteStrip(nodes: path, site: site, observation: observation, origin: origin, network: OriginNetwork(store.session, systemProxy: store.systemProxyOn))
            .frame(height: 82)
    }

    private func map(_ path: [RouteNode], expanded: Bool) -> some View {
        GeometryReader { proxy in
            let inset: CGFloat = expanded ? 0 : 305
            let viewport = CGRect(x: inset + 52, y: 55, width: max(1, proxy.size.width - inset - 129),
                                  height: max(1, proxy.size.height - 105))
            plottedMap(RouteTrack(nodes: path, bounds: viewport), inset: inset, expanded: expanded)
        }
    }

    private func plottedMap(_ track: RouteTrack, inset: CGFloat, expanded: Bool) -> some View {
        let side = dark ? Color(red: 0.087, green: 0.118, blue: 0.183) : Color(red: 0.979, green: 0.988, blue: 1)
        let motion = track.motion(reduceMotion: reduceMotion, enabled: motionEnabled,
                                  visible: store.session.connected && monitor.visible && self.expanded == expanded)
        return ZStack(alignment: .topTrailing) {
            RouteMap(track: track, dark: dark, inset: inset, animate: motion == .playing)
                .equatable()
            if track.pins.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "mappin.and.ellipse").font(.system(size: 22))
                    Text(store.session.connected ? L("当前连接没有可定位的节点") : L("未连接")).fontWeight(.medium)
                    if !expanded {
                        Button(L("本机位置")) { choosingCity = true }.controlSize(.small)
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 15)
                .background(side.opacity(0.93), in: RoundedRectangle(cornerRadius: 14))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.leading, inset)
            }
            let title = expanded ? L("收起地图") : L("展开地图")
            HStack(spacing: 0) {
                if motion != .hidden {
                    let action = motionEnabled ? L("关闭路径动画") : L("开启路径动画")
                    Button { motionEnabled.toggle() } label: {
                        Image(systemName: motionEnabled ? "pause.fill" : "play.fill")
                            .font(.system(size: 12)).frame(width: 36, height: 32).contentShape(Rectangle())
                    }
                    .help(action).accessibilityLabel(action)
                    Divider().frame(height: 16)
                }
                Button { self.expanded.toggle() } label: {
                    Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 13, weight: .medium)).frame(width: 36, height: 32).contentShape(Rectangle())
                }
                .help(title).accessibilityLabel(title)
                .keyboardShortcut(expanded ? .escape : .return, modifiers: expanded ? [] : [.command, .shift])
            }
            .buttonStyle(.plain)
            .background(side.opacity(0.92), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.1)))
            .shadow(color: .black.opacity(0.06), radius: 4, y: 2).padding(15)
            if track.legs.contains(where: \.dashed) {
                HStack(spacing: 8) {
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: 1))
                        p.addLine(to: CGPoint(x: 27, y: 1))
                    }
                    .stroke(RouteNode.Role.exit.color(dark: dark), style: StrokeStyle(lineWidth: 1.6, dash: [5, 4]))
                    .frame(width: 27, height: 2)
                    Text(L("虚线表示路径未知")).font(.system(size: 11))
                }
                .foregroundStyle(.primary.opacity(0.78))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(side.opacity(0.90), in: Capsule())
                .padding(.trailing, 15).padding(.bottom, 11)
                .frame(maxHeight: .infinity, alignment: .bottom)
            }
        }
    }

    private func controls(_ path: [RouteNode]) -> some View {
        let quality = store.session.tunnelQuality
        let panel = RoundedRectangle(cornerRadius: 15, style: .continuous)
        let surface = dark ? Color(red: 0.085, green: 0.122, blue: 0.184) : .white
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Text(L("连接路径")).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                Button { info = true } label: { Image(systemName: "info.circle").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).accessibilityLabel(L("路径说明")).help(L("路径说明"))
                    .popover(isPresented: $info) { RouteExplanation(nodes: path, locate: $locate) }
                Spacer(minLength: 3)
                status
            }.lineLimit(1).minimumScaleFactor(0.78)
            routeTitle(path).padding(.top, 10)
            HStack(spacing: 8) {
                siteMenu
                Button {
                    if site == nil { editing = true } else { select(site) }
                } label: {
                    Group {
                        if isTesting { ProgressView().controlSize(.small) }
                        else { Image(systemName: site == nil ? "plus" : "arrow.clockwise") }
                    }
                    .frame(width: 34, height: 34)
                    .foregroundStyle(Color.accentColor)
                    .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain).disabled(isTesting || !scope.canProbe)
                .help(site == nil ? L("检测网站") : L("刷新"))
                .accessibilityLabel(site == nil ? L("检测网站") : L("刷新"))
            }.padding(.vertical, 16)
            Divider()
            Spacer(minLength: 8)
            HStack(spacing: 15) {
                metric("waveform.path.ecg", L("WARP 隧道 RTT"), ms(quality.rtt.map(Double.init)), .exit)
                Divider().frame(height: 37)
                metric("chart.bar.fill", L("丢包率"), quality.loss.map { String(format: "%.2f %%", $0) } ?? "—", .local)
            }
            if site != nil {
                HStack(spacing: 6) {
                    Image(systemName: "stopwatch")
                    Text(L("首字节耗时"))
                    Spacer(minLength: 4)
                    Text(ms(observation?.ttfb)).monospacedDigit().fontWeight(.semibold).foregroundStyle(.primary)
                }
                .lineLimit(1).font(.callout).foregroundStyle(.secondary).padding(.top, 12)
            }
            Spacer(minLength: 8)
            Divider()
            footer.padding(.top, 13)
        }
        .padding(.horizontal, 18).padding(.vertical, 17)
        .frame(width: 282, height: 296)
        .background(surface.opacity(0.95), in: panel)
        .overlay(panel.strokeBorder(.primary.opacity(0.09)))
        .shadow(color: .black.opacity(dark ? 0.22 : 0.08), radius: 10, y: 4)
    }

    private func routeTitle(_ path: [RouteNode]) -> some View {
        let source = path.first?.label ?? L("本机")
        let target = path.last
        return HStack(spacing: 9) {
            if store.session.connected, let target {
                Text(verbatim: source)
                Image(systemName: "arrow.right").font(.system(size: 17, weight: .medium))
                    .foregroundStyle(RouteNode.Role.exit.color(dark: dark))
                Text(verbatim: target.label ?? target.title)
            } else {
                Image(systemName: "desktopcomputer").font(.system(size: 21))
                Text(verbatim: source)
            }
        }
        .font(.system(size: 25, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.62)
        .frame(height: 32, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func metric(_ symbol: String, _ title: String, _ value: String, _ role: RouteNode.Role) -> some View {
        let components = value.split(separator: " ", maxSplits: 1)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: symbol).foregroundStyle(role.color(dark: dark))
                Text(title).foregroundStyle(.secondary)
            }.font(.system(size: 12, weight: .medium))
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: String(components.first ?? "—")).font(.system(size: 24, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                if components.count > 1 {
                    Text(verbatim: String(components[1])).font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
                }
            }
        }
        .lineLimit(1).minimumScaleFactor(0.78)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var status: some View {
        let ok = observation?.ok ?? store.session.connected
        let color = isTesting ? Color.secondary : ok ? RouteNode.Role.local.color(dark: dark) :
            site == nil ? .secondary : Color(nsColor: .systemRed)
        return HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(isTesting ? L("正在检测") : observation.map { $0.ok ? L("已连通") : L("连接失败") } ?? store.session.label)
                .font(.system(size: 12, weight: .medium)).foregroundStyle(color)
        }
    }

    private var footer: some View {
        let updated = nodes.first(where: { $0.role == .exit })?.date ?? nodes.first(where: { $0.role == .ingress })?.date
        return HStack(spacing: 6) {
            if let observation, !observation.ok {
                Image(systemName: "exclamationmark.circle")
                Text(observation.detail).textSelection(.enabled)
            } else if let date = observation?.date ?? updated, !isTesting {
                Image(systemName: "clock")
                Text(observation == nil ? L("最后更新") : L("上次检测"))
                Text(date.formatted(.dateTime.hour().minute().second().locale(AppLanguage.current.locale)))
                Spacer(minLength: 1)
                if let observation { Text(observation.detail).monospacedDigit() }
                else { Text(store.session.transportLabel.uppercased()).fontWeight(.medium) }
            } else {
                Text(isTesting ? L("正在检测") : L("未检测"))
            }
        }.lineLimit(1).minimumScaleFactor(0.8).font(.system(size: 12)).foregroundStyle(.primary.opacity(0.72))
    }

    private var siteMenu: some View {
        Button { pickingSite = true } label: {
            HStack(spacing: 8) {
                Image(systemName: site == nil ? "point.3.connected.trianglepath.dotted" : "globe")
                    .foregroundStyle(Color.accentColor)
                Text(verbatim: site?.title ?? L("当前连接")).lineLimit(1).truncationMode(.middle).help(site?.title ?? L("当前连接"))
                Spacer(minLength: 0)
                Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 11).frame(height: 34)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.11)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $pickingSite) {
            RouteDestinationPicker(sites: store.monitor.sites, selected: site,
                                   enabled: scope.canProbe && !isTesting, locate: $locate) { target in
                pickingSite = false
                select(target)
            } custom: {
                pickingSite = false
                editing = true
            }
        }
        .help(L("通过当前 Usque 连接发送 HTTPS HEAD 请求，不跟随重定向。"))
        .accessibilityLabel(L("检测网站"))
    }
}
