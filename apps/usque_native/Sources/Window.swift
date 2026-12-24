import AppKit
import SwiftUI

enum SectionID: String, CaseIterable {
    case home = "运行概览", traffic = "网络洞察", accounts = "账号配置", proxy = "代理设置", routing = "分流规则", diagnostics = "网络诊断", preferences = "偏好设置"
    var icon: String {
        switch self {
        case .home: return "square.grid.2x2"
        case .traffic: return "chart.bar.fill"
        case .accounts: return "person.crop.circle"
        case .proxy: return "point.3.connected.trianglepath.dotted"
        case .routing: return "arrow.triangle.branch"
        case .diagnostics: return "waveform.path.ecg"
        case .preferences: return "gearshape"
        }
    }
}

private struct SidebarGlass: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct Shell: View {
    @ObservedObject var store: Store
    @AppStorage(AppLanguage.preference) private var language = AppLanguage.system
    @AppStorage("sidebarVisible") var expanded = true
    @Environment(\.colorScheme) var scheme
    var body: some View {
        HStack(spacing: 0) {
            if expanded {
                sidebar.frame(width: 164).background(SidebarGlass())
                Divider()
            }
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(spacing: 14) {
                        if let notice = store.notice {
                            HStack {
                                Image(systemName: store.failed ? "exclamationmark.triangle.fill" : "info.circle.fill")
                                    .foregroundStyle(store.failed ? Color.orange : Color.blue)
                                Text(notice).frame(maxWidth: .infinity, alignment: .leading)
                                Button { store.message(nil) } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                            }.padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                        }
                        if store.session.needsNetworkRecovery {
                            HStack(spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                Text(store.recoveryFailed
                                     ? EngineError.rejected(EngineError.recoveryCode).localizedDescription
                                     : L("macOS 后台服务尚未确认上次断开后的清理已完成。"))
                                    .help(EngineError.recoveryCode)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button(L("恢复网络")) { store.recoverNetwork() }
                                    .disabled(store.busy || store.starting || store.engine == nil)
                            }.padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                        }
                        switch store.section {
                        case .home: Overview(store: store)
                        case .traffic: TrafficRoutePage(store: store)
                        case .accounts: Accounts(store: store)
                        case .proxy: ProxyPage(store: store)
                        case .routing: RoutingPage(store: store)
                        case .preferences: Preferences(store: store)
                        case .diagnostics: Diagnostics(store: store)
                        }
                    }.frame(maxWidth: 1260).padding(.horizontal, 22).padding(.bottom, 24)
                        .frame(maxWidth: .infinity)
                }.id(store.section)
            }
            .background(scheme == .dark ? Color(red: 0.096, green: 0.102, blue: 0.115) : Color(white: 0.956))
        }
        .id(language)
        .environment(\.locale, AppLanguage.current.locale)
        .ignoresSafeArea()
        .frame(minWidth: 976, minHeight: 616)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 38, height: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Usque").font(.system(size: 15, weight: .semibold))
                    Text("KnWork · 0.4.0").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.leading, 3).padding(.bottom, 14)
            ForEach(SectionID.allCases, id: \.self) { page in
                if page == .diagnostics {
                    Text(L("系统管理")).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                        .padding(.leading, 10).padding(.top, 17).padding(.bottom, 4)
                }
                let selected = page == store.section
                Button { store.section = page } label: {
                    HStack(spacing: 8) {
                        Image(systemName: page.icon).frame(width: 20).foregroundStyle(selected ? Color.white : Color.accentColor)
                        Text(L(page.rawValue)).lineLimit(1).minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.padding(.horizontal, 9).frame(height: 32)
                        .foregroundStyle(selected ? Color.white : .primary)
                        .background(selected ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer()
            VStack(alignment: .leading, spacing: 8) {
                dot(L("系统代理"), store.session.active(4))
                dot(L("虚拟网卡"), store.session.active(1))
                dot(L("Rust 引擎"), store.ready)
            }.padding(12).foregroundStyle(.secondary).font(.system(size: 11))
        }.padding(.horizontal, 10).padding(.top, 46).padding(.bottom, 10)
    }

    private func dot(_ name: String, _ on: Bool) -> some View {
        HStack(spacing: 7) {
            Circle().fill(on ? Color.green : Color.secondary.opacity(0.5)).frame(width: 6, height: 6)
            Text(name)
        }.accessibilityLabel(name + ", " + (on ? L("已启用") : L("未启用")))
    }

    private var header: some View {
        HStack(spacing: 14) {
            Button { expanded.toggle() } label: { Image(systemName: "sidebar.left") }
                .help(L("显示或隐藏侧边栏")).keyboardShortcut("s", modifiers: [.command,.control])
            Text(L(store.section.rawValue)).font(.system(size: 16, weight: .semibold))
            Spacer()
            if store.busy || store.starting { ProgressView().controlSize(.small) }
            if store.ready {
                Button { store.section = .accounts } label: {
                    Label(store.current.string(2).orDash, systemImage: "person.crop.circle")
                        .lineLimit(1).padding(.horizontal, 12).frame(height: 28)
                        .background(.quaternary, in: Capsule())
                }.help(L("管理账号"))
            }
            Button { store.reload() } label: { Image(systemName: "arrow.clockwise") }
                .disabled(store.busy || store.starting).help(L("刷新状态")).keyboardShortcut("r")
        }.buttonStyle(.plain).padding(.leading, expanded ? 24 : 90).padding(.trailing, 26).frame(height: 60)
    }
}

struct Panel<Content: View>: View {
    @Environment(\.colorScheme) var scheme
    let title: String
    let content: Content
    init(_ title: String, @ViewBuilder _ content: () -> Content) {
        self.title = title
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.system(size: 15, weight: .semibold)).padding(.bottom, 7)
            content
        }.padding(.horizontal, 18).padding(.vertical, 15).frame(maxWidth: .infinity, alignment: .leading)
            .background(scheme == .dark ? Color(red: 0.127, green: 0.14, blue: 0.15) : .white,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(.primary.opacity(0.10)))
    }
}

struct Line<Accessory: View>: View {
    let title: String
    var symbol: String
    var note: String
    let accessory: Accessory
    init(_ title: String, _ symbol: String = "", note: String = "", @ViewBuilder _ accessory: () -> Accessory) {
        self.title = title
        self.symbol = symbol
        self.note = note
        self.accessory = accessory()
    }
    var body: some View {
        HStack(spacing: 10) {
            if !symbol.isEmpty {
                Image(systemName: symbol).foregroundStyle(Color.accentColor)
                    .frame(width: 30, height: 30)
                    .background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 6)
            accessory
        }.frame(minHeight: 36).padding(.vertical, 6)
    }
}

struct CopyAddress: View {
    let text: String
    var multiline = false
    @State private var copied = false
    var body: some View {
        HStack(spacing: 8) {
            if multiline {
                Text(verbatim: text.orDash).font(.system(size: 12.5, design: .monospaced))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(text.orDash).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle).help(text)
            }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
            } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: 16) }
                .buttonStyle(.plain).foregroundStyle(multiline ? Color.accentColor : Color.secondary)
                .disabled(text.isEmpty).help(L("复制地址")).accessibilityLabel(L("复制地址"))
        }
    }
}

struct Feature: View {
    @ObservedObject var store: Store
    let key: Setting
    let name: String
    let icon: String
    let hint: String
    let available: Bool
    var body: some View {
        Line(name, icon, note: hint) {
            Toggle(name, isOn: store.binding(key)).labelsHidden().toggleStyle(.switch).controlSize(.small)
                .disabled(!store.editable || (!available && !store.enabled(key)))
        }
    }
}

struct Overview: View {
    @ObservedObject var store: Store
    var state: Session { store.session }
    private func amount(_ field: Int) -> String {
        guard state.connected else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(state.stats.int(field)), countStyle: .binary)
    }
    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                ConnectionCard(account: store.current.string(2).orDash, status: state.label, connected: state.connected,
                               busy: store.busy || store.starting || state.phase == 8, actionTitle: store.actionTitle,
                               location: AppLanguage.current.locale.localizedString(forRegionCode: state.geo.string(2)) ?? state.geo.string(3).orDash,
                               country: state.geo.string(2),
                               transport: state.transportLabel, family: state.raw.string(3).orDash,
                               duration: state.duration, protection: state.protection,
                               showPath: { store.showTraffic() }) { store.toggle() }
                TrafficCard(samples: store.samples, connected: state.connected) { store.showTraffic() }
            }.frame(height: 261)
            MonitorCards(monitor: store.monitor, session: state, account: store.current) { store.showTraffic(site: $0) }
                .frame(height: 310)
            HStack(spacing: 14) {
                metric(L("本次下载"), amount(3), "arrow.down", .teal)
                metric(L("本次上传"), amount(2), "arrow.up", .orange)
                metric(L("重连次数"), state.connected ? String(state.raw.int(11)) : "—", "arrow.triangle.2.circlepath", .blue)
                metric(L("已启动服务"), store.ready ? "\(state.raw.messages(15).filter { $0.int(2) == 3 }.count)" : "—", "bolt.horizontal", .purple)
            }
            HStack(alignment: .top, spacing: 14) {
                Foldout(title: L("快捷控制"), icon: "switch.2",
                        summary: L("系统代理") + " " + onOff(4) + "  ·  TUN " + onOff(1)) {
                    let vpn = store.caps.int(1) == 1 && (store.tunnelMode != .l4 || store.caps.int(27) == 1)
                    Feature(store: store, key: .tun, name: L("虚拟网卡"), icon: "network",
                            hint: vpn ? L("通过 TUN 接管应用流量") : L("需要可用的 macOS 后台服务"), available: vpn)
                    Divider()
                    let system = store.caps.int(4) == 1
                    Feature(store: store, key: .system, name: L("系统代理"), icon: "display",
                            hint: !system ? L("当前引擎不支持") : store.enabled(.http) ? L("使用本地 HTTP 代理") : L("请先启用 HTTP 代理"),
                            available: system && store.enabled(.http))
                    Divider()
                    let chain = store.profile.message(22) != nil
                    Feature(store: store, key: .chain, name: L("链式代理"), icon: "link",
                            hint: chain ? L("通过 WARP 连接已配置的出口") : L("未配置上游出口"), available: chain)
                }
                Foldout(title: L("连接详情"), icon: "slider.horizontal.3",
                        summary: "SOCKS5   " + (state.active(2) ? state.frontend(2)?.strings(3).first ?? "—" : L("未监听"))) {
                    Line(L("出口 IP"), "globe") { CopyAddress(text: state.address) }
                    Divider()
                    Line(L("隧道模式"), "point.3.connected.trianglepath.dotted") {
                        Text(verbatim: state.tunnelMode?.title ?? "—")
                    }
                    Divider()
                    ForEach([3,2], id: \.self) { kind in
                        Line(kind == 3 ? "HTTP" : "SOCKS5", kind == 3 ? "server.rack" : "cable.connector",
                             note: state.active(kind) ? L("监听中") : L("未监听")) {
                            CopyAddress(text: store.addresses(kind).first ?? "")
                        }
                        if kind == 3 { Divider() }
                    }
                }
            }
        }
    }

    private func onOff(_ kind: Int) -> String {
        state.active(kind) ? L("已开启") : L("已关闭")
    }

    private func metric(_ title: String, _ value: String, _ icon: String, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Image(systemName: icon).foregroundStyle(tint)
            }
            Text(value).font(.system(size: 20, weight: .semibold, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
        }.padding(.horizontal, 14).frame(maxWidth: .infinity, minHeight: 72)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(.primary.opacity(0.07)))
    }
}

private struct Foldout<Content: View>: View {
    let title: String
    let icon: String
    let summary: String
    @ViewBuilder let content: () -> Content
    @State private var expanded = false

    var body: some View {
        VStack(spacing: 0) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 10) {
                    Image(systemName: icon).foregroundStyle(Color.accentColor)
                    Text(title).font(.system(size: 14, weight: .semibold)).layoutPriority(1)
                    Spacer()
                    Text(summary).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8).help(summary)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption).foregroundStyle(.secondary)
                }.frame(height: 50).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if expanded { VStack(alignment: .leading) { content() }.padding(.bottom, 14) }
        }.padding(.horizontal, 18).frame(maxWidth: .infinity)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 13))
    }
}
