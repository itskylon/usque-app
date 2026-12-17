import SwiftUI

struct ManageSites: View {
    @ObservedObject var monitor: NetworkMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var warp = false
    @State private var original: TestSite?
    @State private var sites: [TestSite]
    @State private var interval: Int

    init(monitor: NetworkMonitor) {
        self.monitor = monitor
        _sites = State(initialValue: monitor.sites)
        _interval = State(initialValue: monitor.interval)
    }

    private var draft: TestSite? { TestSite(text, warp: warp) }
    private var issue: String? {
        if original == nil && sites.count >= 10 { return L("最多添加 10 个网站") }
        guard let draft else { return L("仅支持不含账号、查询参数和片段的 HTTPS 地址。") }
        if sites.contains(draft) && draft != original { return L("网站已存在") }
        return nil
    }

    private func edit(_ site: TestSite?) {
        original = site
        text = site?.url.absoluteString ?? ""
        warp = site?.warp ?? false
    }

    private func apply() {
        guard let draft, issue == nil else { return }
        if let original, let i = sites.firstIndex(of: original) { sites[i] = draft }
        else { sites.append(draft) }
        edit(nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("管理网站")).font(.title2.bold())
            List {
                ForEach(sites) { site in
                    HStack {
                        Text(site.title).lineLimit(1).truncationMode(.middle).help(site.url.absoluteString)
                        Spacer()
                        Text(site.warp ? "Usque-WARP" : L("系统网络")).foregroundStyle(.secondary)
                        Button { edit(site) } label: { Image(systemName: "pencil") }
                            .help(L("编辑网站")).accessibilityLabel(L("编辑网站"))
                        Button {
                            sites.removeAll { $0 == site }
                            if original == site { edit(nil) }
                        } label: { Image(systemName: "minus.circle") }
                            .help(L("删除")).accessibilityLabel(L("删除"))
                    }.buttonStyle(.borderless).padding(.vertical, 3)
                }
            }.listStyle(.inset).frame(height: 170).cornerRadius(8)
            HStack {
                TextField("https://example.com", text: $text).accessibilityLabel(L("网站地址"))
                Picker(L("测速路径"), selection: $warp) {
                    Text(L("系统网络")).tag(false)
                    Text("Usque-WARP").tag(true)
                }.labelsHidden().frame(width: 145)
                Button(original == nil ? L("添加") : L("修改网站"), action: apply).disabled(issue != nil)
                if original != nil { Button { edit(nil) } label: { Image(systemName: "xmark") }.help(L("取消")) }
            }
            if let issue {
                Text(issue).font(.caption).foregroundColor(text.isEmpty ? .secondary : .orange)
            }
            if warp { Text(L("仅通过当前 Usque 本地代理访问，不可用时停止测试。")).font(.caption).foregroundStyle(.secondary) }
            Divider()
            Picker(L("自动刷新"), selection: $interval) {
                ForEach(NetworkMonitor.intervals, id: \.self) { value in
                    Text(value == 0 ? L("手动") : "\(value) s").tag(value)
                }
            }.pickerStyle(.segmented)
            Text(L("仅在运行概览可见时自动发送 HTTPS HEAD 请求。")).font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("保存")) {
                    if !text.isEmpty { apply() }
                    monitor.interval = interval
                    monitor.replace(sites)
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled((!text.isEmpty || original != nil) && issue != nil)
            }
        }.padding(24).frame(width: 566)
    }
}

struct TimingDetails: View {
    @ObservedObject var monitor: NetworkMonitor
    let site: TestSite
    var onPath: ((TestSite) -> Void)?
    @Environment(\.dismiss) private var dismiss
    private var samples: [SiteResult] { monitor.history[site] ?? [] }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(site.title).font(.title2.bold()).lineLimit(2).textSelection(.enabled)
            if let last = samples.last {
                let sample = last.timing
                LabeledContent(L("测速路径"), value: site.route(last))
                if last.prediction != nil {
                    Text(L("按 Surge 规则推算，实际出口可能不同。")).font(.caption).foregroundStyle(.secondary)
                }
                LabeledContent(L("测试时间"), value: sample.date.formatted(.dateTime.year().month().day().hour().minute().second().locale(AppLanguage.current.locale)))
                Divider()
                HStack {
                    metric("DNS", ms(sample.dnsMS))
                    metric("TCP", ms(sample.tcpMS))
                    metric("TLS", ms(sample.tlsMS))
                    metric(L("首字节"), ms(sample.ttfbMS))
                    metric("HTTP", sample.status.map(String.init) ?? "—")
                }
                if let error = sample.failure {
                    Label(error, systemImage: "exclamationmark.circle").foregroundColor(.orange)
                }
                Text(L("首字节耗时包含建连时间，不跟随重定向。")).font(.caption).foregroundStyle(.secondary)
                Text(L("最近记录")).font(.headline)
                HStack(alignment: .bottom, spacing: 5) {
                    let peak = max(1, samples.compactMap { $0.timing.ttfbMS }.max() ?? 1)
                    ForEach(0..<20, id: \.self) { index in
                        let entry = index < samples.count ? samples[index].timing : nil
                        historyBar(entry, peak: peak)
                    }
                }.frame(height: 72, alignment: .bottom)
                Text(L("仅保留本次运行的最近 20 次结果。")).font(.caption).foregroundStyle(.secondary)
            } else { Text(L("暂无数据")).foregroundStyle(.secondary) }
            HStack {
                if let onPath {
                    Button {
                        dismiss()
                        onPath(site)
                    } label: { Label(L("查看路径"), systemImage: "map") }
                        .help(L("通过当前 Usque 连接发送 HTTPS HEAD 请求，不跟随重定向。"))
                }
                Spacer()
                Button(L("完成")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 520)
    }

    private func historyBar(_ entry: WebTiming?, peak: Double) -> some View {
        let height = max(4, 70 * (entry?.ttfbMS ?? 0) / peak)
        let tooltip = entry.map { sample in
            let time = sample.date.formatted(.dateTime.hour().minute().second().locale(AppLanguage.current.locale))
            return time + " · " + (sample.failure ?? ms(sample.ttfbMS))
        } ?? ""
        return RoundedRectangle(cornerRadius: 3)
            .fill(entry?.tint ?? Color.secondary.opacity(0.15))
            .frame(height: height)
            .help(tooltip)
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.headline).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
