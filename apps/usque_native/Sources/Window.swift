import AppKit
import SwiftUI

enum SectionID: String, CaseIterable {
    case home = "运行概览", requests = "实时请求", traffic = "网络洞察"
    case groups = "策略分组", routing = "分流规则", subscriptions = "订阅管理", nodes = "节点管理", mesh = "设备组网"
    case accounts = "账号配置", proxy = "代理设置", diagnostics = "网络诊断", preferences = "偏好设置"

    var groupHeading: String? {
        switch self {
        case .home: return nil
        case .groups: return L("代理")
        case .accounts: return L("系统管理")
        default: return nil
        }
    }

    var icon: String {
        switch self {
        case .home: return "square.grid.2x2"
        case .requests: return "list.bullet.rectangle"
        case .traffic: return "chart.bar.fill"
        case .accounts: return "person.crop.circle"
        case .subscriptions: return "antenna.radiowaves.left.and.right"
        case .nodes: return "server.rack"
        case .groups: return "square.stack.3d.up"
        case .proxy: return "point.3.connected.trianglepath.dotted"
        case .mesh: return "network"
        case .routing: return "arrow.triangle.branch"
        case .diagnostics: return "waveform.path.ecg"
        case .preferences: return "gearshape"
        }
    }
}

enum OutletTint {
    static let warp = Color.blue
    static let node = Color.green
    static let mesh = Color.orange
    static let direct = Color.secondary
    static let failed = Color.red

    static func color(for target: String) -> Color {
        switch target {
        case "WARP", "KNGROUP": return warp
        case "TAILSCALE": return mesh
        case "REJECT": return failed
        case "DIRECT", "": return direct
        default: return node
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

// The breakpoints follow the window, independent of the sidebar's current visibility.
enum WindowTier: Equatable {
    case compact, medium, wide

    init(width: CGFloat) {
        self = width < 800 ? .compact : width < 1100 ? .medium : .wide
    }

    // Changing the layout keeps the existing controls (including text focus) alive.
    @MainActor func row<Content: View>(spacing: CGFloat = 8, @ViewBuilder content: () -> Content) -> some View {
        let layout = self == .compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: spacing))
                                      : AnyLayout(HStackLayout(spacing: spacing))
        return layout(content)
    }

    @MainActor func cards<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let layout = self == .compact ? AnyLayout(VStackLayout(spacing: 14))
                                      : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
        return layout(content)
    }
}

private struct WindowTierKey: EnvironmentKey {
    static let defaultValue: WindowTier = .wide
}

private struct DashboardWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var dashboardWidth: CGFloat {
        get { self[DashboardWidthKey.self] }
        set { self[DashboardWidthKey.self] = newValue }
    }

    var windowTier: WindowTier {
        get { self[WindowTierKey.self] }
        set { self[WindowTierKey.self] = newValue }
    }
}

struct Shell: View {
    @ObservedObject var store: Store
    @AppStorage(AppLanguage.preference) private var language = AppLanguage.system
    @AppStorage("sidebarVisible") var expanded = true
    @Environment(\.colorScheme) var scheme
    @State private var drawer = false

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let tier = WindowTier(width: width)
            let sidebarVisible = tier != .compact && expanded
            let inset: CGFloat = tier == .wide ? 22 : 14
            let sidebarWidth = sidebarSize(icons: tier == .medium)
            let available = width - (sidebarVisible ? sidebarWidth + 1 : 0) - 2 * inset
            HStack(spacing: 0) {
                if sidebarVisible {
                    sidebar(icons: tier == .medium)
                    Divider()
                }
                VStack(spacing: 0) {
                    header(tier: tier, sidebarVisible: sidebarVisible)
                    if store.section == .requests {
                        notices.padding(.horizontal, 14)
                        RequestsPage(store: store, width: width)
                    } else {
                        ScrollView {
                            VStack(spacing: 14) {
                                notices
                                page
                            }
                            .frame(maxWidth: pageWidth)
                            .environment(\.dashboardWidth, min(pageWidth, available))
                            .padding(.horizontal, inset)
                            .padding(.bottom, 24)
                            .frame(maxWidth: .infinity)
                        }.id(store.section)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background {
                    if store.section == .home || store.section == .preferences {
                        LinearGradient(colors: scheme == .dark
                            ? [Color(red: 0.082, green: 0.092, blue: 0.112), Color(white: 0.085)]
                            : [Color(red: 0.94, green: 0.95, blue: 0.97), Color(white: 0.965)],
                            startPoint: .topLeading, endPoint: .bottomTrailing)
                    } else {
                        scheme == .dark ? Color(red: 0.096, green: 0.102, blue: 0.115) : Color(white: 0.956)
                    }
                }
            }
            .overlay(alignment: .leading) {
                if drawer && tier == .compact {
                    Color.black.opacity(0.2).onTapGesture { drawer = false }
                    sidebar(icons: false).shadow(radius: 10)
                }
            }
            .onChange(of: tier) { _ in drawer = false }
            .environment(\.windowTier, tier)
        }
        .id(language)
        .environment(\.locale, AppLanguage.current.locale)
        .ignoresSafeArea()
        .frame(minWidth: 640, minHeight: 480)
    }

    private var pageWidth: CGFloat {
        switch store.section {
        case .home: return 1920
        case .preferences: return 1450
        case .accounts, .proxy, .diagnostics: return 940
        default: return 1260
        }
    }

    @ViewBuilder private var notices: some View {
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
    }

    @ViewBuilder private var page: some View {
        switch store.section {
        case .requests: EmptyView() // The dashboard owns its scrolling and detail navigation.
        case .home: Overview(store: store)
        case .traffic: TrafficRoutePage(store: store)
        case .accounts: AccountTabs(store: store)
        case .subscriptions, .nodes, .groups: PolicyPages(center: store.policies, page: store.section)
        case .proxy: ProxyPage(store: store)
        case .routing: RouteTabs(store: store)
        case .mesh: MeshPage(owned: store.host.ownsProcess)
        case .preferences: Preferences(store: store)
        case .diagnostics: Diagnostics(store: store)
        }
    }

    private func sidebarSize(icons: Bool) -> CGFloat { icons ? 54 : 182 }

    private func sidebar(icons: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 32, height: 32)
                if !icons {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Usque").font(.system(size: 15, weight: .semibold))
                        Text("KnWork · 0.4.0").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.padding(.leading, 2).padding(.bottom, 6)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(SectionID.allCases, id: \.self) { page in
                        if let heading = page.groupHeading {
                            if icons {
                                if page != .home { Divider().padding(.vertical, 6) }
                            } else {
                                Text(heading).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                                    .padding(.leading, 10).padding(.top, 11).padding(.bottom, 3)
                            }
                        }
                        let selected = page == store.section
                        Button {
                            store.section = page
                            drawer = false
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: page.icon).frame(width: 20).foregroundStyle(selected ? Color.white : Color.secondary)
                                if !icons {
                                    Text(L(page.rawValue)).lineLimit(1).minimumScaleFactor(0.85)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }.padding(.horizontal, 9).frame(maxWidth: .infinity, minHeight: 33)
                                .foregroundStyle(selected ? Color.white : .primary)
                                .background(selected ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                            .help(L(page.rawValue)).accessibilityLabel(L(page.rawValue))
                    }
                }
            }
            if !icons {
                VStack(alignment: .leading, spacing: 8) {
                    dot(L("系统代理"), store.systemProxyOn)
                    dot(L("虚拟网卡"), store.session.active(1))
                    dot(L("Rust 引擎"), store.ready)
                }.padding(12).foregroundStyle(.secondary).font(.system(size: 11))
            }
        }.padding(.horizontal, icons ? 7 : 10).padding(.top, 42).padding(.bottom, 10)
            .frame(width: sidebarSize(icons: icons)).background(SidebarGlass())
    }

    private func dot(_ name: String, _ on: Bool) -> some View {
        HStack(spacing: 7) {
            Circle().fill(on ? Color.green : Color.secondary.opacity(0.5)).frame(width: 6, height: 6)
            Text(name)
        }.accessibilityLabel(name + ", " + (on ? L("已启用") : L("未启用")))
    }

    private func header(tier: WindowTier, sidebarVisible: Bool) -> some View {
        HStack(spacing: 14) {
            Button {
                if tier == .compact { drawer.toggle() } else { expanded.toggle() }
            } label: { Image(systemName: "sidebar.left") }
                .help(L("显示或隐藏侧边栏")).keyboardShortcut("s", modifiers: [.command,.control])
            Text(L(store.section.rawValue)).font(.system(size: 18, weight: .semibold))
            Spacer()
            if store.busy || store.starting { ProgressView().controlSize(.small) }
            if store.ready {
                Button { store.section = .accounts } label: {
                    Label(store.current.string(2).orDash, systemImage: "person.crop.circle")
                        .lineLimit(1).truncationMode(.middle).padding(.horizontal, 12).frame(height: 28)
                        .background(.quaternary, in: Capsule())
                }.help(L("管理账号"))
            }
            Button { store.reload() } label: { Image(systemName: "arrow.clockwise") }
                .disabled(store.busy || store.starting).help(L("刷新状态")).keyboardShortcut("r")
        }.buttonStyle(.plain).padding(.leading, sidebarVisible ? (tier == .medium ? 40 : 22) : 90)
            .padding(.trailing, 20).frame(height: 52)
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
                Text(title).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(title)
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
    @Environment(\.windowTier) private var tier
    @Environment(\.dashboardWidth) private var width
    @ObservedObject var store: Store
    var state: Session { store.session }
    private func amount(_ field: Int) -> String {
        guard state.connected else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(state.stats.int(field)), countStyle: .binary)
    }
    var body: some View {
        let height: CGFloat = width >= 1280 ? 270 : 234
        VStack(spacing: 14) {
            tier.cards {
                ConnectionCard(store: store).frame(height: height)
                TrafficCard(samples: store.samples, connected: state.connected) { store.showTraffic() }.frame(height: height)
            }
            HStack(spacing: 12) {
                metric(L("本次下载"), amount(3), "arrow.down", .blue)
                Divider().frame(height: 32)
                metric(L("本次上传"), amount(2), "arrow.up", .purple)
                Divider().frame(height: 32)
                metric(L("重连次数"), state.connected ? String(state.raw.int(11)) : "—", "arrow.triangle.2.circlepath", .secondary)
                Divider().frame(height: 32)
                metric(L("已启动服务"), store.ready ? "\(state.raw.messages(15).filter { $0.int(2) == 3 }.count)" : "—", "server.rack", .secondary)
            }.modifier(OverviewSurface())
            MonitorCards(store: store, monitor: store.monitor) { sessionDetails }
        }
    }

    private var sessionDetails: some View {
        tier.cards {
            Foldout(title: L("快捷控制"), icon: "switch.2",
                    summary: L("链式代理") + " " + (store.enabled(.chain) ? L("已开启") : L("已关闭"))) {
                let chain = store.profile.message(22) != nil
                Feature(store: store, key: .chain, name: L("链式代理"), icon: "link",
                        hint: chain ? L("通过 WARP 连接已配置的出口") : L("未配置上游出口"), available: chain)
            }
            Foldout(title: L("连接详情"), icon: "slider.horizontal.3",
                    summary: "SOCKS5   " + (state.active(2) ? state.frontend(2)?.strings(3).first ?? "—" : L("未监听"))) {
                Line(L("出口 IP"), "globe") { CopyAddress(text: state.address) }
                Divider()
                Line(L("协议"), "point.3.connected.trianglepath.dotted") {
                    Text(verbatim: state.transportLabel + " · " + state.raw.string(3).orDash)
                }
                Divider()
                Line(L("虚拟网卡"), "network") { Text(state.active(1) ? L("已开启") : L("已关闭")) }
                Divider()
                Line(L("断网保护"), "shield") { Text(state.protection) }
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

    private func metric(_ title: String, _ value: String, _ icon: String, _ tint: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 15, weight: .medium)).foregroundStyle(tint)
                .frame(width: 30, height: 30).background(tint.opacity(0.10), in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
                Text(value).font(.system(size: 19, weight: .semibold)).monospacedDigit()
            }.lineLimit(1).minimumScaleFactor(0.7)
        }.padding(.leading, width >= 900 ? 10 : 0)
            .frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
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
