import SwiftUI

private extension EndpointTier {
    var label: String {
        switch self {
        case .free: return "WARP"
        case .plus: return "WARP+"
        case .zeroTrust: return "Zero Trust"
        }
    }
}

private extension EndpointRefresh {
    var label: String {
        switch self {
        case .off: return L("手动")
        case .daily: return L("每天")
        case .weekly: return L("每周")
        }
    }
}

private extension WarpEndpoint {
    var address: String {
        guard let port else { return host }
        return (host.contains(":") ? "[\(host)]" : host) + ":\(port)"
    }
}

private func subscriptionError(_ error: Error) -> String {
    guard case EngineError.rejected(let code) = error else { return error.localizedDescription }
    switch code {
    case "SUBSCRIPTION_INVALID_URL": return L("请使用有效的 HTTPS 订阅地址。")
    case "SUBSCRIPTION_INVALID_BODY", "SUBSCRIPTION_EMPTY": return L("订阅中没有有效的 WARP 端点。")
    case "SUBSCRIPTION_NETWORK", "SUBSCRIPTION_TIMEOUT", "SUBSCRIPTION_HTTP_ERROR":
        return L("订阅更新失败，请检查地址和网络。")
    case "SUBSCRIPTION_PROTECTED_PATH_UNAVAILABLE": return L("当前连接无法安全地下载订阅，请稍后重试。")
    case "SUBSCRIPTION_TIER_MISMATCH": return L("账号类型不匹配")
    case "SUBSCRIPTION_VERIFY_ACCOUNT": return L("请先检查账号注册状态。")
    case "SUBSCRIPTION_STALE_REVISION", "SUBSCRIPTION_NOT_FOUND", "SUBSCRIPTION_ENDPOINT_NOT_FOUND":
        return L("订阅内容已变更，请刷新后重试。")
    default: return error.localizedDescription
    }
}

private struct FeedEditor: Identifiable {
    let id = UUID()
    let source: EndpointSource?
}

struct EndpointPage: View {
    @ObservedObject var store: Store
    @State private var catalog: EndpointCatalog?
    @State private var selectedID: String?
    @State private var search = ""
    @State private var loadError: String?
    @State private var editor: FeedEditor?
    @State private var editorError: String?
    @State private var confirmation: EndpointCommand?
    @State private var retry = 0

    private var canRead: Bool { store.ready && !store.starting && store.caps.int(60) == 1 }

    var body: some View {
        VStack(spacing: 14) {
            if store.ready && !store.starting && !canRead {
                Text(L("当前引擎不支持端点订阅。"))
            } else if let loadError {
                Line(L("读取订阅失败"), "exclamationmark.triangle", note: loadError) {
                    Button(L("重试")) { retry += 1 }
                }
            } else if let catalog, catalog.activeAccountID == store.accountID {
                summary(catalog)
                if catalog.subscriptions.isEmpty {
                    empty
                } else if let source = catalog.subscriptions.first(where: { $0.id == (selectedID ?? catalog.activeSubscriptionID) }) ?? catalog.subscriptions.first {
                    sourcePanel(catalog, source)
                }
            } else if store.engine == nil && !store.starting {
                Text(EngineError.unavailable.localizedDescription)
            } else {
                ProgressView().padding()
            }
        }
        .disabled(store.busy || !canRead)
        .task(id: "\(store.accountID)/\(canRead)/\(store.busy)/\(retry)") {
            guard canRead, !store.busy, let engine = store.engine else { return }
            #if UI_CHECK
            if let fixture = store.endpointPreview { catalog = fixture; return }
            #endif
            if catalog?.activeAccountID != store.accountID {
                selectedID = nil
                search = ""
                catalog = nil
                editor = nil
                confirmation = nil
            }
            loadError = nil
            do {
                let updated = try await EndpointCatalog.run(.list, on: engine)
                guard !Task.isCancelled else { return }
                guard updated.activeAccountID == store.accountID else { throw EngineError.rejected("SUBSCRIPTION_STALE_REVISION") }
                catalog = updated
                if !updated.refreshingIDs.isEmpty {
                    try await Task.sleep(for: .seconds(2))
                    retry += 1
                }
            } catch {
                if !Task.isCancelled { loadError = subscriptionError(error) }
            }
        }
        .sheet(item: $editor) { draft in
            EndpointEditor(store: store, source: draft.source, tier: catalog?.activeAccountTier,
                           error: $editorError, submit: execute)
        }
        .alert(alertTitle, isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
               presenting: confirmation) { command in
            if case .delete = command {
                Button(L("删除"), role: .destructive) { execute(command) }
            } else {
                Button(L("确认切换")) { execute(command) }
            }
            Button(L("取消"), role: .cancel) {}
        } message: { command in
            switch command {
            case .delete: Text(L("删除后将移除本机保存的订阅及其端点。"))
            case .deactivate: Text(L("将取消当前订阅端点，保留订阅源。") + "\n" + L("更改接入端点可能会重新连接 WARP。"))
            case let .select(source, endpoint, _):
                Text(endpoint.address + "\n" + (source.accountTier == .zeroTrust
                     ? L("仅使用组织认可的端点。更改可能导致 Zero Trust 连接中断。") : L("更改接入端点可能会重新连接 WARP。")))
            default: EmptyView()
            }
        }
    }

    private var alertTitle: String {
        switch confirmation {
        case .delete(let source): return String(format: L("删除订阅“%@”？"), source.name)
        case .deactivate: return L("恢复默认接入？")
        default: return L("切换接入端点？")
        }
    }

    private func summary(_ data: EndpointCatalog) -> some View {
        let active = data.subscriptions.first { $0.id == data.activeSubscriptionID }
        let current = active?.endpoints.first { $0.id == data.activeEndpointID } ?? active?.retainedMissingEndpoint
        return Panel(L("WARP 接入端点")) {
            Line(data.activeSubscriptionID == nil ? L("默认接入") : current?.address ?? "—",
                 "antenna.radiowaves.left.and.right",
                 note: [store.current.string(2), data.activeAccountTier?.label, active?.name].compactMap { $0 }.joined(separator: " · ")) {
                if data.activeSubscriptionID != nil {
                    Button(L("还原默认")) { confirmation = .deactivate }
                }
                if !data.subscriptions.isEmpty { addButton }
            }
            Divider().padding(.vertical, 7)
            Text(L("使用指定端点连接 Cloudflare，出口地区由 WARP 决定。")).font(.callout).foregroundStyle(.secondary)
        }
    }

    private var addButton: some View {
        Button { editorError = nil; editor = FeedEditor(source: nil) } label: {
            Label(L("添加订阅"), systemImage: "plus")
        }.buttonStyle(.borderedProminent)
    }

    private var empty: some View {
        Panel(L("订阅源")) {
            VStack(spacing: 12) {
                Image(systemName: "square.and.arrow.down").font(.system(size: 28)).foregroundStyle(Color.accentColor)
                    .frame(width: 60, height: 60).background(Color.accentColor.opacity(0.10), in: Circle())
                Text(L("暂未添加订阅")).font(.title3.weight(.semibold))
                Text(L("添加 HTTPS 订阅，获取适用于当前账号的 WARP 接入端点。")).foregroundStyle(.secondary)
                addButton.controlSize(.large).padding(.top, 4)
            }.frame(maxWidth: .infinity).padding(.vertical, 35)
        }
    }

    private func sourcePanel(_ data: EndpointCatalog, _ source: EndpointSource) -> some View {
        let bound = data.activeSubscriptionID == source.id
        let refreshing = data.refreshingIDs.contains(source.id)
        let updated = source.lastRefreshed.map { L("上次更新") + " " + $0.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: AppLanguage.current.locale)) } ?? L("尚未更新")
        let selection = Binding(get: { source.id }, set: { selectedID = $0; search = "" })
        return Panel(L("订阅源")) {
            HStack {
                Picker(L("订阅源"), selection: selection) {
                    ForEach(data.subscriptions) { item in
                        Text(item.name + " · " + item.accountTier.label).tag(item.id)
                    }
                }.labelsHidden().frame(maxWidth: 310, alignment: .leading)
                Spacer()
                Button { execute(.refresh(source)) } label: {
                    Label(refreshing ? L("正在更新…") : L("更新订阅"), systemImage: "arrow.clockwise")
                }.disabled(refreshing)
                Menu {
                    Button(L("编辑订阅")) { editorError = nil; editor = FeedEditor(source: source) }
                    Button(L("删除订阅"), role: .destructive) { confirmation = .delete(source) }
                } label: { Image(systemName: "ellipsis") }.fixedSize().disabled(bound || refreshing)
                    .help(bound ? L("请先还原默认接入，再编辑或删除当前订阅。") : L("编辑订阅"))
            }.padding(.vertical, 5)
            Text([URL(string: source.url)?.host, updated, L("自动更新") + " · " + source.autoRefresh.label]
                .compactMap { $0 }.joined(separator: "   ·   ")).font(.caption).foregroundStyle(.secondary)
            if source.lastRefreshError != nil { warning(L("订阅更新失败，请检查地址和网络。")) }
            if source.skippedLineCount > 0 { warning(String(format: L("已跳过 %@ 行"), String(source.skippedLineCount))) }
            if data.activeAccountTier == nil { warning(L("请先检查账号注册状态。")) }
            else if source.accountTier != data.activeAccountTier { warning(L("账号类型不匹配")) }
            Divider().padding(.vertical, 12)
            EndpointRows(source: source, selected: bound ? data.activeEndpointID : nil,
                         compatible: source.accountTier == data.activeAccountTier, search: $search,
                         pin: { execute(.pin(source, $0, !$0.pinned)) },
                         choose: { confirmation = .select(source, $0, acknowledged: true) })
        }
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange).padding(.top, 5)
    }

    private func execute(_ command: EndpointCommand) {
        guard canRead, catalog?.activeAccountID == store.accountID else { return }
        editorError = nil
        store.perform { engine in
            do {
                // Recheck the account and source after the confirmation dialog.
                switch command {
                case .select, .deactivate:
                    let latest = try await EndpointCatalog.run(.list, on: engine)
                    guard latest.activeAccountID == catalog?.activeAccountID,
                          latest.activeSubscriptionID == catalog?.activeSubscriptionID,
                          latest.activeEndpointID == catalog?.activeEndpointID else {
                        throw EngineError.rejected("SUBSCRIPTION_STALE_REVISION")
                    }
                    if case .select(let source, _, _) = command,
                       !latest.subscriptions.contains(where: { $0.id == source.id && $0.revision == source.revision && $0.accountTier == latest.activeAccountTier }) {
                        throw EngineError.rejected("SUBSCRIPTION_STALE_REVISION")
                    }
                default: break
                }
                let result = try await EndpointCatalog.run(command, on: engine)
                if case .add = command {
                    selectedID = result.subscriptions.first { item in
                        catalog?.subscriptions.contains(where: { $0.id == item.id }) != true
                    }?.id
                    search = ""
                } else if case .delete = command {
                    selectedID = nil
                    search = ""
                }
                catalog = result
                editor = nil
                switch result.applyStatus {
                case "deferred": store.message(L("已保存，重新连接后生效。"))
                case "failed", "unknown": store.message(L("未应用，请检查连接状态。"), error: true)
                default: break
                }
            } catch {
                let message = subscriptionError(error)
                if editor != nil { editorError = message }
                else { store.message(message, error: true) }
            }
        }
    }
}

private struct EndpointRows: View {
    @Environment(\.windowTier) private var tier
    let source: EndpointSource
    let selected: String?
    let compatible: Bool
    @Binding var search: String
    let pin: (WarpEndpoint) -> Void
    let choose: (WarpEndpoint) -> Void

    private var matches: [WarpEndpoint] {
        let all = (source.retainedMissingEndpoint.map { [$0] } ?? []) + source.endpoints
        return all.filter { search.isEmpty || $0.address.localizedCaseInsensitiveContains(search) || $0.note.localizedCaseInsensitiveContains(search) }
            .sorted { $0.pinned && !$1.pinned }
    }

    var body: some View {
        HStack {
            Text(String(format: L("共 %@ 个端点"), String(source.endpoints.count))).fontWeight(.medium)
            Spacer()
            TextField(L("搜索地址或备注"), text: $search).textFieldStyle(.roundedBorder).frame(width: 220)
        }.padding(.bottom, 6)
        let items = matches
        if items.isEmpty {
            Text(search.isEmpty ? L("暂无可用端点") : L("未找到匹配的端点")).foregroundStyle(.secondary).padding(.vertical, 16)
        }
        LazyVStack(spacing: 0) {
            ForEach(items) { endpoint in
                Divider()
                row(endpoint)
            }
        }
    }

    private func row(_ endpoint: WarpEndpoint) -> some View {
        let missing = source.retainedMissingEndpoint?.id == endpoint.id
        let title = endpoint.pinned ? L("取消置顶") : L("置顶")
        return HStack(spacing: 12) {
            Button { pin(endpoint) } label: {
                Image(systemName: endpoint.pinned ? "star.fill" : "star")
                    .foregroundStyle(endpoint.pinned ? Color.orange : Color.secondary)
            }.buttonStyle(.plain).help(title).accessibilityLabel(title)
            tier.row(spacing: tier == .compact ? 3 : 12) {
                Text(endpoint.address).monospaced().textSelection(.enabled).lineLimit(1).truncationMode(.middle).help(endpoint.address)
                HStack {
                    if endpoint.port == nil { Text(L("默认端口")).font(.caption).foregroundStyle(.secondary) }
                    Text(endpoint.note).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1).help(endpoint.note)
                }
            }
            Spacer(minLength: 4)
            if missing { Text(L("上游已移除")).foregroundStyle(.orange) }
            if selected == endpoint.id {
                Label(L("已选用"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Button(L("使用")) { choose(endpoint) }.disabled(!compatible || missing).help(L("设为接入端点"))
            }
        }.frame(minHeight: tier == .compact ? 52 : 42)
    }
}

private struct EndpointEditor: View {
    @ObservedObject var store: Store
    let source: EndpointSource?
    @Binding var error: String?
    let submit: (EndpointCommand) -> Void
    @State private var name: String
    @State private var url: String
    private let tier: EndpointTier?
    @State private var refresh: EndpointRefresh
    @Environment(\.dismiss) private var dismiss

    init(store: Store, source: EndpointSource?, tier: EndpointTier?, error: Binding<String?>, submit: @escaping (EndpointCommand) -> Void) {
        self.store = store
        self.source = source
        _error = error
        self.submit = submit
        _name = State(initialValue: source?.name ?? "")
        _url = State(initialValue: source?.url ?? "")
        self.tier = source?.accountTier ?? tier
        _refresh = State(initialValue: source?.autoRefresh ?? .off)
    }

    private var label: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var link: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        guard let parsed = URLComponents(string: link) else { return false }
        return parsed.scheme?.lowercased() == "https" && parsed.host?.isEmpty == false
            && parsed.user == nil && parsed.password == nil && parsed.fragment == nil && link.utf8.count <= 2048
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(source == nil ? L("添加订阅") : L("编辑订阅"), systemImage: "antenna.radiowaves.left.and.right")
                .font(.title2.bold())
            Text(L("仅支持 WARP 接入端点列表，每行一个 IP 或域名，可带端口。")).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow { Text(L("订阅名称")); TextField(L("订阅名称"), text: $name) }
                GridRow { Text(L("订阅地址")); SecureField("https://…", text: $url) }
                GridRow {
                    Text(L("账号类型"))
                    Text(tier?.label ?? L("请先检查账号注册状态。")).foregroundStyle(.secondary)
                }
                GridRow {
                    Text(L("自动更新"))
                    Picker(L("自动更新"), selection: $refresh) {
                        ForEach(EndpointRefresh.allCases, id: \.self) { Text($0.label).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented)
                }
            }.textFieldStyle(.roundedBorder)
            Text(L("订阅地址会保存在本机，请仅使用可信来源。")).font(.callout).foregroundStyle(.secondary)
            if !link.isEmpty && !valid { Text(L("请使用有效的 HTTPS 订阅地址。")).foregroundStyle(.red) }
            else if let error { Text(error).foregroundStyle(.red) }
            Divider()
            HStack {
                if store.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(source == nil ? L("添加并更新") : L("保存")) {
                    guard let tier else { return }
                    if let source { submit(.update(source, name: label, url: link, tier: tier, refresh: refresh)) }
                    else { submit(.add(name: label, url: link, tier: tier, refresh: refresh)) }
                }.keyboardShortcut(.defaultAction).disabled(tier == nil || label.isEmpty || label.count > 64 || !valid)
            }
        }.padding(22).frame(width: 510).disabled(store.busy).interactiveDismissDisabled(store.busy)
    }
}
