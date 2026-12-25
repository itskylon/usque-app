import SwiftUI

struct OverviewSurface: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let box = RoundedRectangle(cornerRadius: 16, style: .continuous)
        content.padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(scheme == .dark ? Color(red: 0.13, green: 0.14, blue: 0.16) : .white, in: box)
            .overlay(box.strokeBorder(.primary.opacity(scheme == .dark ? 0.06 : 0.045)))
            .shadow(color: .black.opacity(scheme == .dark ? 0.04 : 0.035), radius: 7, y: 3)
    }
}

private struct ConnectionAtlas: View, Equatable {
    let point: RoutePoint?

    var body: some View {
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size)
            let focus = point == nil ? bounds : bounds.insetBy(dx: size.width * 0.36, dy: size.height * 0.36)
            let projection = RouteProjection(points: point.map { [$0] } ?? [], bounds: focus)
            var land = Path()
            for world in -1...1 {
                let transform = projection.transform(world: world)
                let extent = CGRect(x: -180, y: -133, width: 360, height: 266).applying(transform)
                guard extent.intersects(bounds) else { continue }
                land.addPath(RouteProjection.land, transform: transform)
            }
            context.fill(land, with: .color(.blue.opacity(0.10)), style: FillStyle(eoFill: true))
            var terrain = context
            terrain.clip(to: land, style: FillStyle(eoFill: true))
            var grid = Path()
            for y in stride(from: CGFloat(0), to: size.height, by: 5) {
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            terrain.stroke(grid, with: .color(.blue.opacity(0.40)),
                           style: StrokeStyle(lineWidth: 1.8, lineCap: .round, dash: [0.1, 4.9]))
            if let point {
                let pin = projection.project(point)
                for radius: CGFloat in [24, 13, 5] {
                    let box = CGRect(x: pin.x - radius, y: pin.y - radius, width: radius * 2, height: radius * 2)
                    context.fill(Path(ellipseIn: box), with: .color(.blue.opacity(radius == 5 ? 1 : 0.17)))
                    if radius == 5 { context.stroke(Path(ellipseIn: box), with: .color(.white), lineWidth: 2) }
                }
            }
        }.mask(LinearGradient(colors: [.clear, .black, .black], startPoint: .leading, endPoint: .trailing))
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct OverviewMetric: View {
    let title: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 17, weight: .semibold)).monospacedDigit()
        }.lineLimit(1).minimumScaleFactor(0.72).frame(maxWidth: .infinity, alignment: .leading)
            .help(title + "  " + value).accessibilityElement(children: .combine)
    }
}

extension Store {
    var warpSwitch: Binding<Bool> {
        Binding(get: { self.warpOn }, set: { self.setWarp($0) })
    }

    var systemProxySwitch: Binding<Bool> {
        Binding(get: { self.systemProxyOn }, set: { self.setSystemProxy($0) })
    }
}

struct ConnectionCard: View {
    @ObservedObject var store: Store
    private var session: Session { store.session }
    @Environment(\.dashboardWidth) private var width

    private var indicator: Color {
        if session.phase == 10 { return .red }
        if session.phase == 6 || (session.canStop && !session.connected) { return .orange }
        return session.connected ? .green : .secondary
    }

    var body: some View {
        let quality = session.tunnelQuality
        let geo = session.geo
        let matches = session.connected && !session.address.isEmpty && geo.string(1) == session.address
        let region = AppLanguage.current.locale.localizedString(forRegionCode: geo.string(2)) ?? geo.string(3).orDash
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Toggle("WARP", isOn: store.warpSwitch)
                Divider().frame(height: 20)
                Toggle(L("系统代理"), isOn: store.systemProxySwitch)
            }
            .toggleStyle(.switch).controlSize(.small).disabled(store.modeBusy)
            .font(.system(size: 14, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
            .frame(height: 26)
            Spacer(minLength: 8)
            HStack(spacing: 10) {
                if store.modeBusy { ProgressView().controlSize(.small) }
                else { Circle().fill(indicator).frame(width: 11, height: 11) }
                Text("WARP " + session.label).font(.system(size: width < 880 ? 23 : 27, weight: .semibold))
                    .lineLimit(1).minimumScaleFactor(0.65).help(session.label)
                if session.raw.int(9) == 3 || session.raw.int(9) == 5 {
                    let failed = session.raw.int(9) == 5
                    Image(systemName: failed ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                        .foregroundStyle(failed ? Color.red : Color.green)
                        .accessibilityLabel(session.protection).help(session.protection)
                }
            }.padding(.trailing, 96)
            HStack(spacing: 10) {
                Text(store.modeTitle).foregroundStyle(.secondary)
                Divider().frame(height: 12)
                Button { store.showTraffic() } label: {
                    Label(matches && region != "—" ? region : L("查看路径"), systemImage: "map")
                }.buttonStyle(.plain).foregroundStyle(Color.accentColor).help(L("查看路径"))
            }.font(.system(size: 13, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8).padding(.top, 7)
                .padding(.trailing, 96)
            Spacer(minLength: 12)
            Divider()
            HStack(spacing: width < 820 ? 4 : 8) {
                OverviewMetric(title: "RTT", value: quality.rtt.map { "\($0) ms" } ?? "—").help(L("WARP 隧道 RTT"))
                Divider().frame(height: 34)
                OverviewMetric(title: L("持续时间"), value: session.duration)
                Divider().frame(height: 34)
                OverviewMetric(title: L("隧道模式"), value: session.tunnelMode?.title ?? "—")
                    .frame(minWidth: 86)
                Divider().frame(height: 34)
                OverviewMetric(title: L("丢包率"), value: quality.loss.map { String(format: "%.2f%%", $0) } ?? "—")
                    .help(L("隧道没有有效的发包样本时显示破折号。"))
            }
            .padding(.top, 13)
        }.background {
            GeometryReader { proxy in
                let top: CGFloat = proxy.size.width < 480 ? 30 : 0
                ConnectionAtlas(point: matches ? RoutePoint(geo) : nil).equatable()
                    .frame(width: min(proxy.size.width * 0.57, max(96, proxy.size.width - 200)),
                           height: max(1, proxy.size.height - 58 - top))
                    .padding(.top, top)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }.modifier(OverviewSurface())
    }
}

extension Color {
    static func trafficDownload(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.39, green: 0.84, blue: 0.82) : Color(red: 0.00, green: 0.46, blue: 0.60)
    }
    static func trafficUpload(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.98, green: 0.67, blue: 0.45) : Color(red: 0.45, green: 0.32, blue: 0.77)
    }
}

struct TrafficCard: View {
    let samples: [(down: Double, up: Double)]
    let connected: Bool
    let showTraffic: () -> Void

    var body: some View {
        let download = Color.blue, upload = Color.purple
        let visible = connected ? Array(samples.suffix(60)) : []
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Button(action: showTraffic) {
                    HStack(spacing: 5) {
                        Text(L("实时流量")).font(.system(size: 14, weight: .semibold))
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                }.buttonStyle(.plain).help(L("流量统计"))
                Spacer()
                Text(L("最近 60 秒")).font(.caption).foregroundStyle(.secondary)
            }.frame(height: 22)
            HStack(spacing: 12) {
                rate(L("下载"), symbol: "arrow.down", value: visible.last?.down, color: download)
                rate(L("上传"), symbol: "arrow.up", value: visible.last?.up, color: upload)
            }
            TrafficGraph(samples: visible, download: download, upload: upload, compact: true)
                .overlay {
                    if visible.isEmpty {
                        Text(connected ? L("等待流量数据") : L("连接后显示流量"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
        }.modifier(OverviewSurface())
    }

    private func rate(_ label: String, symbol: String, value: Double?, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 3) {
                Image(systemName: symbol).foregroundStyle(color)
                Text(label).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
            .font(.system(size: 12, weight: .medium))
            Text(value.map { byteRate($0) } ?? "—")
                .font(.system(size: 22, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.65)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

func byteRate(_ value: Double, compact: Bool = false) -> String {
    var amount = max(0, value)
    let units = ["B/s", "KB/s", "MB/s", "GB/s", "TB/s"]
    var unit = 0
    while amount >= 1024, unit < units.count - 1 {
        amount /= 1024
        unit += 1
    }
    let precision = unit == 0 || (compact && amount.rounded() == amount) ? "%.0f" : "%.1f"
    return String(format: precision, amount) + " " + units[unit]
}

struct TrafficGraph: View {
    let samples: [(down: Double, up: Double)]
    let download: Color
    let upload: Color

    var compact = false

    private var peak: Double {
        let maximum = samples.reduce(0.0) { max($0, $1.down, $1.up) }
        var unit = 1.0
        while maximum >= unit * 1024 { unit *= 1024 }
        let magnitude = pow(10.0, floor(log10(max(1, maximum / unit))))
        if compact {
            let step = 3 * unit * magnitude / 10
            return max(3, ceil(maximum / step) * step)
        }
        let factor = [1.0, 2.0, 5.0, 10.0].first { $0 * magnitude * unit >= maximum } ?? 10
        return max(4, factor * magnitude * unit)
    }

    var body: some View {
        Canvas { context, size in
            let plot = CGRect(x: 69, y: 8, width: max(1, size.width - 77), height: max(1, size.height - 31))
            let ceiling = peak
            let font = Font.system(size: 10, weight: .medium).monospacedDigit()
            var grid = Path()
            let ticks = compact ? 3 : 4
            for index in 0...ticks {
                let fraction = CGFloat(index) / CGFloat(ticks)
                let x = plot.minX + fraction * plot.width
                let y = plot.maxY - fraction * plot.height
                if !compact {
                    grid.move(to: CGPoint(x: x, y: plot.minY))
                    grid.addLine(to: CGPoint(x: x, y: plot.maxY))
                }
                grid.move(to: CGPoint(x: plot.minX, y: y))
                grid.addLine(to: CGPoint(x: plot.maxX, y: y))
                if !samples.isEmpty {
                    let text = byteRate(ceiling * fraction, compact: true)
                    context.draw(Text(text).font(font).foregroundColor(.secondary),
                                 at: CGPoint(x: plot.minX - 8, y: y), anchor: .trailing)
                }
                if index > 0 {
                    let tick = index == ticks ? "0 s" : "−\(60 - index * (60 / ticks)) s"
                    context.draw(Text(tick).font(font).foregroundColor(.secondary),
                                 at: CGPoint(x: x, y: plot.maxY + 15), anchor: index == ticks ? .trailing : .center)
                }
            }
            context.stroke(grid, with: .color(.primary.opacity(0.085)), style: StrokeStyle(lineWidth: 0.8, dash: compact ? [3, 3] : []))
            for inbound in [true, false] {
                let color = inbound ? download : upload
                var trace = Path()
                var tip: CGPoint?
                for (index, sample) in samples.enumerated() {
                    let value = inbound ? sample.down : sample.up
                    let x = plot.maxX - CGFloat(samples.count - index - 1) * plot.width / 60
                    let point = CGPoint(x: x, y: plot.maxY - plot.height * CGFloat(value / ceiling))
                    if index == 0 { trace.move(to: point) } else { trace.addLine(to: point) }
                    tip = point
                }
                if let tip {
                    var area = trace
                    area.addLine(to: CGPoint(x: tip.x, y: plot.maxY))
                    area.addLine(to: CGPoint(x: plot.maxX - CGFloat(samples.count - 1) * plot.width / 60, y: plot.maxY))
                    area.closeSubpath()
                    context.fill(area, with: .linearGradient(Gradient(colors: [color.opacity(0.19), color.opacity(0.015)]),
                                                            startPoint: CGPoint(x: 0, y: plot.minY), endPoint: CGPoint(x: 0, y: plot.maxY)))
                    context.stroke(trace, with: .color(color), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                    context.fill(Path(ellipseIn: CGRect(x: tip.x - 3, y: tip.y - 3, width: 6, height: 6)), with: .color(color))
                }
            }
        }
        .accessibilityHidden(true)
    }
}
