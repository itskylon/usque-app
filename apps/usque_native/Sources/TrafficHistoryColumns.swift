import SwiftUI

/// Each column is an interval total, in bytes. An absent interval stays blank;
/// a measured zero sits on the baseline. The two directions always stack.
struct TrafficColumns: View {
    let report: TrafficReport
    let download, upload: Color
    @State private var selection: Int?
    @FocusState private var focused: Bool

    private var count: Int { report.columns.count }
    private var groupSize: Int { report.period == .week ? 6 : 1 }
    private var selected: TrafficColumn? {
        guard let selection, report.columns.indices.contains(selection) else { return nil }
        return report.columns[selection]
    }

    private var ceiling: Double {
        let peak = Double(report.columns.compactMap { $0.bytes?.total }.max() ?? 0)
        var unit = 1.0
        while peak >= unit * 1024 { unit *= 1024 }
        let magnitude = pow(10.0, floor(log10(max(1, peak / unit))))
        let step = magnitude * unit
        return max(4, ceil(peak / step) * step)
    }

    // Keep hit testing aligned with the actual columns, including the larger
    // gutter between two days in the weekly chart.
    private struct Layout {
        let plot: CGRect
        let group: Int
        let step, span, inset, slot: CGFloat

        init(plot: CGRect, count: Int, group: Int) {
            self.plot = plot
            self.group = group
            step = plot.width / CGFloat(max(1, count))
            span = step * CGFloat(group)
            inset = min(11, span * 0.09)
            slot = (span - inset * 2) / CGFloat(group)
        }

        func x(_ index: Int) -> CGFloat {
            plot.minX + CGFloat(index / group) * span + inset + (CGFloat(index % group) + 0.5) * slot
        }

        func index(at point: CGPoint) -> Int {
            let offset = point.x - plot.minX
            let leading = Int(offset / span)
            let position = Int((offset - CGFloat(leading) * span - inset) / slot)
            return leading * group + min(group - 1, max(0, position))
        }
    }

    private var plotArea: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width - 76)
            let plot = CGRect(x: 64, y: 8, width: width, height: max(1, proxy.size.height - 32))
            let layout = Layout(plot: plot, count: count, group: groupSize)
            Canvas { context, _ in
                drawGrid(in: &context, plot: plot, step: layout.step)
                drawColumns(in: &context, layout: layout)
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case let .active(point) = phase, plot.contains(point) {
                    selection = min(count - 1, layout.index(at: point))
                } else if !focused {
                    selection = nil
                }
            }
            .onTapGesture { point in
                guard plot.contains(point) else { return }
                focused = true
                selection = min(count - 1, layout.index(at: point))
            }
            if let selected, let index = selection {
                let x = layout.x(index)
                let center = x > plot.midX ? x - 129 : x + 129
                detail(selected)
                    .frame(width: 196).padding(10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(.primary.opacity(0.14)))
                    .shadow(color: .black.opacity(0.12), radius: 5, y: 3)
                    .position(x: min(proxy.size.width - 109, max(109, center)), y: plot.midY)
                    .allowsHitTesting(false)
            }
        }
    }

    var body: some View {
        plotArea
        .focusable()
        .focused($focused)
        .onChange(of: focused) { focus in
            if focus { selection = selection ?? report.columns.lastIndex { $0.bytes != nil } }
            else { selection = nil }
        }
        .onMoveCommand(perform: move)
        .onExitCommand { focused = false }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("流量统计") + " " + report.period.title)
        .accessibilityValue(selected.map(summary) ?? report.bytes.map(amounts) ?? L("无记录"))
        .accessibilityAdjustableAction { action in adjust(action == .increment ? 1 : -1) }
    }

    private func move(_ direction: MoveCommandDirection) {
        switch direction {
        case .left: adjust(-1)
        case .right: adjust(1)
        default: break
        }
    }

    private func adjust(_ direction: Int) {
        guard count > 0 else { return }
        let start = direction > 0 ? -1 : count
        selection = min(count - 1, max(0, (selection ?? start) + direction))
    }

    private func drawGrid(in context: inout GraphicsContext, plot: CGRect, step: CGFloat) {
        let font = Font.system(size: 11, weight: .medium).monospacedDigit()
        let maximum = ceiling
        for tick in 0...4 {
            let fraction = CGFloat(tick) / 4
            let y = plot.maxY - plot.height * fraction
            var line = Path()
            line.move(to: CGPoint(x: plot.minX, y: y))
            line.addLine(to: CGPoint(x: plot.maxX, y: y))
            context.stroke(line, with: .color(.primary.opacity(tick == 0 ? 0.16 : 0.11)),
                           style: StrokeStyle(lineWidth: 0.8, dash: tick == 0 ? [] : [3, 5]))
            let label = tick == 0 ? "0" : TrafficSize(maximum * fraction, axisMaximum: maximum).label
            context.draw(Text(label).font(font).foregroundColor(.secondary),
                         at: CGPoint(x: plot.minX - 10, y: y), anchor: .trailing)
        }
        let stride = groupSize == 6 ? 6 : max(1, Int(ceil(64 / step)))
        for index in report.columns.indices where index % stride == 0 {
            let start = report.columns[index].interval.start
            let x = plot.minX + CGFloat(index) * step
            let midX = x + step * CGFloat(min(groupSize, count - index)) / 2
            if index > 0 {
                var line = Path()
                line.move(to: CGPoint(x: x, y: plot.minY))
                line.addLine(to: CGPoint(x: x, y: plot.maxY))
                context.stroke(line, with: .color(.primary.opacity(0.07)), lineWidth: 0.8)
            }
            let label = stamp(start, time: report.period == .today)
            context.draw(Text(label).font(font).foregroundColor(.secondary),
                         at: CGPoint(x: min(midX, plot.maxX - 10), y: plot.maxY + 16))
        }
    }

    private func drawColumns(in context: inout GraphicsContext, layout: Layout) {
        let maximum = ceiling
        let plot = layout.plot
        let width = min(50, layout.slot * 0.76)
        for (index, column) in report.columns.enumerated() {
            let x = layout.x(index)
            if selection == index {
                let stripe = CGRect(x: x - width / 2 - 2, y: plot.minY, width: width + 4, height: plot.height)
                context.fill(Path(roundedRect: stripe, cornerRadius: 4), with: .color(.primary.opacity(0.09)))
            }
            if let bytes = column.bytes {
                let height = max(1, plot.height * Double(bytes.total) / maximum)
                let down = bytes.total == 0 ? height : height * Double(bytes.down) / Double(bytes.total)
                for (offset, size, color) in [(0.0, down, download), (down, height - down, upload)] where size > 0 {
                    let box = CGRect(x: x - width / 2, y: plot.maxY - offset - size,
                                     width: width, height: max(0.6, size - 0.65))
                    let fill = Gradient(colors: [color, color.opacity(0.78)])
                    let path = Path(roundedRect: box, cornerRadius: min(2.4, size / 2))
                    context.fill(path, with: .linearGradient(fill, startPoint: CGPoint(x: x, y: box.minY),
                                                             endPoint: CGPoint(x: x, y: box.maxY)))
                }
            }
            if column.partial {
                let point = CGRect(x: x - 2, y: plot.maxY + 2, width: 4, height: 4)
                context.fill(Path(ellipseIn: point), with: .color(.secondary))
            }
        }
    }

    private func detail(_ column: TrafficColumn) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title(column)).fontWeight(.semibold)
            if let bytes = column.bytes {
                ForEach([true, false], id: \.self) { down in
                    HStack {
                        Image(systemName: down ? "arrow.down" : "arrow.up").foregroundStyle(down ? download : upload)
                        Text(down ? L("下载") : L("上传"))
                        Spacer()
                        Text(TrafficSize(Double(down ? bytes.down : bytes.up)).label).monospacedDigit()
                    }
                }
            } else {
                Text(L("无记录")).foregroundStyle(.secondary)
            }
            if column.partial { Text(L("部分时段缺少数据")).foregroundStyle(.secondary) }
        }
        .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func stamp(_ date: Date, time: Bool) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.month, .day, .hour, .minute], from: date)
        if time { return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0) }
        return "\(parts.month ?? 0)/\(parts.day ?? 0)"
    }

    private func title(_ column: TrafficColumn) -> String {
        let start = column.interval.start
        let day = stamp(start, time: false)
        return report.period == .month ? day
            : day + "   " + stamp(start, time: true) + " – " + stamp(column.interval.end, time: true)
    }

    private func amounts(_ bytes: TrafficBytes) -> String {
        L("下载") + " " + TrafficSize(Double(bytes.down)).label + ", "
            + L("上传") + " " + TrafficSize(Double(bytes.up)).label
    }

    private func summary(_ column: TrafficColumn) -> String {
        title(column) + ", " + (column.bytes.map(amounts) ?? L("无记录"))
            + (column.partial ? ", " + L("部分时段缺少数据") : "")
    }
}
