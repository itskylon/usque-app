import SwiftUI

struct ConnectionCard: View {
    let account: String
    let status: String
    let connected: Bool
    let busy: Bool
    let actionTitle: String
    let location: String
    let country: String
    let transport: String
    let family: String
    let duration: String
    let protection: String
    let showPath: () -> Void
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    private var dark: Bool { scheme == .dark }
    private func caption(_ darkOpacity: Double) -> Color {
        dark ? .white.opacity(darkOpacity) : Color(red: 0.33, green: 0.38, blue: 0.47)
    }
    private var header: LinearGradient {
        LinearGradient(colors: dark ? [
            Color(red: 0.09, green: 0.106, blue: 0.169),
            Color(red: 0.14, green: 0.16, blue: 0.255),
            Color(red: 0.216, green: 0.214, blue: 0.342)
        ] : [
            Color(red: 0.98, green: 0.99, blue: 1),
            Color(red: 0.93, green: 0.96, blue: 1),
            Color(red: 0.86, green: 0.89, blue: 1)
        ], startPoint: .bottomLeading, endPoint: .topTrailing)
    }

    private var flag: String {
        let code = country.uppercased().unicodeScalars
        guard code.count == 2, code.allSatisfy({ (65...90).contains($0.value) }) else { return "" }
        let scalars = code.compactMap { UnicodeScalar($0.value + 127397) }
        return String(String.UnicodeScalarView(scalars)) + " "
    }

    private var indicator: Color {
        if busy { return dark ? Color(red: 1, green: 0.75, blue: 0.40) : .orange }
        if !connected { return dark ? .white.opacity(0.55) : .secondary }
        return dark ? Color(red: 0.28, green: 0.88, blue: 0.63) : Color(red: 0.01, green: 0.64, blue: 0.44)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 17, style: .continuous)
        let button = RoundedRectangle(cornerRadius: 11)
        let ink = dark ? Color.white : Color(red: 0.10, green: 0.16, blue: 0.28)
        let blue = Color(red: 0.12, green: 0.36, blue: 0.78)
        let filled = !dark && !connected && !busy
        let fill = dark ? Color.white.opacity(connected ? 0.03 : 0.15) : (filled ? blue : .white.opacity(0.7))
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 12) {
                    Label(account, systemImage: "person.crop.circle")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(caption(0.72))
                        .lineLimit(1)
                        .help(account)
                    HStack(spacing: 10) {
                        Circle().fill(indicator).frame(width: 10, height: 10)
                        Text(status)
                            .font(.system(size: 32, weight: .bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.55)
                    }
                    Button(action: action) {
                        HStack(spacing: 8) {
                            Image(systemName: connected ? "bolt.slash" : "power")
                            Text(actionTitle).fontWeight(.semibold)
                        }
                        .opacity(busy ? 0 : 1)
                        .lineLimit(1)
                        .padding(.horizontal, 15)
                        .frame(minHeight: 40)
                        .foregroundStyle(filled ? .white : ink)
                        .background(fill, in: button)
                        .overlay(button.stroke(ink.opacity(0.22)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                    .accessibilityHidden(busy)
                    .overlay {
                        if busy { ProgressView().controlSize(.small).accessibilityLabel(status) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                OrbitGlobe(dark: dark)
                    .frame(maxWidth: 245, maxHeight: .infinity)
                    .accessibilityHidden(true)
                    .overlay(alignment: .topTrailing) {
                        Button(action: showPath) { Image(systemName: "map").padding(8) }
                            .buttonStyle(.plain).foregroundStyle(dark ? .white.opacity(0.86) : blue)
                            .help(L("查看路径")).accessibilityLabel(L("查看路径")).padding(.top, 5)
                    }
            }
            .padding(.leading, 21)
            .padding(.trailing, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(ink)
            .background(header)
            .overlay(alignment: .bottom) {
                if !dark { Divider() }
            }

            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .top, spacing: 16) {
                    metric(L("出口地区"), flag + location, numeric: false)
                    metric(L("协议"), transport)
                    metric(L("IP 类型"), family)
                    metric(L("持续时间"), duration)
                }
                Label {
                    Text(L("断网保护") + "  ").foregroundColor(caption(0.65)) + Text(protection).fontWeight(.medium)
                } icon: {
                    Image(systemName: "shield").foregroundStyle(caption(0.65))
                }
                .lineLimit(1)
                .font(.system(size: 12))
                .help(protection)
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 98)
        }
        .foregroundStyle(dark ? Color.white : .primary)
        .background(dark ? Color(red: 0.078, green: 0.094, blue: 0.145) : .white)
        .clipShape(shape)
        .overlay(shape.stroke(.primary.opacity(dark ? 0 : 0.12), lineWidth: 1))
    }

    private func metric(_ name: String, _ value: String, numeric: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(name).font(.system(size: 12)).foregroundStyle(caption(0.67))
            Text(value.isEmpty ? "—" : value)
                .font(.system(size: 14, weight: .semibold, design: numeric ? .monospaced : .default))
                .help(value)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .layoutPriority(numeric ? 1 : 0)
        .accessibilityElement(children: .combine)
    }
}

private struct OrbitGlobe: View {
    let dark: Bool

    var body: some View {
        Canvas { context, size in
            let radius = min(size.width * 0.39, size.height * 0.43)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let disc = Path(ellipseIn: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius))
            let ink = dark ? Color(red: 0.79, green: 0.79, blue: 1) : .white
            let orbit = dark ? ink : Color(red: 0.32, green: 0.42, blue: 0.83)
            context.translateBy(x: center.x, y: center.y)
            context.rotate(by: .radians(-0.46))
            let ring = CGRect(x: -1.325 * radius, y: -0.38 * radius, width: 2.65 * radius, height: 0.76 * radius)
            context.stroke(Path(ellipseIn: ring), with: .color(orbit.opacity(0.62)), lineWidth: 1)
            context.fill(disc, with: .radialGradient(Gradient(colors: dark ? [
                Color(red: 0.50, green: 0.49, blue: 0.76),
                Color(red: 0.275, green: 0.28, blue: 0.45),
                Color(red: 0.145, green: 0.16, blue: 0.27)
            ] : [
                Color(red: 0.79, green: 0.90, blue: 1),
                Color(red: 0.51, green: 0.64, blue: 0.97),
                Color(red: 0.32, green: 0.37, blue: 0.78)
            ]), center: CGPoint(x: -radius * 0.18, y: -radius * 0.79), startRadius: 0, endRadius: radius * 1.84))

            // The viewing angle determines which part of each parallel faces us.
            let tilt: CGFloat = 0.28
            var grid = Path()
            for line in -14...14 {
                let latitude = CGFloat(line) * .pi / 31
                let edge = -tan(latitude) * tan(tilt)
                guard edge < 1 else { continue }
                let span = acos(max(-1, edge))
                let width = radius * cos(latitude)
                let offset = -radius * sin(latitude) * cos(tilt)
                for step in 0...72 {
                    let theta = span * (CGFloat(step) / 36 - 1)
                    let point = CGPoint(x: width * sin(theta), y: offset + width * sin(tilt) * cos(theta))
                    if step == 0 { grid.move(to: point) } else { grid.addLine(to: point) }
                }
            }
            context.stroke(grid, with: .color(ink.opacity(dark ? 0.37 : 0.56)), lineWidth: 0.8)
            context.stroke(disc, with: .color(orbit.opacity(dark ? 0.5 : 0.24)), lineWidth: 0.8)
            context.clip(to: Path(CGRect(x: -2 * radius, y: 0, width: 4 * radius, height: radius)))
            // Keep the outer orbit blue against the light sky and white across the globe.
            if !dark { context.clip(to: disc) }
            context.stroke(Path(ellipseIn: ring), with: .color(ink.opacity(0.93)), lineWidth: 1)
        }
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
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let download = Color.trafficDownload(scheme), upload = Color.trafficUpload(scheme)
        let visible = connected ? Array(samples.suffix(60)) : []
        let shape = RoundedRectangle(cornerRadius: 17, style: .continuous)
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text(L("实时流量")).font(.system(size: 17, weight: .semibold))
                Button(action: showTraffic) {
                    Image(systemName: "chart.bar").foregroundStyle(Color.accentColor)
                }.buttonStyle(.plain).help(L("统计")).accessibilityLabel(L("流量统计"))
                Spacer()
                Text(L("最近 60 秒")).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            HStack(spacing: 14) {
                rate(L("下载"), symbol: "arrow.down", value: visible.last?.down, color: download)
                rate(L("上传"), symbol: "arrow.up", value: visible.last?.up, color: upload)
            }
            TrafficGraph(samples: visible, download: download, upload: upload)
                .padding(.top, 8)
                .overlay {
                    if visible.isEmpty {
                        Text(connected ? L("等待流量数据") : L("连接后显示流量"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 55)
                    }
                }
        }
        .padding(.horizontal, 20)
        .padding(.top, 19)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(scheme == .dark ? Color(red: 0.127, green: 0.14, blue: 0.15) : .white, in: shape)
        .overlay(shape.stroke(.primary.opacity(0.12), lineWidth: 1))
    }

    private func rate(_ label: String, symbol: String, value: Double?, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: symbol).foregroundStyle(color)
                Text(label).foregroundStyle(.secondary)
            }
            .font(.system(size: 12, weight: .medium))
            Text(value.map { byteRate($0) } ?? "—")
                .font(.system(size: 26, weight: .semibold, design: .rounded))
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

    private var peak: Double {
        let maximum = samples.reduce(0.0) { max($0, $1.down, $1.up) }
        var unit = 1.0
        while maximum >= unit * 1024 { unit *= 1024 }
        let magnitude = pow(10.0, floor(log10(max(1, maximum / unit))))
        let factor = [1.0, 2.0, 5.0, 10.0].first { $0 * magnitude * unit >= maximum } ?? 10
        return max(4, factor * magnitude * unit)
    }

    var body: some View {
        Canvas { context, size in
            let plot = CGRect(x: 69, y: 8, width: max(1, size.width - 77), height: max(1, size.height - 31))
            let ceiling = peak
            let font = Font.system(size: 10, weight: .medium).monospacedDigit()
            var grid = Path()
            for index in 0...4 {
                let fraction = CGFloat(index) / 4
                let x = plot.minX + fraction * plot.width
                let y = plot.maxY - fraction * plot.height
                grid.move(to: CGPoint(x: x, y: plot.minY))
                grid.addLine(to: CGPoint(x: x, y: plot.maxY))
                grid.move(to: CGPoint(x: plot.minX, y: y))
                grid.addLine(to: CGPoint(x: plot.maxX, y: y))
                if !samples.isEmpty {
                    let text = byteRate(ceiling * fraction, compact: true)
                    context.draw(Text(text).font(font).foregroundColor(.secondary),
                                 at: CGPoint(x: plot.minX - 8, y: y), anchor: .trailing)
                }
                if index > 0 {
                    let tick = index == 4 ? "0 s" : "−\(60 - index * 15) s"
                    context.draw(Text(tick).font(font).foregroundColor(.secondary),
                                 at: CGPoint(x: x, y: plot.maxY + 15), anchor: index == 4 ? .trailing : .center)
                }
            }
            context.stroke(grid, with: .color(.primary.opacity(0.085)), lineWidth: 0.8)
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
