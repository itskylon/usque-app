import SwiftUI

struct AccountTabs: View {
    @ObservedObject var store: Store
    @State private var endpoints = false
    var body: some View {
        Picker("", selection: $endpoints) {
            Text(L("WARP 账号")).tag(false)
            Text(L("WARP 接入端点")).tag(true)
        }.labelsHidden().pickerStyle(.segmented).frame(width: 330)
        .onChange(of: store.enrollmentRequest) { if $0 != nil { endpoints = false } }
        #if UI_CHECK
        if store.endpointPreview != nil { EndpointPage(store: store) } else { Accounts(store: store) }
        #else
        if endpoints { EndpointPage(store: store) } else { Accounts(store: store) }
        #endif
    }
}

struct RouteTabs: View {
    @ObservedObject var store: Store
    @State private var tab = 0
    var body: some View {
        #if UI_CHECK
        let selection = store.policies.library.snapshot.groups.isEmpty ? $tab : Binding.constant(2)
        #else
        let selection = $tab
        #endif
        Picker("", selection: selection) {
            Text(L("本地规则")).tag(0)
            Text(L("分组规则")).tag(1)
            Text(L("路由优先级")).tag(2)
        }.labelsHidden().pickerStyle(.segmented).frame(width: 432)
        switch selection.wrappedValue {
        case 1: PolicyPages(center: store.policies, page: .routing)
        case 2: PriorityPage(center: store.policies)
        default: RoutingPage(store: store)
        }
    }
}

private struct FeedDraft: Identifiable {
    let id = UUID()
    var feed: NodeFeed?
}

struct PolicyPages: View {
    @Environment(\.windowTier) private var tier
    @ObservedObject var center: PolicyCenter
    let page: SectionID
    @State private var importing = false
    @State private var includeNodes = false
    @State private var draft: FeedDraft?
    @State private var removing: NodeFeed?
    @State private var search = ""
    @State private var kind = ""
    @State private var fastest = false
    @State private var available = false
    private var snapshot: PolicySnapshot { center.library.snapshot }

    var body: some View {
        VStack(spacing: 14) {
            if !center.notice.isEmpty {
                Label(L(center.notice), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
            }
            if page != .nodes {
                Panel(page == .subscriptions ? L("导入策略组与规则") : L("策略入口")) {
                    if page != .subscriptions {
                        Line("HTTP / SOCKS5", "point.3.connected.trianglepath.dotted",
                             note: center.active ? "127.0.0.1:1090" : L("打开系统代理即可启用分流。")) {
                            Text(center.active ? L("监听中") : L("未监听")).foregroundStyle(.secondary)
                        }
                        if center.active && center.ports == PolicyPorts() && !snapshot.groups.isEmpty {
                            Label(L("当前 WARP 未就绪，公司请求将被阻止。"), systemImage: "lock.fill")
                                .font(.callout).foregroundStyle(.orange).padding(.bottom, 8)
                        }
                        Divider()
                    }
                    Line("Surge", "square.stack.3d.up", note: summary) {
                        if center.busy { ProgressView().controlSize(.small) }
                        Button(center.library.imported == nil ? L("导入 Surge") : L("同步 Surge")) {
                            includeNodes = center.library.feeds.contains { $0.url == nil }
                            importing = true
                        }.disabled(center.busy)
                    }
                    if snapshot.skipped > 0 {
                        Text(String(format: L("跳过 %@ 条不支持的规则"), String(snapshot.skipped)))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            switch page {
            case .subscriptions: subscriptions
            case .nodes: nodes
            case .groups: groups
            case .routing: rules
            default: EmptyView()
            }
        }
        .disabled(center.busy && center.testing.isEmpty)
        .sheet(isPresented: $importing) {
            VStack(alignment: .leading, spacing: 15) {
                Label(L("导入策略组与规则"), systemImage: "square.stack.3d.up").font(.title2.bold())
                Text(L("仅导入本机快照，不修改 Surge。再次同步会覆盖手动选择。"))
                Toggle(L("同时导入代理节点"), isOn: $includeNodes)
                Text(L("订阅链接和节点凭据只保存在本机，请仅导入可信来源。")).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button(L("取消")) { importing = false }.keyboardShortcut(.cancelAction)
                    Button(L("导入")) {
                        importing = false
                        Task { await center.syncSurge(includeNodes: includeNodes) }
                    }.keyboardShortcut(.defaultAction)
                }
            }.padding(24).frame(width: 445)
        }
        .sheet(item: $draft) { item in NodeFeedEditor(center: center, feed: item.feed) }
        .alert(L("移除订阅"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { feed in
            Button(L("取消"), role: .cancel) {}
            Button(L("移除订阅"), role: .destructive) { Task { await center.remove(feed) } }
        } message: { feed in Text(feed.name + "\n" + L("移除后，依赖这些节点的策略可能不可用。")) }
    }

    private var summary: String {
        guard let date = center.library.imported else { return L("从 Surge 导入策略组后即可启用分流。") }
        return [L("策略分组") + "  \(snapshot.groups.count)", L("规则条数") + "  \(snapshot.rules.count)",
                date.formatted(.dateTime.locale(AppLanguage.current.locale).month().day().hour().minute())].joined(separator: "   ·   ")
    }

    private var subscriptions: some View {
        Group {
            Panel(L("订阅来源")) {
                ForEach(center.library.feeds) { feed in
                    Line(feed.name, "antenna.radiowaves.left.and.right",
                         note: "\(feed.nodes.count) " + L("节点") + "  ·  " + (feed.daily ? L("每天更新") : L("手动")) +
                            "  ·  " + feed.updated.formatted(.dateTime.locale(AppLanguage.current.locale).month().day().hour().minute())) {
                        Button(L("刷新")) {
                            if feed.url == nil { includeNodes = true; importing = true }
                            else { Task { await center.refresh(feed) } }
                        }
                        if feed.url != nil { Button(L("编辑")) { draft = FeedDraft(feed: feed) } }
                        Button(role: .destructive) { removing = feed } label: { Image(systemName: "trash") }
                            .help(L("移除订阅"))
                    }
                    Divider()
                }
                Line(center.library.feeds.isEmpty ? L("尚未添加订阅") : L("添加节点订阅"),
                     note: L("支持 Clash、Surge、节点链接及 Base64 订阅，自动识别格式。")) {
                    Button { draft = FeedDraft() } label: { Label(L("添加订阅"), systemImage: "plus") }
                        .buttonStyle(.borderedProminent)
                }
                if center.library.feeds.count > 1 {
                    Text(L("同名节点优先使用列表中靠前的订阅。")).font(.caption).foregroundStyle(.secondary)
                }
            }
        }.disabled(center.busy)
    }

    private func matches(_ label: String) -> Bool { search.isEmpty || label.localizedCaseInsensitiveContains(search) }
    private var nodes: some View {
        let all = center.library.nodes
        let types = Set(all.map(\.type)).sorted()
        let filtered = all.filter { node in
            (kind.isEmpty || kind == node.type) && matches(node.name) && (!available || (center.accepts(node) && (center.latency[node.name] ?? 0) >= 0))
        }
        let list = fastest ? filtered.sorted { rank($0) < rank($1) } : filtered
        return Group {
            Panel(L("代理节点") + "  ·  \(list.count) / \(all.count)") {
                tier.row {
                    HStack {
                        TextField(L("搜索节点"), text: $search).textFieldStyle(.roundedBorder)
                        Picker("", selection: $kind) {
                            Text(L("全部协议")).tag("")
                            ForEach(types, id: \.self) { Text($0.uppercased()).tag($0) }
                        }.labelsHidden().frame(width: 120)
                    }
                    HStack {
                        Toggle(L("仅显示可用节点"), isOn: $available)
                        Toggle(L("延迟优先"), isOn: $fastest)
                        Button(L("测试全部")) { Task { await center.measure() } }
                            .disabled(center.busy || center.supported.isEmpty)
                    }
                }.padding(.vertical, 6)
                Text(L("通过节点访问 www.gstatic.com，启用分流后每 10 分钟测速一次。"))
                    .font(.caption).foregroundStyle(.secondary).padding(.bottom, 8)
                LazyVStack(spacing: 0) {
                    ForEach(list) { node in
                        Divider()
                        HStack(spacing: 12) {
                            tier.row(spacing: tier == .compact ? 3 : 12) {
                                Text(node.type.uppercased()).font(.caption.bold()).foregroundStyle(Color.accentColor)
                                    .frame(width: 68, height: 21).background(Color.accentColor.opacity(0.09), in: Capsule())
                                Text(node.name).lineLimit(1).truncationMode(.middle).help(node.name)
                            }
                            Spacer()
                            if !center.accepts(node) {
                                Text(L("不支持")).foregroundStyle(.secondary)
                            } else {
                                if center.testing.contains(node.name) { ProgressView().controlSize(.small) }
                                else if let ms = center.latency[node.name] {
                                    Text(ms < 0 ? L("超时") : "\(ms) ms").monospacedDigit()
                                        .foregroundStyle(ms < 0 ? Color.red : ms > 500 ? .orange : .green)
                                } else { Text(L("未测试")).foregroundStyle(.secondary) }
                                Button(L("测速")) { Task { await center.measure(node.name) } }.disabled(center.busy)
                            }
                        }.frame(height: tier == .compact ? 54 : 42)
                    }
                }
                if list.isEmpty { Text(L("尚无匹配项")).foregroundStyle(.secondary).padding(.vertical) }
            }
        }
    }

    private func rank(_ node: ProxyNode) -> Int {
        guard let value = center.latency[node.id], value > 0 else { return .max }
        return value
    }

    @ViewBuilder private var groups: some View {
        ChainPanel(center: center)
        if !snapshot.groups.isEmpty {
            let resolved = center.routes
            let additional = center.additionalNodes
            let chains = center.chains
            let targets = Set(chains.map(\.target))
            let unavailable = Set(chains.filter { center.chainProblem($0) != nil }.map(\.target))
            let filtered = snapshot.groups.filter { matches($0.name) }
            TextField(L("搜索策略组"), text: $search).textFieldStyle(.roundedBorder)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 330), spacing: 12)], spacing: 12) {
                ForEach(filtered) { group in
                    let warp = group.name == "KNGROUP"
                    let current = resolved[group.name]?.first ?? "REJECT"
                    let manual = group.type == "select" && !warp
                    let missing = (current == "REJECT" && group.selected != "REJECT") || unavailable.contains(current)
                    Panel(group.name) {
                        HStack {
                            Text(manual || center.fixedNodes[group.name] != nil ? L("手动选择") :
                                    warp || group.type == "fallback" ? L("故障切换") : L("自动测速")).foregroundStyle(.secondary)
                            Spacer()
                            if manual {
                                Menu {
                                    ForEach(group.options.filter { !targets.contains($0) }, id: \.self) { option in
                                        Button {
                                            Task { await center.choose(group, option) }
                                        } label: {
                                            if option == group.selected { Label(center.outletTitle(option), systemImage: "checkmark") }
                                            else { Text(center.outletTitle(option)) }
                                        }.disabled(resolved[option] == nil)
                                    }
                                    if !chains.isEmpty && !group.isClaude {
                                        Divider()
                                        Menu(L("代理链")) {
                                            ForEach(chains) { chain in
                                                Button {
                                                    Task { await center.choose(group, chain.target) }
                                                } label: {
                                                    if group.selected == chain.target { Label(chain.name, systemImage: "checkmark") }
                                                    else { Text(chain.name) }
                                                }.disabled(unavailable.contains(chain.target) || chain.hops.contains(group.name))
                                            }
                                        }
                                    }
                                    let extras = additional.filter { !group.options.contains($0) }
                                    if !extras.isEmpty {
                                        Divider()
                                        Menu(L("订阅来源")) {
                                            ForEach(extras, id: \.self) { name in
                                                Button(name) { Task { await center.choose(group, name) } }
                                            }
                                        }
                                    }
                                } label: { Text(center.outletTitle(group.selected).orDash).lineLimit(1).truncationMode(.middle) }
                                .frame(maxWidth: 210).disabled(center.busy).help(center.outletTitle(group.selected))
                            } else {
                                Text(warp ? L("内部 WARP") : "\(group.options.count) " + L("组内策略")).fontWeight(.medium)
                            }
                        }.frame(height: 26)
                        Divider().padding(.vertical, 7)
                        HStack {
                            Image(systemName: warp ? "lock.shield.fill" : "arrow.turn.down.right")
                            Text(missing ? L("未匹配节点") : center.outletTitle(current)).lineLimit(1)
                                .truncationMode(.middle).help(center.outletTitle(current))
                            Spacer()
                            if let ms = center.latency[current], ms >= 0 { Text("\(ms) ms").monospacedDigit() }
                        }.font(.callout).foregroundStyle(missing ? OutletTint.failed : OutletTint.color(for: current))
                    }
                }
            }
        }
    }

    private var rules: some View {
        let list = snapshot.rules.filter { matches($0.type) || matches($0.value) || matches(center.outletTitle($0.target)) }
        return Panel(L("规则匹配") + "  ·  \(list.count)") {
            TextField(L("搜索规则或策略"), text: $search).textFieldStyle(.roundedBorder).padding(.bottom, 10)
            LazyVStack(spacing: 0) {
                ForEach(list.indices, id: \.self) { index in
                    let rule = list[index]
                    Divider()
                    HStack {
                        tier.row(spacing: tier == .compact ? 3 : 8) {
                            Text(rule.type).font(.caption.monospaced()).foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
                            Text(rule.value).lineLimit(1).truncationMode(.middle).help(rule.value)
                        }
                        Spacer()
                        Text(center.outletTitle(rule.target)).lineLimit(1).truncationMode(.middle)
                            .help(center.outletTitle(rule.target)).foregroundStyle(OutletTint.color(for: rule.target))
                    }.frame(height: tier == .compact ? 48 : 33)
                }
            }
        }
    }
}

private struct NodeFeedEditor: View {
    @ObservedObject var center: PolicyCenter
    let feed: NodeFeed?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var daily = true
    @State private var attempted = false
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(feed == nil ? L("添加节点订阅") : L("编辑订阅")).font(.title2.bold())
            Text(L("支持 Clash、Surge、节点链接及 Base64 订阅，自动识别格式。")).foregroundStyle(.secondary)
            TextField(L("订阅名称"), text: $name)
            SecureField("https://…", text: $url)
            Toggle(L("每天更新"), isOn: $daily)
            Text(L("订阅链接和节点凭据只保存在本机，请仅导入可信来源。")).font(.callout).foregroundStyle(.secondary)
            if attempted && !center.notice.isEmpty { Text(L(center.notice)).foregroundStyle(.red) }
            HStack {
                if center.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("添加并更新")) {
                    guard let address = URL(string: url) else { return }
                    attempted = true
                    Task {
                        await center.subscribe(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                               url: address, daily: daily, replacing: feed?.id)
                        if center.notice.isEmpty { dismiss() }
                    }
                }.keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 64 ||
                              URL(string: url)?.scheme?.lowercased() != "https")
            }
        }.textFieldStyle(.roundedBorder).padding(24).frame(width: 460)
            .disabled(center.busy).interactiveDismissDisabled(center.busy)
            .onAppear { name = feed?.name ?? ""; url = feed?.url?.absoluteString ?? ""; daily = feed?.daily ?? true }
    }
}
