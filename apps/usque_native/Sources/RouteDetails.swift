import SwiftUI

struct RouteStrip: View {
    let nodes: [RouteNode]
    let site: TestSite?
    let observation: SiteObservation?
    let origin: OriginLocator
    let network: OriginNetwork
    @Environment(\.colorScheme) private var scheme
    @State private var selected: RouteNode.Role?
    @State private var choosingCity = false

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.width < CGFloat(nodes.count) * 193
            let divider: CGFloat = compact ? 24 : 51
            let margin: CGFloat = compact ? 16 : 29
            let count = CGFloat(max(1, nodes.count))
            let width = max(114, (proxy.size.width - 2 * margin - (count - 1) * divider) / count)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(nodes) { node in
                        if node.role != .local {
                            connector(dashed: node.dashed).frame(width: divider)
                        }
                        Button {
                            if node.role == .local { choosingCity = true } else { selected = node.role }
                        } label: {
                            nodeLabel(node, compact: compact)
                                .frame(width: width, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(node.title + " · " + node.name)
                        .popover(isPresented: Binding(get: { selected == node.role }, set: { if !$0 { selected = nil } })) {
                            RouteNodeDetails(node: node, site: site, observation: observation)
                        }
                    }
                }.padding(.horizontal, margin).frame(height: proxy.size.height)
            }
        }.sheet(isPresented: $choosingCity) { OriginSheet(locator: origin, network: network) }
    }

    private func connector(dashed: Bool) -> some View {
        Canvas { context, size in
            let mid = size.height / 2
            let end = size.width - 6
            var line = Path()
            line.move(to: CGPoint(x: 4, y: mid))
            line.addLine(to: CGPoint(x: end, y: mid))
            context.stroke(line, with: .color(.secondary), style: StrokeStyle(lineWidth: 1.25, dash: dashed ? [4, 4] : []))
            var tip = Path()
            tip.move(to: CGPoint(x: end - 5, y: mid - 5))
            tip.addLine(to: CGPoint(x: end, y: mid))
            tip.addLine(to: CGPoint(x: end - 5, y: mid + 5))
            context.stroke(tip, with: .color(.secondary), lineWidth: 1.4)
        }.frame(height: 20)
    }

    private func nodeLabel(_ node: RouteNode, compact: Bool) -> some View {
        let tint = node.role.color(dark: scheme == .dark)
        let dimension: CGFloat = compact ? 30 : 39
        return HStack(spacing: compact ? 7 : 12) {
            Image(systemName: node.symbol).font(.system(size: compact ? 14 : 17, weight: .medium))
                .frame(width: dimension, height: dimension).foregroundStyle(tint)
                .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: compact ? 9 : 12))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(node.title)
                    if node.role == .local {
                        Image(systemName: "chevron.down").imageScale(.small).accessibilityHidden(true)
                    }
                }.font(.system(size: compact ? 11 : 12)).foregroundStyle(.secondary)
                Text(verbatim: node.name).font(.system(size: compact ? 13 : 15, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            .lineLimit(1).minimumScaleFactor(0.8).truncationMode(.tail)
        }.padding(.leading, node.role == .local ? 0 : compact ? 0 : 12)
    }
}

private struct RouteNodeDetails: View {
    let node: RouteNode
    let site: TestSite?
    let observation: SiteObservation?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Label(node.title, systemImage: node.symbol).font(.headline)
            Text(verbatim: node.name).font(.title2.weight(.semibold)).textSelection(.enabled)
            switch node.role {
            case .ingress:
                if !node.code.isEmpty {
                    LabeledContent(node.fromTrace ? L("Trace 机房") : L("握手机房"), value: node.code)
                }
                Text(node.ingressExplanation).foregroundStyle(.secondary)
            case .exit:
                Text(L("会话出口按 IP 估算。")).foregroundStyle(.secondary)
            case .site:
                if let site { Text(verbatim: site.title).textSelection(.enabled).lineLimit(3) }
                if let result = observation {
                    LabeledContent(result.detail, value: ms(result.ttfb))
                }
                Text(L("目标为此次 HTTPS 连接的对端，可能是 CDN 节点。")).foregroundStyle(.secondary)
            case .local, .relay: EmptyView()
            }
            if !node.address.isEmpty {
                Divider()
                if node.role == .site || node.role == .exit {
                    LabeledContent(L("IP 类型"), value: node.address.contains(":") ? "IPv6" : "IPv4")
                }
                HStack {
                    Text(verbatim: node.address).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    Spacer(minLength: 3)
                    Button {
                        copyRouteText(node.address)
                        copied = true
                    } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
                    .buttonStyle(.plain).accessibilityLabel(L("复制地址")).help(L("复制地址"))
                }
            }
            if let date = node.date {
                LabeledContent(L("最后更新"), value: date.formatted(date: .abbreviated, time: .standard))
                    .foregroundStyle(.secondary).font(.caption)
            }
        }.frame(width: 275, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding(18)
    }
}

private func copyRouteText(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

struct RouteExplanation: View {
    let nodes: [RouteNode]
    @Binding var locate: Bool
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text(L("路径说明")).font(.headline)
                Spacer()
                Button(copied ? L("已复制") : L("复制摘要")) {
                    copyRouteText(RouteNode.summary(nodes))
                    copied = true
                }.controlSize(.small)
            }
            Text(L("地图示意逻辑连接顺序，虚线表示不可见的路径。会话出口来自独立探测，可能与网站实际出口不同。"))
            Text(L("光点仅表示连接方向，移动速度不代表实际网速。"))
            if let ingress = nodes.first(where: { $0.role == .ingress }) {
                Text(ingress.ingressExplanation)
            }
            Text(L("通过当前 Usque 连接发送 HTTPS HEAD 请求，不跟随重定向。"))
            Divider()
            RouteLocationToggle(locate: $locate)
        }.frame(width: 312).fixedSize(horizontal: false, vertical: true).padding(17)
    }
}

private struct RouteLocationToggle: View {
    @Binding var locate: Bool
    var body: some View {
        Toggle(L("定位目标 IP"), isOn: $locate)
        Text(L("开启后，使用当前连接向 ip.sb 查询目标公网 IP 的归属地。"))
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

struct RouteDestinationPicker: View {
    let sites: [TestSite]
    let selected: TestSite?
    let enabled: Bool
    @Binding var locate: Bool
    let choose: (TestSite?) -> Void
    let custom: () -> Void

    // Overview permits the same site on two routes. Here every request uses
    // the active tunnel, so show each URL once.
    private var destinations: [TestSite] {
        var seen = Set<URL>()
        return sites.filter { seen.insert($0.url).inserted }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            option(nil)
            Divider()
            Text(L("经 Usque 检测")).font(.headline)
            ForEach(destinations) { target in option(target).disabled(!enabled) }
            Button(action: custom) { Label(L("其他网站…"), systemImage: "plus") }
                .buttonStyle(.link).disabled(!enabled)
            Text(L("通过当前 Usque 连接发送 HTTPS HEAD 请求，不跟随重定向。"))
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            RouteLocationToggle(locate: $locate)
            if !enabled { Text(L("暂无法检测")).font(.caption).foregroundStyle(.secondary) }
        }.frame(width: 295).fixedSize(horizontal: false, vertical: true).padding(17)
    }

    private func option(_ target: TestSite?) -> some View {
        Button { choose(target) } label: {
            HStack {
                Image(systemName: target == nil ? "network" : "globe").foregroundStyle(Color.accentColor)
                Text(verbatim: target?.title ?? L("当前连接")).lineLimit(1).truncationMode(.middle)
                Spacer()
                if selected?.url == target?.url { Image(systemName: "checkmark") }
            }.frame(minHeight: 18).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct RouteSiteEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var locate: Bool
    let submit: (TestSite) -> Void
    @State private var text = ""

    var body: some View {
        let target = TestSite(text, warp: true)
        VStack(alignment: .leading, spacing: 14) {
            Text(L("检测网站")).font(.title2.bold())
            TextField(L("请输入 HTTPS 网站地址"), text: $text)
                .textFieldStyle(.roundedBorder)
            if target == nil && !text.isEmpty {
                Text(L("网站地址无效")).font(.callout).foregroundStyle(.red)
            }
            Text(L("通过当前 Usque 连接发送 HTTPS HEAD 请求，不跟随重定向。")).foregroundStyle(.secondary)
            RouteLocationToggle(locate: $locate)
            HStack {
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("检测")) {
                    if let target { dismiss(); submit(target) }
                }.disabled(target == nil).keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 395)
    }
}

struct RouteCityPicker: View {
    @Environment(\.dismiss) private var dismiss
    let previous: RouteAtlas.City?
    let choose: (RouteAtlas.City) -> Void
    @State private var search = ""

    private var cities: [RouteAtlas.City] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty { return RouteAtlas.shared.cities }
        return RouteAtlas.shared.cities.filter {
            $0.names.contains { $0.localizedCaseInsensitiveContains(term) }
                || $0.country.caseInsensitiveCompare(term) == .orderedSame
                || $0.region.localizedCaseInsensitiveContains(term)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(L("选择城市")).font(.title2.bold())
            Text(L("仅保存在本机，用作路径起点。")).foregroundStyle(.secondary)
            TextField(L("搜索城市"), text: $search).textFieldStyle(.roundedBorder)
            if search.isEmpty, let previous {
                HStack {
                    Text(L("上次选择")).foregroundStyle(.secondary)
                    Button { choose(previous); dismiss() } label: { Text(verbatim: previous.label) }
                        .buttonStyle(.link)
                }
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(cities) { city in
                        Button { choose(city); dismiss() } label: {
                            HStack {
                                Text(verbatim: city.name)
                                Spacer()
                                Text(verbatim: city.region).foregroundStyle(.secondary)
                            }.padding(.vertical, 7).padding(.horizontal, 10).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }.id(search).frame(height: 280)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(21).frame(width: 390)
    }
}
