import SwiftUI

// ConnectionSnapshot.l4.timings. Older engines only report the last
// connect_latency_us, which may refer to an internal DNS stream.
extension Session {
    var l4Timings: L4Timings? {
        guard tunnelMode == .l4, let timings = raw.message(20)?.message(24) else { return nil }
        return L4Timings(timings)
    }
}

struct L4Timings {
    struct Stage {
        let samples: UInt64
        let firstUS: Double
        let latestUS: Double
        let maxUS: Double
        let averageUS: Double

        init?(_ value: Wire?) {
            guard let value, value.int(1) != 0 else { return nil }
            func unsigned(_ field: Int) -> UInt64 { UInt64(truncatingIfNeeded: value.int(field)) }
            samples = unsigned(1)
            firstUS = Double(unsigned(2))
            latestUS = Double(unsigned(3))
            maxUS = Double(unsigned(4))
            averageUS = Double(unsigned(5)) / Double(samples)
        }
    }

    let dns: Stage?
    let queue: Stage?
    let connect: Stage?

    init(_ timings: Wire) {
        dns = Stage(timings.message(1))
        queue = Stage(timings.message(2))
        connect = Stage(timings.message(3))
    }
}

struct L4TimingPanel: View {
    let timings: L4Timings

    var body: some View {
        Panel(L("L4 TCP 建连耗时")) {
            Grid(alignment: .trailing, horizontalSpacing: 20, verticalSpacing: 10) {
                GridRow {
                    Text(L("阶段")).gridColumnAlignment(.leading)
                    Text(L("样本"))
                    Text(L("首次"))
                    Text(L("最近"))
                    Text(L("平均"))
                    Text(L("最长"))
                }.font(.caption).foregroundStyle(.secondary)
                Divider().gridCellUnsizedAxes(.horizontal)
                row(L("DNS 首个可用地址"), timings.dns)
                row(L("HTTP/3 发送排队"), timings.queue)
                row(L("CONNECT 确认"), timings.connect)
            }.monospacedDigit().padding(.vertical, 8)
            Text(L("各阶段分别统计成功的业务请求。在「运行概览」的「网站访问耗时」中点选网站，可查看 TLS 握手耗时。"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        }
    }

    private func row(_ name: String, _ stage: L4Timings.Stage?) -> some View {
        GridRow {
            Text(name).fontWeight(.medium).frame(maxWidth: .infinity, alignment: .leading)
            Text(String(stage?.samples ?? 0)).foregroundStyle(.secondary)
            Text(duration(stage?.firstUS))
            Text(duration(stage?.latestUS))
            Text(duration(stage?.averageUS))
            Text(duration(stage?.maxUS))
        }
    }

    private func duration(_ microseconds: Double?) -> String {
        guard let microseconds else { return "—" }
        // Queueing often takes less than one millisecond.
        if microseconds < 1000 { return String(Int(microseconds.rounded())) + " µs" }
        return (microseconds / 1000).formatted(.number.precision(.fractionLength(0...1))
            .locale(AppLanguage.current.locale)) + " ms"
    }
}
