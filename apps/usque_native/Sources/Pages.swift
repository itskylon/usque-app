import SwiftUI

struct Accounts: View {
    @ObservedObject var store: Store
    @State private var enrollment = false
    @State private var initialID = ""
    @State private var renameID = ""
    @State private var newName = ""
    @State private var pendingDeletion: Wire?
    @State private var identities: [Wire] = []

    var body: some View {
        Panel(L("WARP 账号")) {
            ForEach(store.profiles.indices, id: \.self) { index in
                let account = store.profiles[index]
                let id = account.string(1)
                let selected = id == store.accountID
                let state = identities.first { $0.string(1) == id }?.int(2) ?? 0
                if index > 0 { Divider() }
                Line(account.string(2), selected ? "checkmark.circle.fill" : "person.crop.circle",
                     note: [1:L("已注册"),2:L("尚未注册"),3:L("身份无效"),4:L("钥匙串已锁定")][state] ?? (selected ? L("当前账号") : "")) {
                    if id == renameID {
                        TextField(L("账号名称"), text: $newName).frame(width: 154)
                        Button(L("取消")) { renameID = "" }
                        Button(L("保存")) {
                            let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                            store.perform { client in
                                _ = try await client.call(46, Wire().setting(1, id).setting(2, name))
                                renameID = ""
                            }
                        }.disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        Button(L("重命名")) { newName = account.string(2); renameID = id }
                        if selected && state == 2 {
                            Button(L("注册")) { initialID = id; enrollment = true }
                        } else if !selected {
                            Button(L("切换")) {
                                store.perform { client in _ = try await client.call(17, Wire().setting(1, id)) }
                            }.disabled(store.session.canStop || store.session.phase == 8)
                        }
                        Button(role: .destructive) { pendingDeletion = account } label: {
                            Image(systemName: "trash")
                                .foregroundStyle(selected ? Color.secondary : Color.red)
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(Text(String(format: L("删除账号“%@”"), account.string(2))))
                        .disabled(selected || store.profiles.count < 2)
                        .help(store.profiles.count < 2 ? L("至少保留一个账号。") :
                              selected ? L("请先切换到其他账号。") : L("删除账号"))
                    }
                }
            }
            Divider()
            HStack {
                Button(L("检查注册状态")) {
                    store.perform { client in
                        guard let result = try await client.call(11).message(12) else { throw EngineError.invalidResponse }
                        identities = result.messages(3)
                    }
                }
                Spacer()
                Button { initialID = ""; enrollment = true } label: { Label(L("添加 Zero Trust 账号"), systemImage: "plus") }
                    .buttonStyle(.borderedProminent)
            }.padding(.top, 14)
        }.disabled(!store.ready || store.busy)
        .alert(L("删除账号"), isPresented: Binding(
            get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { account in
            Button(L("取消"), role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button(L("删除"), role: .destructive) {
                store.deleteAccount(id: account.string(1), name: account.string(2))
            }
        } message: { account in
            Text(verbatim: String(format: L("确定删除“%@”吗？此操作将移除本机两个客户端共用的账号和凭据，并可能解绑付费许可证。删除后无法撤销。"), account.string(2)))
        }
        .sheet(isPresented: $enrollment) {
            if let engine = store.engine {
                EnrollmentSheet(engine: engine, profileID: initialID) { identities = []; store.reload() }
            }
        }
        Text(L("账号与原客户端共用。切换前请先断开连接。检查注册状态时，macOS 可能要求授权访问钥匙串。"))
            .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct NumberEdit: View {
    @ObservedObject var store: Store
    let field: Setting
    @State private var draft: String?
    var body: some View {
        let value = store.value(field)
        let input = Binding<String>(get: { draft ?? (value == 0 ? "" : String(value)) }, set: { draft = $0 })
        let number = Int(input.wrappedValue) ?? 0
        let valid = (field.isPort ? 1...65535 : 1280...9000).contains(number)
        HStack {
            TextField(field.isPort ? L("端口") : "MTU", text: input).textFieldStyle(.roundedBorder)
                .monospacedDigit().frame(width: 88)
            if draft != nil {
                Button(L("取消")) { draft = nil }
                Button(L("应用")) { store.save(field, number); draft = nil }.disabled(!valid || value == number)
            }
        }.disabled(!store.editable)
    }
}

struct ProxyPage: View {
    @ObservedObject var store: Store
    var body: some View {
        ForEach([2,3], id: \.self) { kind in
            let socks = kind == 2
            let key: Setting = socks ? .socks : .http
            let listeners = store.profile.message(13)?.strings(kind - 1) ?? []
            Panel(socks ? "SOCKS5" : "HTTP") {
                Feature(store: store, key: key, name: L("启用本地代理"), icon: "server.rack",
                        hint: store.session.active(kind) ? L("正在监听") : L("未监听"), available: store.caps.int(kind) == 1)
                Divider()
                Line(L("监听端口"), note: listeners.joined(separator: "   ")) {
                    NumberEdit(store: store, field: socks ? .socksPort : .httpPort)
                }
            }
        }
        Panel("macOS") {
            Feature(store: store, key: .system, name: L("系统代理"), icon: "display",
                    hint: L("需要启用 HTTP，开启将更改 macOS 系统代理。"), available: store.enabled(.http) && store.caps.int(4) == 1)
        }
        Text(L("修改端口会同步更新上述所有监听地址的端口，保留原有地址。使用 Surge 时请保持两边端口一致。"))
            .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct Preferences: View {
    @ObservedObject var store: Store
    @AppStorage(AppLanguage.preference) private var language = AppLanguage.system
    @AppStorage("appearance") var appearance = 0
    @State private var pendingMode: TunnelMode?

    private var modeSelection: Binding<TunnelMode> {
        Binding(get: { store.tunnelMode }, set: { mode in
            guard store.canEditMode, mode != store.tunnelMode else { return }
            if store.session.connected { pendingMode = mode }
            else { store.save(.dataPlane, mode.rawValue) }
        })
    }

    private var modeHint: String {
        if !store.ready { return "" }
        if !store.supportsL4 { return L("当前配置不支持 L4 TCP。") }
        if let live = store.session.tunnelMode, live != store.tunnelMode {
            return String(format: L("当前仍在使用 %@，新模式尚未生效。"), live.title)
        }
        if store.tunnelMode == .l4 { return L("仅使用 HTTP/3，不转发普通 UDP 流量。") }
        return L("支持 TCP 和 UDP。自动选择协议时不会切换到 L4。")
    }

    private func selection(_ key: Setting) -> Binding<Int> {
        Binding(get: { store.value(key) }, set: { store.save(key, $0) })
    }
    var body: some View {
        Panel(L("通用")) {
            Line(L("语言"), "globe") {
                Picker(L("语言"), selection: $language) {
                    ForEach(AppLanguage.allCases, id: \.self) { option in
                        Text(verbatim: option.title).tag(option)
                    }
                }.labelsHidden().frame(width: 230, alignment: .trailing)
            }
            Divider()
            Line(L("外观"), "circle.lefthalf.filled") {
                Picker(L("外观"), selection: $appearance) {
                    Text(L("跟随系统")).tag(0)
                    Text(L("浅色")).tag(1)
                    Text(L("深色")).tag(2)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 230)
            }
            Divider()
            Feature(store: store, key: .auto, name: L("启动时自动连接"), icon: "bolt",
                    hint: L("仅在独立启动引擎时发起连接"), available: true)
        }
        Panel(L("网络")) {
            Line(L("隧道模式"), "point.3.connected.trianglepath.dotted", note: modeHint) {
                Picker(L("隧道模式"), selection: modeSelection) {
                    Text(verbatim: TunnelMode.connectIP.title).tag(TunnelMode.connectIP)
                    Text(L("L4 TCP（实验性）")).tag(TunnelMode.l4)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 264)
                    .disabled(!store.canEditMode)
            }
            .alert(L("切换隧道模式？"), isPresented: Binding(
                get: { pendingMode != nil }, set: { if !$0 { pendingMode = nil } }
            ), presenting: pendingMode) { mode in
                Button(L("取消"), role: .cancel) {}.keyboardShortcut(.defaultAction)
                Button(L("切换")) { store.save(.dataPlane, mode.rawValue) }
            } message: { mode in
                Text(verbatim: String(format: L("切换到 %@ 需要重新连接 WARP，现有连接会中断。"), mode.title))
            }
            Divider()
            Line(L("传输协议"), "arrow.up.arrow.down") {
                if store.tunnelMode == .l4 {
                    Label("HTTP/3", systemImage: "lock").foregroundStyle(.secondary)
                } else {
                    Picker(L("协议"), selection: selection(.transport)) {
                        Text(L("自动")).tag(1)
                        Text("HTTP/3").tag(2)
                        Text("HTTP/2").tag(3)
                    }.labelsHidden().frame(width: 170)
                }
            }
            Divider()
            Line(L("IP 类型"), "globe") {
                Picker(L("IP 类型"), selection: selection(.family)) {
                    Text(L("自动")).tag(1)
                    Text(L("优先 IPv4")).tag(2)
                    Text(L("优先 IPv6")).tag(3)
                    Text(L("仅 IPv4")).tag(4)
                    Text(L("仅 IPv6")).tag(5)
                }.labelsHidden().frame(width: 170)
            }
            Divider()
            Line("MTU", "shippingbox") { NumberEdit(store: store, field: .mtu) }
            Divider()
            Feature(store: store, key: .kill, name: L("断网保护"), icon: "shield.lefthalf.filled",
                    hint: L("仅适用于虚拟网卡，连接中断时阻止流量直连"), available: store.enabled(.tun) && store.caps.int(1) == 1)
        }.disabled(!store.editable)
        Text(L("网络设置由 Rust 引擎统一保存，共用于所有账号。")).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct RoutingPage: View {
    @State private var target = ""
    @State private var kind = "domain"
    @State private var action = "proxy"
    @State private var pendingRemoval: String?
    private var actions: [String: String] { ["direct":L("直连"),"reject":L("拒绝"),"proxy":L("代理")] }
    @ObservedObject var store: Store
    var body: some View {
        let profile = store.profile
        let rules = profile.message(25)?.messages(1) ?? []
        Panel(L("直接连接")) {
            Line(L("地区"), "map") { Text(profile.strings(16).joined(separator: ", ").orDash) }
            Divider()
            Line(L("排除网段"), "network") { Text(profile.strings(10).joined(separator: ", ").orDash).textSelection(.enabled) }
            Divider()
            Line(L("绕过域名"), "globe") { Text(profile.strings(23).joined(separator: ", ").orDash).textSelection(.enabled) }
        }
        Panel(L("自定义规则") + " · \(rules.count)") {
            HStack {
                Picker(L("类型"), selection: $kind) {
                    Text(L("域名")).tag("domain")
                    Text("IP / CIDR").tag("cidr")
                }.labelsHidden().frame(width: 110)
                TextField(kind == "domain" ? "example.com" : "192.0.2.0/24", text: $target)
                    .textFieldStyle(.roundedBorder)
                Picker(L("策略"), selection: $action) {
                    ForEach(["proxy", "direct", "reject"], id: \.self) { Text(actions[$0] ?? $0).tag($0) }
                }.labelsHidden().frame(width: 100)
                Button(L("添加规则")) {
                    let rule = Wire().setting(1, UUID().uuidString.lowercased()).setting(2, kind)
                        .setting(3, target.trimmingCharacters(in: .whitespacesAndNewlines)).setting(4, action)
                    store.editRules(adding: rule)
                }.disabled(target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.padding(.vertical, 10).disabled(!store.editable)
            LazyVStack(spacing: 0) {
                ForEach(rules.indices, id: \.self) { i in
                    let rule = rules[i]
                    Divider()
                    Line(rule.string(3), note: rule.string(2) == "domain" ? L("域名") : "IP / CIDR") {
                        Text(actions[rule.string(4)] ?? rule.string(4))
                        Button { pendingRemoval = rule.string(1) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).disabled(!store.editable).help(L("删除规则"))
                    }
                }
            }
        }.alert(L("删除这条分流规则？"), isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
                presenting: pendingRemoval) { id in
            Button(L("删除"), role: .destructive) { store.editRules(removing: id) }
            Button(L("取消"), role: .cancel) {}
        }
        Text(L("这些规则作用于 Usque 的所有账号，不会修改 Surge。")).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct Diagnostics: View {
    @ObservedObject var store: Store
    var body: some View {
        let run = store.diagnostic
        let findings = run.messages(8)
        Panel(L("引擎状态")) {
            Line(L("Rust 网络引擎"), "cpu", note: store.ready ? (store.host.ownsProcess ? L("独立运行") : L("与原客户端共享")) : L("未就绪")) {
                Button(L("刷新")) { store.reload() }.disabled(store.busy || store.starting)
            }
            Divider()
            Line(L("虚拟网卡支持"), "network") { Text(!store.ready ? "—" : store.caps.int(1) == 1 ? L("可用") : L("不可用")) }
            Divider()
            Line(L("系统代理支持"), "display") { Text(!store.ready ? "—" : store.caps.int(4) == 1 ? L("可用") : L("不可用")) }
        }
        if let timings = store.session.l4Timings { L4TimingPanel(timings: timings) }
        Panel(L("标准诊断")) {
            Line(L("网络检查"), "waveform.path.ecg", note: [1:L("排队中"),2:L("正在检查"),3:L("正在取消"),4:L("检查完成"),5:L("检查失败"),6:L("已取消")][run.int(2)] ?? L("由本地引擎检查网络连接")) {
                Button(store.checking ? L("取消检查") : L("开始检查")) { store.runDiagnostics() }
                    .disabled(!store.ready || store.caps.int(17) == 0 || store.busy)
            }
            if store.checking { ProgressView(value: Double(min(100, run.int(7))), total: 100) }
            ForEach(findings.indices, id: \.self) { i in
                let item = findings[i]
                Divider()
                let checkID = item.string(1)
                Line(L(checkID)) {
                    Text([1:L("等待"),2:L("检查中"),3:L("通过"),4:L("警告"),5:L("失败"),6:L("跳过"),7:L("已取消")][item.int(3)] ?? "—")
                }.help(checkID)
            }
        }
    }
}
