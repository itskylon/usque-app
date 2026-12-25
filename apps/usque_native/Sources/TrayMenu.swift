import AppKit
import SwiftUI

// NSMenu holds targets and delegates weakly. Each item owns its action or
// submenu delegate until the next rebuild. Defer long node lists until hover.
@MainActor private final class TrayHandler: NSObject, NSMenuDelegate {
    let build: (NSMenu) -> Void
    init(_ build: @escaping (NSMenu) -> Void) { self.build = build }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        build(menu)
    }
}

@MainActor private final class TrayAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func invoke(_ sender: NSMenuItem) { run() }
}

@MainActor private extension NSMenuItem {
    func showIcon(_ icon: NSImage?) {
        guard let icon else { return }
        image = icon
        // macOS 27 hides menu images by default. Also support builds using the 26 SDK.
        if responds(to: NSSelectorFromString("setPreferredImageVisibility:")) {
            setValue(1, forKey: "preferredImageVisibility") // NSMenuItemImageVisibilityVisible
        }
    }
}

@MainActor private extension NSMenu {
    @discardableResult
    func entry(_ title: String, key: String = "", enabled: Bool = true, checked: Bool = false,
               action: (() -> Void)? = nil) -> NSMenuItem {
        let item = addItem(withTitle: title, action: nil, keyEquivalent: key)
        if let action {
            let handler = TrayAction(action)
            item.representedObject = handler
            item.target = handler
            item.action = #selector(TrayAction.invoke(_:))
        }
        item.isEnabled = enabled
        item.state = checked ? .on : .off
        return item
    }

    func branch(_ title: String, icon: NSImage? = nil, build: @escaping (NSMenu) -> Void) {
        let item = entry(title)
        item.showIcon(icon)
        let submenu = NSMenu(title: title)
        submenu.autoenablesItems = false
        let handler = TrayHandler(build)
        item.representedObject = handler
        submenu.delegate = handler
        item.submenu = submenu
    }
}

private extension PolicyOutbound {
    var title: String {
        switch self {
        case .rules: return L("规则模式")
        case .warp: return "WARP"
        case .direct: return L("直连")
        }
    }
}

@MainActor enum TrayMenu {
    private static let pinsKey = "pinnedPolicyGroups"

    static func populate(_ menu: NSMenu, store: Store, navigate: @escaping (SectionID) -> Void) {
        let summary = NSHostingView(rootView: TraySummary(store: store))
        summary.frame.size = summary.fittingSize
        menu.entry("Usque · " + store.session.label, enabled: false).view = summary
        let center = store.policies
        let groups = center.library.snapshot.groups.filter { $0.name != "KNGROUP" }
        menu.addItem(.separator())
        let warp = store.warpOn, systemProxy = store.systemProxyOn
        menu.entry(store.modeTitle, enabled: false)
        menu.entry("WARP", enabled: !store.modeBusy, checked: warp) {
            guard !store.modeBusy, store.warpOn == warp else { return }
            store.setWarp(!warp)
        }
        menu.entry(L("系统代理"), enabled: !store.modeBusy, checked: systemProxy) {
            guard !store.modeBusy, store.systemProxyOn == systemProxy else { return }
            store.setSystemProxy(!systemProxy)
        }
        menu.addItem(.separator())
        menu.branch(L("出站模式") + "  ·  " + center.outbound.title) { modes in
            for mode in PolicyOutbound.allCases {
                modes.entry(mode.title, enabled: !center.busy, checked: center.outbound == mode) {
                    Task { await center.setOutbound(mode) }
                }
            }
            modes.addItem(.separator())
            modes.entry(L("仅影响分流入口的新连接"), enabled: false)
            modes.entry(L("公司域名固定走 WARP"), enabled: false)
        }
        menu.addItem(.separator())
        let company = menu.entry("KNGROUP  ·  " + L("WARP（固定）"), enabled: false)
        company.showIcon(NSImage(systemSymbolName: "lock.shield", accessibilityDescription: nil))
        if center.active && center.ports == PolicyPorts() {
            menu.entry(L("当前 WARP 未就绪，公司请求将被阻止。"), enabled: false)
        }

        let routes = center.routes
        let saved = UserDefaults.standard.stringArray(forKey: pinsKey)
        let pins = Set(saved ?? groups.filter {
            $0.isClaude || $0.name.lowercased().contains("chatgpt") || $0.name.lowercased().contains("auto")
        }.map(\.name))
        for group in groups where pins.contains(group.name) {
            addGroup(group, to: menu, center: center, pins: pins, routes: routes)
        }
        let mesh = Mesh.shared
        let state = mesh.local != nil ? String(format: L("%@ 台在线"), String(mesh.peers.filter(\.Online).count))
            : mesh.active ? L("正在连接…") : L("未连接")
        menu.entry("Tailscale  ·  " + state) { navigate(.mesh) }.showIcon(TailscaleMark.menu)
        let remaining = groups.filter { !pins.contains($0.name) }
        if !remaining.isEmpty {
            let grid = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
            menu.branch(L("更多策略组") + "  ·  \(remaining.count)", icon: grid) { more in
                for group in remaining {
                    addGroup(group, to: more, center: center, pins: pins, routes: routes)
                }
            }
        }
        if groups.isEmpty {
            menu.entry(L("导入策略组与规则") + "…") { navigate(.groups) }
        }
        menu.addItem(.separator())
        if !center.notice.isEmpty { menu.entry(L(center.notice), enabled: false) }
        menu.entry(L("实时请求"), key: "d") { navigate(.requests) }
        menu.entry(L("测试全部节点"), key: "t", enabled: !center.busy && !center.supported.isEmpty) {
            Task { await center.measure() }
        }
        menu.entry(L("复制终端代理命令"), key: "c", enabled: center.active) {
            guard center.active else { return }
            let command = "export http_proxy=http://127.0.0.1:1090 https_proxy=http://127.0.0.1:1090 all_proxy=socks5h://127.0.0.1:1090"
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
        }
    }

    private static func compact(_ name: String) -> String {
        name.count <= 24 ? name : String(name.prefix(12)) + "…" + String(name.suffix(10))
    }

    private static func addGroup(_ group: PolicyGroup, to menu: NSMenu, center: PolicyCenter,
                                 pins: Set<String>, routes: [String: [String]]) {
        let current = routes[group.name]?.first ?? "REJECT"
        let manual = group.type == "select"
        // Keep the imported name intact for pinning, lookup and policy selection.
        let name = group.name.hasPrefix("🏠 ") ? String(group.name.dropFirst(2)) : group.name
        let isMesh = name == "Tailscale" || name.hasPrefix("Tailscale ")
        let title = compact(isMesh ? name : group.name) + "  ·  " + compact(center.outletTitle(current))
        menu.branch(title, icon: isMesh ? TailscaleMark.menu : nil) { sub in
            let pinned = pins.contains(group.name)
            sub.entry(L(pinned ? "取消置顶" : "置顶")) {
                var updated = pins
                if pinned { updated.remove(group.name) } else { updated.insert(group.name) }
                UserDefaults.standard.set(updated.sorted(), forKey: pinsKey)
            }
            let nodes = Set(center.additionalNodes)
            let members = Set(group.options.flatMap { routes[$0] ?? [] }).intersection(nodes)
            sub.entry(L("测试本组延迟"), enabled: !members.isEmpty && !center.busy) {
                Task { await center.measure(subset: members) }
            }
            sub.addItem(.separator())
            let fixed = center.fixedNodes[group.name]
            if manual {
                sub.entry(L("手动选择"), enabled: false)
            } else {
                sub.entry(group.type == "fallback" ? L("故障切换") : L("自动测速"),
                          enabled: fixed != nil && !center.busy, checked: fixed == nil) {
                    Task { await center.fixNode(nil, in: group) }
                }
            }
            @MainActor func option(_ name: String, in list: NSMenu) {
                let target = routes[name]?.first
                let label = center.outletTitle(name)
                var detail = ""
                if let target, nodes.contains(target) {
                    let delay = center.latency[target]
                    detail = "  ·  " + (center.testing.contains(target) ? "…" :
                        delay.map { $0 < 0 ? L("超时") : "\($0) ms" } ?? "—")
                } else if target == nil { detail = "  ·  " + L("不可用") }
                let selected = manual ? group.selected == name : fixed == name
                let eligible = manual ? target != nil : nodes.contains(name)
                let item = list.entry(compact(label) + detail, enabled: eligible && !center.busy,
                                      checked: selected) {
                    Task {
                        if manual { await center.choose(group, name) }
                        else { await center.fixNode(name, in: group) }
                    }
                }
                item.toolTip = label
            }
            for name in group.options { option(name, in: sub) }
            if manual {
                let known = Set(group.options)
                let extras = center.additionalNodes.filter { !known.contains($0) }
                if !extras.isEmpty {
                    sub.branch(L("订阅来源")) { extra in
                        for name in extras { option(name, in: extra) }
                    }
                }
                let chains = center.chains.filter { !known.contains($0.target) && !$0.hops.contains(group.name) }
                if !group.isClaude && !chains.isEmpty {
                    sub.branch(L("代理链")) { extra in
                        for chain in chains { option(chain.target, in: extra) }
                    }
                }
            }
        }
    }
}
