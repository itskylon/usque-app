import SwiftUI
import AppKit

enum TailscaleMark {
    static let header = image(dot: 6, step: 8)
    static let menu = image(dot: 4, step: 5)

    private static func image(dot: Int, step: Int) -> NSImage {
        let side = dot + 2 * step
        let mark = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            for row in 0..<3 {
                for column in 0..<3 {
                    // AppKit's origin is at the bottom left.
                    let solid = row == 1 || (row == 0 && column == 1)
                    NSColor.black.withAlphaComponent(solid ? 1 : 0.4).setFill()
                    NSBezierPath(ovalIn: NSRect(x: column * step, y: row * step, width: dot, height: dot)).fill()
                }
            }
            return true
        }
        mark.isTemplate = true
        return mark
    }
}

func copyMeshText(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
}

private struct MeshSSHRow: View {
    @ObservedObject var model: Mesh
    let local: MeshDevice
    @State private var confirming = false

    private var subtitle: String {
        switch model.ssh {
        case .disconnected: return L("等待组网就绪")
        case .off: return L("允许获准的 Tailscale 设备登录这台 Mac，仅本次连接有效。")
        case .enabling: return L("正在检查本机 SSH 服务…")
        case .disabling: return L("正在关闭 SSH 转发…")
        case .unavailable: return L("请在「系统设置 → 通用 → 共享」中检查「远程登录」，然后重试。")
        case .failed: return L("无法在 Tailscale 上转发 SSH，请重新连接后重试。")
        case .on: return L("关闭开关或断开组网将结束通过此入口连接的 SSH 会话。")
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal").font(.title3).foregroundStyle(Color.accentColor)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(L("允许远程 SSH 登录")).font(.body.weight(.medium))
                if model.ssh == .on {
                    let command = local.sshCommand()
                    Button { copyMeshText(command) } label: {
                        HStack(spacing: 6) {
                            Text(verbatim: command).font(.system(.callout, design: .monospaced))
                                .lineLimit(1).truncationMode(.middle)
                            Image(systemName: "doc.on.doc").font(.caption)
                        }
                    }.buttonStyle(.borderless).help(L("复制 SSH 命令")).accessibilityLabel(L("复制 SSH 命令") + " " + command)
                }
                Text(subtitle).font(.caption).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(model.ssh == .unavailable || model.ssh == .failed ? Color.orange : .secondary)
            }
            Spacer(minLength: 0)
            if model.ssh.pending { ProgressView().controlSize(.small) }
            Toggle(L("允许远程 SSH 登录"), isOn: Binding(get: { model.ssh.enabled }, set: { enable in
                if enable { confirming = true } else { model.setSSH(false) }
            })).toggleStyle(.switch).labelsHidden().controlSize(.small)
                .disabled(model.ssh == .disconnected || model.ssh.pending)
        }
        .alert(L("允许通过 Tailscale 登录这台 Mac？"), isPresented: $confirming) {
            Button(L("取消"), role: .cancel) {}
            Button(L("允许本次连接")) { model.setSSH(true) }
        } message: {
            Text(String(format: L("获准访问 %@ 的设备可以尝试登录。macOS 将验证用户身份，SSH 服务看到的来源为 127.0.0.1。断开组网后自动关闭。"), local.IP))
        }
    }
}

private struct MeshPrimary: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.padding(.horizontal, 15).frame(height: 35)
            .foregroundStyle(.white).background(Color.blue, in: RoundedRectangle(cornerRadius: 8))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
    }
}

private struct MeshMap: View {
    @Environment(\.colorScheme) var theme
    var peers: [MeshDevice]
    var probes: [String: MeshProbe]
    var welcome = false
    var choose: (MeshDevice) -> Void

    private static let assets = Dictionary(uniqueKeysWithValues:
        ["grid0", "grid1", "hub", "node0", "node1", "node2"].map { name in
            (name, NSImage(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/Mesh/\(name).png")) ?? NSImage())
        })
    private func art(_ name: String) -> some View {
        Image(nsImage: Self.assets[name]!).resizable().allowsHitTesting(false)
    }
    var body: some View {
        GeometryReader { geo in
            let scale = min(geo.size.width / 600, geo.size.height / 250)
            let slots = [CGPoint(x: 105, y: 112), CGPoint(x: 437, y: 88), CGPoint(x: 473, y: 206)]
            ZStack {
                art(theme == .dark ? "grid0" : "grid1")
                ForEach(0..<(welcome ? 3 : min(3, peers.count)), id: \.self) { i in
                    let point = slots[i]
                    let path = welcome ? (i == 2 ? "relay" : "direct") : probes[peers[i].IP]?.path ?? ""
                    let color: Color = path == "relay" ? Color(red: 0.68, green: 0.55, blue: 1) : path == "direct" ? .cyan : .gray
                    let kind = welcome ? i : peers[i].kind
                    Path { line in
                        line.move(to: CGPoint(x: 281, y: 142))
                        line.addQuadCurve(to: point, control: CGPoint(x: (281 + point.x)/2, y: point.y + 26))
                    }.stroke(color, style: StrokeStyle(lineWidth: 2, dash: path == "relay" ? [5, 5] : []))
                        .shadow(color: color, radius: 4)
                    art("node\(kind)").frame(width: 600, height: 250).position(x: point.x, y: point.y - 30)
                    if !welcome {
                        Button { choose(peers[i]) } label: {
                            Color.clear.frame(width: 116, height: 104).contentShape(Rectangle())
                        }.buttonStyle(.plain).position(x: point.x, y: point.y - 30)
                            .help(peers[i].Name).accessibilityLabel(peers[i].Name)
                    }
                }
                art("hub")
            }.frame(width: 600, height: 250).scaleEffect(scale)
                .position(x: geo.size.width/2, y: geo.size.height/2)
        }.clipped().overlay(alignment: .bottomTrailing) {
            if peers.count > 3 { Text("+\(peers.count - 3)").padding(8).background(.thinMaterial, in: Capsule()).padding(10) }
        }
    }
}

private struct MeshSpark: View {
    let samples: [Double]
    var body: some View {
        Canvas { context, size in
            guard samples.count > 1, let low = samples.min(), let high = samples.max() else { return }
            var line = Path()
            for (index, value) in samples.enumerated() {
                let p = CGPoint(x: Double(index) * size.width / Double(samples.count-1),
                                y: size.height - 2 - (value-low) / max(1, high-low) * (size.height-4))
                if index == 0 { line.move(to: p) } else { line.addLine(to: p) }
            }
            context.stroke(line, with: .foreground, lineWidth: 1.5)
        }.frame(width: 56, height: 16)
    }
}

private func pathTitle(_ device: MeshDevice, _ probe: MeshProbe?) -> String {
    if !device.Online { return L("离线") }
    if probe?.failed == true { return L("探测失败") }
    switch probe?.path {
    case "direct": return L("直连")
    case "relay": return L("中继")
    default: return L("未知")
    }
}

struct MeshPage: View {
    @Environment(\.windowTier) private var tier
    let owned: Bool
    @ObservedObject var model = Mesh.shared
    @Environment(\.colorScheme) var theme
    @State private var search = ""
    @State private var only = false
    @State private var selection: MeshDevice?
    @State private var action = ""
    @State private var info = ""
    private var dark: Bool { theme == .dark }
    private var card: Color { dark ? Color(red: 0.13, green: 0.14, blue: 0.15) : .white }
    private var sky: LinearGradient {
        LinearGradient(colors: dark ? [Color(red: 0.09, green: 0.12, blue: 0.2), Color(red: 0.08, green: 0.21, blue: 0.39)] :
            [Color(red: 0.94, green: 0.97, blue: 1), Color(red: 0.85, green: 0.92, blue: 1)], startPoint: .leading, endPoint: .trailing)
    }
    private var online: [MeshDevice] { model.peers.filter(\.Online) }
    private var filtered: [MeshDevice] {
        (only ? online : model.peers).filter {
            search.isEmpty || $0.Name.localizedCaseInsensitiveContains(search) ||
                $0.IP.localizedCaseInsensitiveContains(search) || $0.OS.localizedCaseInsensitiveContains(search)
        }
    }
    private var brand: some View {
        HStack(spacing: 9) {
            Image(nsImage: TailscaleMark.header).accessibilityHidden(true)
            Text("Tailscale").font(.system(size: 20, weight: .semibold))
        }
    }
    var body: some View {
        VStack(spacing: 16) {
            if let local = model.local {
                hero(local).meshCard(card)
                if !owned { Text(L("当前引擎未接入组网代理")).foregroundStyle(.orange) }
                if !model.message.isEmpty { Text(model.message).foregroundStyle(.orange) }
                list.meshCard(card)
            } else { welcome.meshCard(card) }
        }.sheet(item: $selection) { peer in
            if let current = model.peers.first(where: { $0.IP == peer.IP }), let local = model.local {
                MeshDetail(device: current, local: local)
            } else { Text(L("设备已移除")).padding(40) }
        }.alert(L(action == "logout" ? "退出 Tailscale 登录？" : "断开 Tailscale 连接？"),
                 isPresented: Binding(get: { !action.isEmpty }, set: { if !$0 { action = "" } }), presenting: action) { request in
            Button(L("取消"), role: .cancel) {}
            Button(L(request == "logout" ? "退出登录" : "断开连接"), role: .destructive) {
                if request == "logout" { model.logout() } else { model.stop() }
            }
        } message: { request in
            Text(L(request == "logout" ? "再次连接需要重新授权。" : "保留登录状态，WARP 连接不受影响。"))
        }.alert(L("组网设置"), isPresented: Binding(get: { !info.isEmpty }, set: { if !$0 { info = "" } })) {
            Button(L("关闭")) {}
        } message: { Text(info) }
    }

    private var welcome: some View {
        VStack(spacing: 0) {
            MeshMap(peers: [], probes: [:], welcome: true) { _ in }.frame(height: 286).background(sky)
            VStack(spacing: 14) {
                brand.padding(.bottom, 6)
                Text(L("连接你的设备")).font(.system(size: 23, weight: .semibold))
                Text(L("登录后，将这台 Mac 加入你的 Tailscale 网络。\n仅访问组内设备，公司域名继续走 WARP。"))
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).lineSpacing(4)
                if model.active {
                    Button(L("取消")) { model.stop() }.controlSize(.large)
                } else {
                    Button { model.start() } label: {
                        HStack {
                            Text(L(model.remembered ? "重新连接" : "使用 Tailscale 登录"))
                            Image(systemName: model.remembered ? "power" : "arrow.up.right.square")
                        }
                    }.buttonStyle(MeshPrimary())
                }
                Text(model.message.isEmpty ? L("连接后可分别开启远程 SSH 登录和 WARP 共享。") : model.message)
                    .font(.callout).foregroundStyle(.secondary)
            }.padding(.vertical, 36)
        }
    }

    private func hero(_ local: MeshDevice) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        brand
                        Text("●  " + L(model.active && !model.message.isEmpty && model.message != L("退出登录失败") ? "正在连接…" : "已连接")).font(.caption.bold()).foregroundStyle(.mint)
                            .padding(6).background(.mint.opacity(0.12), in: Capsule())
                    }
                    HStack {
                        Text(local.Name).font(.system(size: 29, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.65).help(local.Name)
                        Text(L("本机")).font(.caption).padding(4).background(.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
                    }
                    Button { copyMeshText(local.IP) } label: {
                        HStack { Text(local.IP).font(.system(.body, design: .monospaced)); Image(systemName: "doc.on.doc") }
                    }.buttonStyle(.plain).help(L("复制 IP"))
                    HStack {
                        Button { action = "disconnect" } label: { Label(L("断开连接"), systemImage: "power") }
                        Menu {
                            Text(L("本机") + " · " + local.Name)
                            Button(L("退出登录"), role: .destructive) { action = "logout" }
                        } label: { Image(systemName: "ellipsis") }.menuIndicator(.hidden).fixedSize().help(L("组网设置"))
                    }.controlSize(.large).padding(.top, 6)
                }.frame(width: 265, alignment: .leading).padding(.leading, 26)
                MeshMap(peers: online, probes: model.probes) { selection = $0 }
            }.frame(height: 232).background(sky)
            HStack(spacing: tier == .compact ? 8 : 18) {
                shortcut("network", .blue, "访问范围", L("仅组内设备"), "仅匹配设备的 MagicDNS 名称和 Tailscale IP。")
                Divider()
                shortcut("globe", .purple, "出口节点", L("未使用"), "未启用出口节点和子网路由。")
                Divider()
                shortcut("checkmark.shield", OutletTint.warp, "公司域名", "KNGROUP · WARP", "公司域名固定走 WARP")
            }.padding(.horizontal, tier == .compact ? 12 : 20).padding(.vertical, 16).frame(height: 72)
            Divider().padding(.horizontal, tier == .compact ? 12 : 20)
            MeshSSHRow(model: model, local: local).id(local.IP)
                .padding(.horizontal, tier == .compact ? 12 : 20).padding(.vertical, 14)
            Divider().padding(.horizontal, tier == .compact ? 12 : 20)
            MeshShareRow(model: model).id(local.IP)
                .padding(.horizontal, tier == .compact ? 12 : 20).padding(.vertical, 14)
        }
    }

    private func shortcut(_ icon: String, _ tint: Color, _ title: String, _ value: String, _ note: String) -> some View {
        Button { info = L(note) } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.title3).foregroundStyle(tint).frame(width: 34, height: 34)
                    .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 4) {
                    Text(L(title)).font(.caption).foregroundStyle(.secondary)
                    Text(value).font(.callout.weight(.medium))
                }.lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 0)
                if tier != .compact { Image(systemName: "chevron.right").foregroundStyle(.secondary) }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).help(L(title) + " · " + value)
    }

    private var list: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L("网络设备")).font(.system(size: 16, weight: .semibold))
                Text("\(online.count) " + L("在线") + " · \(model.peers.count) " + L("总计")).foregroundStyle(.secondary)
                Spacer()
                TextField(L("搜索设备或 IP"), text: $search).textFieldStyle(.roundedBorder).frame(width: 178)
                Toggle(L("仅在线"), isOn: $only).toggleStyle(.button)
            }.padding(20)
            HStack {
                Text(L("设备名称")).frame(maxWidth: .infinity, alignment: .leading)
                if tier != .compact { Text("Tailscale IP").frame(width: 165, alignment: .leading) }
                Text(L("连接方式")).frame(width: 112, alignment: .leading)
                Text(L("往返延迟")).frame(width: 156, alignment: .leading)
                Color.clear.frame(width: 14)
            }.font(.caption).foregroundStyle(.secondary).frame(height: 30).padding(.horizontal, 20).background(.primary.opacity(0.045))
            if filtered.isEmpty {
                VStack {
                    Text(L(model.peers.isEmpty ? "暂无其他设备" : "没有匹配的设备"))
                    if only || !search.isEmpty { Button(L("清除筛选")) { search = ""; only = false } }
                }.padding(30)
            }
            LazyVStack(spacing: 0) {
                ForEach(filtered) { peer in
                    Divider()
                    Button { selection = peer } label: { row(peer) }.buttonStyle(.plain)
                }
            }.padding(.horizontal, 20)
        }
    }

    private func row(_ peer: MeshDevice) -> some View {
        let probe = model.probes[peer.IP]
        let relay = probe?.path == "relay"
        let tint: Color = relay ? Color(red: 0.63, green: 0.46, blue: 0.96) : probe?.path == "direct" ? .mint : .secondary
        let accent: Color = !peer.Online ? .secondary : relay ? .purple : .blue
        return HStack {
            HStack(spacing: 12) {
                Image(systemName: peer.icon).font(.title3).foregroundStyle(accent).frame(width: 36, height: 36)
                    .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(alignment: .bottomTrailing) { Circle().fill(peer.Online ? Color.green : .gray).frame(width: 7, height: 7) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(peer.Name).lineLimit(1).truncationMode(.middle).help(peer.Name)
                    Text(tier == .compact ? peer.OS.orDash + " · " + peer.IP : peer.OS.orDash)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(peer.IP)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if tier != .compact {
                Text(peer.IP).font(.system(.callout, design: .monospaced)).lineLimit(1).minimumScaleFactor(0.65)
                    .frame(width: 165, alignment: .leading)
            }
            Label(pathTitle(peer, probe), systemImage: relay ? "point.3.connected.trianglepath.dotted" : probe?.path == "direct" ? "link" : "minus.circle")
                .foregroundStyle(tint).frame(width: 112, alignment: .leading)
            HStack {
                if let ms = probe?.samples.last {
                    MeshSpark(samples: probe?.samples ?? []).foregroundStyle(tint)
                    Text(String(format: "%.1f ms", ms)).monospacedDigit()
                } else { Text("—") }
            }.frame(width: 156, alignment: .leading)
            Image(systemName: "chevron.right").frame(width: 14).foregroundStyle(.secondary)
        }.frame(height: 62).contentShape(Rectangle())
    }
}

private extension View {
    func meshCard(_ color: Color) -> some View {
        background(color).clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(.primary.opacity(0.09)))
    }
}

struct MeshDetail: View {
    let device, local: MeshDevice
    @ObservedObject var model = Mesh.shared
    @Environment(\.dismiss) var dismiss
    private func field(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key).foregroundStyle(.secondary)
            Spacer()
            Text(value).textSelection(.enabled)
        }
    }
    private func node(_ icon: String, _ name: String) -> some View {
        VStack { Image(systemName: icon).font(.title3); Text(name).lineLimit(2).multilineTextAlignment(.center) }
            .frame(maxWidth: .infinity)
    }
    var body: some View {
        let p = model.probes[device.IP]
        let relay = p?.path == "relay"
        let ms = p?.samples.last.map { String(format: " · %.1f ms", $0) } ?? ""
        VStack(spacing: 16) {
            HStack {
                Text(device.Name).font(.headline)
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark.circle") }.keyboardShortcut(.cancelAction).buttonStyle(.plain)
            }
            HStack {
                node("desktopcomputer", local.Name)
                Image(systemName: device.Online && p?.samples.last != nil ? "arrow.right" : "minus")
                if relay {
                    node("network", p?.region.isEmpty == false ? "DERP · " + (p?.region.uppercased() ?? "") : L("中继"))
                    Image(systemName: "arrow.right")
                }
                node(device.icon, device.Name)
            }.foregroundStyle(.blue).padding(14).background(.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
            field(L("设备系统"), device.OS.orDash)
            Divider()
            field("Tailscale IP", device.IP)
            Divider()
            field(L("最近探测"), pathTitle(device,p) + ms)
            if let p { Text(p.date, style: .time).font(.caption).foregroundStyle(.secondary) }
            Divider()
            HStack {
                Text(L("最后在线")).foregroundStyle(.secondary)
                Spacer()
                if device.Online { Text(L("在线")) }
                else if device.Seen > 0 { Text(Date(timeIntervalSince1970: Double(device.Seen)), style: .relative) }
                else { Text(L("未知")) }
            }
            if relay { Text(L("仅此设备经中继，公网出口保持不变。")).foregroundStyle(.secondary) }
            HStack {
                Button { copyMeshText(device.IP) } label: { Label(L("复制 IP"), systemImage: "doc.on.doc") }
                Spacer()
                Button { model.testPeer(device.IP) } label: {
                    Label(L(model.testing.contains(device.IP) ? "正在测试…" : "测试连接"), systemImage: "waveform.path.ecg")
                }.buttonStyle(MeshPrimary()).disabled(!device.Online || model.testing.contains(device.IP))
            }.controlSize(.large)
        }.padding(22).frame(width: 404)
    }
}
