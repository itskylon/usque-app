import SwiftUI

struct Accounts: View {
    @ObservedObject var store: Store
    @State private var enrollment = false
    @State private var initialID = ""
    @State private var renameID = ""
    @State private var newName = ""
    @State private var identities: [Wire] = []

    var body: some View {
        Panel("WARP 账号") {
            ForEach(store.profiles.indices, id: \.self) { index in
                let account = store.profiles[index]
                let id = account.string(1)
                let selected = id == store.accountID
                let state = identities.first { $0.string(1) == id }?.int(2) ?? 0
                if index > 0 { Divider() }
                Line(account.string(2), selected ? "checkmark.circle.fill" : "person.crop.circle",
                     note: [1:"已注册",2:"尚未注册",3:"身份无效",4:"钥匙串已锁定"][state] ?? (selected ? "当前账号" : "")) {
                    if id == renameID {
                        TextField("账号名称", text: $newName).frame(width: 154)
                        Button("取消") { renameID = "" }
                        Button("保存") {
                            let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                            store.perform { client in
                                _ = try await client.call(46, Wire().setting(1, id).setting(2, name))
                                renameID = ""
                            }
                        }.disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        Button("重命名") { newName = account.string(2); renameID = id }
                        if selected && state == 2 {
                            Button("注册") { initialID = id; enrollment = true }
                        } else if !selected {
                            Button("切换") {
                                store.perform { client in _ = try await client.call(17, Wire().setting(1, id)) }
                            }.disabled(store.session.canStop || store.session.phase == 8)
                        }
                    }
                }
            }
            Divider()
            HStack {
                Button("检查注册状态") {
                    store.perform { client in
                        guard let result = try await client.call(11).message(12) else { throw EngineError.invalidResponse }
                        identities = result.messages(3)
                    }
                }
                Spacer()
                Button { initialID = ""; enrollment = true } label: { Label("添加 Zero Trust 账号", systemImage: "plus") }
                    .buttonStyle(.borderedProminent)
            }.padding(.top, 14)
        }.disabled(!store.ready || store.busy)
        .sheet(isPresented: $enrollment) {
            if let engine = store.engine {
                EnrollmentSheet(engine: engine, profileID: initialID) { identities = []; store.reload() }
            }
        }
        Text("账号与原客户端共用。切换前请先断开连接。检查注册状态时，macOS 可能要求授权访问钥匙串。")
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
            TextField(field.isPort ? "端口" : "MTU", text: input).textFieldStyle(.roundedBorder)
                .monospacedDigit().frame(width: 88)
            if draft != nil {
                Button("取消") { draft = nil }
                Button("应用") { store.save(field, number); draft = nil }.disabled(!valid || value == number)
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
                Feature(store: store, key: key, name: "启用本地代理", icon: "server.rack",
                        hint: store.session.active(kind) ? "正在监听" : "未监听", available: store.caps.int(kind) == 1)
                Divider()
                Line("监听端口", note: listeners.joined(separator: "   ")) {
                    NumberEdit(store: store, field: socks ? .socksPort : .httpPort)
                }
            }
        }
        Panel("macOS") {
            Feature(store: store, key: .system, name: "系统代理", icon: "display",
                    hint: "需要启用 HTTP，开启将更改 macOS 系统代理。", available: store.enabled(.http) && store.caps.int(4) == 1)
        }
        Text("修改端口会同步更新上述所有监听地址的端口，保留原有地址。使用 Surge 时请保持两边端口一致。")
            .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct Preferences: View {
    @ObservedObject var store: Store
    @AppStorage("appearance") var appearance = 0
    private func selection(_ key: Setting) -> Binding<Int> {
        Binding(get: { store.value(key) }, set: { store.save(key, $0) })
    }
    var body: some View {
        Panel("通用") {
            Line("外观", "circle.lefthalf.filled") {
                Picker("外观", selection: $appearance) {
                    Text("跟随系统").tag(0)
                    Text("浅色").tag(1)
                    Text("深色").tag(2)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 230)
            }
            Divider()
            Feature(store: store, key: .auto, name: "启动时自动连接", icon: "bolt",
                    hint: "仅在独立启动引擎时发起连接", available: true)
        }
        Panel("网络") {
            Line("传输协议", "arrow.up.arrow.down") {
                Picker("协议", selection: selection(.transport)) {
                    Text("自动").tag(1)
                    Text("HTTP/3").tag(2)
                    Text("HTTP/2").tag(3)
                }.labelsHidden().frame(width: 170)
            }
            Divider()
            Line("IP 类型", "globe") {
                Picker("IP 类型", selection: selection(.family)) {
                    Text("自动").tag(1)
                    Text("优先 IPv4").tag(2)
                    Text("优先 IPv6").tag(3)
                    Text("仅 IPv4").tag(4)
                    Text("仅 IPv6").tag(5)
                }.labelsHidden().frame(width: 170)
            }
            Divider()
            Line("MTU", "shippingbox") { NumberEdit(store: store, field: .mtu) }
            Divider()
            Feature(store: store, key: .kill, name: "Kill Switch", icon: "shield.lefthalf.filled",
                    hint: "仅适用于虚拟网卡，连接中断时阻止流量直连", available: store.enabled(.tun) && store.caps.int(1) == 1)
        }.disabled(!store.editable)
        Text("网络设置由 Rust 引擎统一保存，共用于所有账号。").foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct RoutingPage: View {
    @State private var target = ""
    @State private var kind = "domain"
    @State private var action = "proxy"
    @State private var pendingRemoval: String?
    private let actions = ["direct":"直连","reject":"拒绝","proxy":"代理"]
    @ObservedObject var store: Store
    var body: some View {
        let profile = store.profile
        let rules = profile.message(25)?.messages(1) ?? []
        Panel("直接连接") {
            Line("地区", "map") { Text(profile.strings(16).joined(separator: "、").orDash) }
            Divider()
            Line("排除网段", "network") { Text(profile.strings(10).joined(separator: "、").orDash).textSelection(.enabled) }
            Divider()
            Line("绕过域名", "globe") { Text(profile.strings(23).joined(separator: "、").orDash).textSelection(.enabled) }
        }
        Panel("自定义规则 · \(rules.count)") {
            HStack {
                Picker("类型", selection: $kind) {
                    Text("域名").tag("domain")
                    Text("IP / CIDR").tag("cidr")
                }.labelsHidden().frame(width: 110)
                TextField(kind == "domain" ? "example.com" : "192.0.2.0/24", text: $target)
                    .textFieldStyle(.roundedBorder)
                Picker("策略", selection: $action) {
                    ForEach(["proxy", "direct", "reject"], id: \.self) { Text(actions[$0] ?? $0).tag($0) }
                }.labelsHidden().frame(width: 100)
                Button("添加规则") {
                    let rule = Wire().setting(1, UUID().uuidString.lowercased()).setting(2, kind)
                        .setting(3, target.trimmingCharacters(in: .whitespacesAndNewlines)).setting(4, action)
                    store.editRules(adding: rule)
                }.disabled(target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.padding(.vertical, 10).disabled(!store.editable)
            LazyVStack(spacing: 0) {
                ForEach(rules.indices, id: \.self) { i in
                    let rule = rules[i]
                    Divider()
                    Line(rule.string(3), note: rule.string(2) == "domain" ? "域名" : "IP / CIDR") {
                        Text(actions[rule.string(4)] ?? rule.string(4))
                        Button { pendingRemoval = rule.string(1) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).disabled(!store.editable).help("删除规则")
                    }
                }
            }
        }.alert("删除这条分流规则？", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
                presenting: pendingRemoval) { id in
            Button("删除", role: .destructive) { store.editRules(removing: id) }
            Button("取消", role: .cancel) {}
        }
        Text("这些规则作用于 Usque 的所有账号，不会修改 Surge。").foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct Diagnostics: View {
    @ObservedObject var store: Store
    var body: some View {
        let run = store.diagnostic
        let findings = run.messages(8)
        Panel("引擎状态") {
            Line("Rust 网络引擎", "cpu", note: store.ready ? (store.host.ownsProcess ? "独立运行" : "与原客户端共享") : "未就绪") {
                Button("刷新") { store.reload() }.disabled(store.busy || store.starting)
            }
            Divider()
            Line("虚拟网卡支持", "network") { Text(!store.ready ? "—" : store.caps.int(1) == 1 ? "可用" : "不可用") }
            Divider()
            Line("系统代理支持", "display") { Text(!store.ready ? "—" : store.caps.int(4) == 1 ? "可用" : "不可用") }
        }
        Panel("标准诊断") {
            Line("网络检查", "waveform.path.ecg", note: [1:"排队中",2:"正在检查",3:"正在取消",4:"检查完成",5:"检查失败",6:"已取消"][run.int(2)] ?? "由本地引擎检查网络连接") {
                Button(store.checking ? "取消检查" : "开始检查") { store.runDiagnostics() }
                    .disabled(!store.ready || store.caps.int(17) == 0 || store.busy)
            }
            if store.checking { ProgressView(value: Double(min(100, run.int(7))), total: 100) }
            ForEach(findings.indices, id: \.self) { i in
                let item = findings[i]
                Divider()
                Line(item.string(1)) {
                    Text([1:"等待",2:"检查中",3:"通过",4:"警告",5:"失败",6:"跳过",7:"已取消"][item.int(3)] ?? "—")
                }
            }
        }
    }
}
