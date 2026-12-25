import SwiftUI

struct TrafficHistoryCard: View {
    @ObservedObject var store: Store

    var overview = false

    private struct Identity: Hashable {
        let profile: String
        let engine: ObjectIdentifier?
    }

    var body: some View {
        HistoryPanel(store: store, monitor: store.monitor, profile: store.accountID, overview: overview)
            .id(Identity(profile: store.accountID, engine: store.engine.map(ObjectIdentifier.init)))
    }
}

private struct HistoryPanel: View {
    @Environment(\.windowTier) private var tier
    @ObservedObject var store: Store
    @ObservedObject var monitor: NetworkMonitor
    let profile: String
    @Environment(\.colorScheme) private var scheme
    let overview: Bool
    @State private var period: TrafficPeriod

    init(store: Store, monitor: NetworkMonitor, profile: String, overview: Bool) {
        self.store = store
        self.monitor = monitor
        self.profile = profile
        self.overview = overview
        _period = State(initialValue: overview ? .today : .week)
    }
    @State private var report: TrafficReport?
    @State private var unavailable = false
    @State private var unsupported = false
    @State private var details = false
    @State private var confirm = false
    @State private var clearing = false
    @State private var clearFailed = false
    @State private var revision = 0

    private struct Schedule: Equatable {
        let period: TrafficPeriod
        let active, connected: Bool
        let revision: Int
    }

    private var schedule: Schedule {
        Schedule(period: period, active: store.ready && monitor.visible && !clearing && !unsupported,
                 connected: store.session.connected, revision: revision)
    }

    private var visible: TrafficReport? {
        guard store.accountID == profile, period == report?.period, store.ready else { return nil }
        return report
    }

    private var values: TrafficBytes? {
        if period != .session { return visible?.bytes }
        guard store.accountID == profile, store.session.connected, let stats = store.session.raw.message(6) else { return nil }
        return TrafficBytes(down: stats.int(3), up: stats.int(2))
    }

    private var warning: String? {
        if clearFailed { return L("清空流量历史失败") }
        if unsupported { return L("当前引擎不支持流量历史") }
        if visible?.degraded == true { return L("无法保存流量历史") }
        if visible?.partial == true { return L("部分时段缺少数据") }
        return nil
    }

    private var download: Color { .trafficDownload(scheme) }
    private var upload: Color { .trafficUpload(scheme) }

    var body: some View {
        Group {
            if overview { summary } else { fullCard }
        }
        .alert(L("清空流量历史"), isPresented: $confirm) {
            Button(L("取消"), role: .cancel) { }
            Button(L("清空"), role: .destructive) { clearHistory() }
        } message: {
            Text(String(format: L("确定清空“%@”的流量历史吗？此操作无法撤销，不会重置本次连接的计数。"),
                        store.current.string(2).orDash))
        }
        #if UI_CHECK
        .onAppear {
            if overview {
                report = TrafficReport.preview(period)
                return
            }
            guard let preview = store.routePreview, store.session.connected else { return }
            period = preview.period
            if period != .session { report = TrafficReport.preview(period) }
        }
        #else
        .task(id: schedule) { await poll(schedule) }
        #endif
    }

    private var fullCard: some View {
        let shape = RoundedRectangle(cornerRadius: 17, style: .continuous)
        return VStack(alignment: .leading, spacing: 22) {
            header
            tier.row(spacing: 22) {
                measurements.frame(width: tier == .compact ? nil : 244, height: 202)
                Divider().frame(height: tier == .compact ? nil : 202)
                chart.frame(height: 202)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity)
        .background(scheme == .dark ? Color(red: 0.128, green: 0.146, blue: 0.18) : .white, in: shape)
        .overlay(shape.stroke(.primary.opacity(0.12), lineWidth: 1))
    }

    private var summary: some View {
        VStack(spacing: 7) {
            HStack(spacing: 7) {
                Button { store.showTraffic() } label: {
                    HStack(spacing: 5) {
                        Text(L("流量统计")).font(.system(size: 14, weight: .semibold))
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                }.buttonStyle(.plain).help(L("仅统计当前账号经 Usque 处理的流量，历史保存在本机 90 天。"))
                Spacer(minLength: 0)
                if let warning {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help(warning)
                        .accessibilityLabel(warning)
                }
                Text(values.map { TrafficSize(Double($0.total)).label } ?? "—")
                    .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                Picker(L("流量统计"), selection: $period) {
                    Text(TrafficPeriod.today.title).tag(TrafficPeriod.today)
                    Text(TrafficPeriod.month.title).tag(TrafficPeriod.month)
                }.labelsHidden().pickerStyle(.segmented).controlSize(.small).fixedSize().disabled(unsupported)
            }.lineLimit(1).minimumScaleFactor(0.74)
            if unsupported {
                Text(L("当前引擎不支持流量历史")).foregroundStyle(.secondary).frame(maxHeight: .infinity)
            } else if let visible, visible.bytes != nil {
                TrafficColumns(report: visible, download: .blue, upload: .purple).id(period)
            } else {
                chart.frame(maxHeight: .infinity)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 9) {
            Text(L("流量统计")).font(.system(size: 18, weight: .semibold)).fixedSize()
            Button { details = true } label: {
                Image(systemName: "info.circle").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(L("仅统计当前账号经 Usque 处理的流量，历史保存在本机 90 天。"))
            .accessibilityLabel(L("流量统计"))
            .popover(isPresented: $details) { information }
            if let warning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).help(warning)
            } else if period == .session {
                Text(L("最近 60 秒")).font(.caption).foregroundStyle(.secondary)
            } else if let first = visible?.columns.first, let last = visible?.columns.last {
                let format = Date.FormatStyle.dateTime.month().day().locale(AppLanguage.current.locale)
                let start = first.interval.start.formatted(format)
                let end = last.interval.start.formatted(format)
                Text(verbatim: start == end ? start : start + " – " + end)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Picker(L("时间范围"), selection: $period) {
                ForEach(TrafficPeriod.allCases, id: \.self) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 276)
            .disabled(unsupported || clearing)
        }
    }

    private var information: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(store.current.string(2).orDash).font(.headline)
            Text(L("仅统计当前账号经 Usque 处理的流量，历史保存在本机 90 天。"))
            Text(L("日均流量按有记录的天数计算。"))
            if let start = report?.firstObserved {
                Text(String(format: L("自 %@ 起记录"), start.formatted(
                    .dateTime.year().month().day().hour().minute().locale(AppLanguage.current.locale))))
                    .foregroundStyle(.secondary)
            }
            if let warning {
                Label(warning, systemImage: "exclamationmark.triangle")
            }
            Divider()
            Button(role: .destructive) {
                details = false
                confirm = true
            } label: {
                Label(L("清空流量历史"), systemImage: "trash")
            }
            .disabled(clearing || store.busy || !store.ready || (report?.firstObserved == nil && report?.degraded != true))
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 270, alignment: .leading).padding(17)
    }

    private var measurements: some View {
        let data = values
        let total = data.map { TrafficSize(Double($0.total)) }
        return VStack(alignment: .leading, spacing: 0) {
            Text(L("总流量")).font(.callout).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(total?.number ?? "—")
                    .font(.system(size: 36, weight: .semibold, design: .rounded)).monospacedDigit()
                if let total { Text(total.unit).font(.system(size: 17, weight: .medium)).foregroundStyle(.secondary) }
            }
            .lineLimit(1).minimumScaleFactor(0.7).accessibilityElement(children: .combine)
            GeometryReader { frame in
                if let data, data.total > 0 {
                    HStack(spacing: 0) {
                        download.frame(width: frame.size.width * Double(data.down) / Double(data.total))
                        upload
                    }
                } else {
                    Color.secondary.opacity(0.12)
                }
            }
            .frame(height: 7).clipShape(Capsule()).padding(.top, 10).accessibilityHidden(true)
            Spacer(minLength: 8)
            metric(L("下载"), symbol: "arrow.down", amount: data?.down, total: data?.total, color: download)
            metric(L("上传"), symbol: "arrow.up", amount: data?.up, total: data?.total, color: upload)
            Divider().padding(.vertical, 8)
            if period == .session {
                metric(L("持续时间"), symbol: "clock", amount: nil, duration: data == nil ? "—" : store.session.duration)
            } else {
                metric(L("日均流量"), symbol: "clock", amount: visible?.dailyAverage)
            }
        }
    }

    private func metric(_ label: String, symbol: String, amount: Int?, total: Int? = nil,
                        color: Color = .secondary, duration: String? = nil) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
                .frame(width: 23, height: 23).foregroundStyle(color)
                .background(color.opacity(0.11), in: RoundedRectangle(cornerRadius: 7))
            Text(label).foregroundStyle(.secondary)
            if let total, let amount, total > 0 {
                Text(Double(amount) / Double(total), format: .percent.precision(.fractionLength(0)))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer(minLength: 5)
            Text(duration ?? amount.map { TrafficSize(Double($0)).label } ?? "—")
                .font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit()
        }
        .lineLimit(1).minimumScaleFactor(0.75)
        .frame(height: 32)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var chart: some View {
        if period == .session {
            let samples = store.session.connected ? Array(store.samples.suffix(60)) : []
            TrafficGraph(samples: samples, download: download, upload: upload)
                .overlay {
                    if samples.isEmpty {
                        Text(store.session.connected ? L("等待流量数据") : L("连接后显示流量"))
                            .foregroundStyle(.secondary)
                    }
                }
        } else if let visible, visible.bytes != nil {
            TrafficColumns(report: visible, download: download, upload: upload).id(period)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "chart.bar.xaxis").font(.system(size: 26, weight: .light))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
                if unavailable || !store.ready {
                    Text(L("暂时无法读取流量历史")).foregroundStyle(.secondary)
                } else if visible != nil {
                    Text(L("无记录")).foregroundStyle(.secondary)
                } else {
                    #if UI_CHECK
                    Text(L("无记录")).foregroundStyle(.secondary)
                    #else
                    ProgressView().controlSize(.small)
                    #endif
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    @MainActor private func poll(_ key: Schedule) async {
        guard key.active, key.period != .session, let engine = store.engine else { return }
        unavailable = false
        while !Task.isCancelled {
            do {
                let result = try await TrafficReport.load(engine: engine, profile: profile, period: key.period)
                guard !Task.isCancelled, key == schedule, engine === store.engine, profile == store.accountID else { return }
                report = result
                unavailable = false
            } catch {
                guard !Task.isCancelled, key == schedule, engine === store.engine, profile == store.accountID else { return }
                report = nil
                // Older engines don't recognize the history request. Never show
                // their live session counts under a historical period.
                if case EngineError.rejected("INVALID_ARGUMENT") = error, !store.busy, !store.starting {
                    unsupported = true
                    if !overview { period = .session }
                    return
                }
                unavailable = true
            }
            try? await Task.sleep(nanoseconds: key.connected ? 15_000_000_000 : 60_000_000_000)
        }
    }

    @MainActor private func clearHistory() {
        guard let engine = store.engine, store.ready, !store.busy, !clearing, profile == store.accountID else { return }
        revision += 1 // invalidate even reads which finish before SwiftUI cancels the old task
        clearing = true
        clearFailed = false
        Task {
            defer { clearing = false }
            do {
                let result = try await TrafficReport.load(engine: engine, profile: profile, period: .week, clear: true)
                guard engine === store.engine, profile == store.accountID else { return }
                report = result
            } catch {
                clearFailed = true
            }
        }
    }
}

struct TrafficSize {
    let number: String
    let unit: String

    init(_ count: Double, axisMaximum: Double? = nil) {
        let units = ["B", "KB", "MB", "GB", "TB", "PB", "EB"]
        var amount = count, maximum = axisMaximum ?? count, index = 0
        while maximum >= 1024 && index < units.count - 1 {
            amount /= 1024
            maximum /= 1024
            index += 1
        }
        unit = units[index]
        var digits = index == 0 ? 0 : 2
        if axisMaximum != nil {
            if amount >= 10 && amount.rounded() == amount { digits = 0 }
            else if index > 0 && (amount * 10).rounded() == amount * 10 { digits = 1 }
        }
        number = String(format: "%.*f", digits, amount)
    }

    var label: String { number + " " + unit }
}
