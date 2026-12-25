import SwiftUI

struct ChainPanel: View {
    @ObservedObject var center: PolicyCenter
    @State private var editor: ProxyChain?
    @State private var removing: ProxyChain?

    var body: some View {
        Panel(L("代理链") + "  ·  \(center.chains.count)") {
            HStack {
                Text(L("保存后，可在手动策略组或路由优先级中选择代理链。"))
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button { editor = ProxyChain() } label: {
                    Label(L("添加代理链"), systemImage: "plus")
                }.buttonStyle(.borderedProminent)
            }.padding(.bottom, 6)
            ForEach(center.chains) { chain in
                Divider()
                let problem = center.chainProblem(chain)
                Line(chain.name, "link", note: path(chain)) {
                    if center.testing.contains(chain.target) { ProgressView().controlSize(.small) }
                    Button(L("测试连接")) { Task { await center.testChain(chain) } }.disabled(problem != nil)
                    Button(L("编辑")) { editor = chain }
                    Button(role: .destructive) { removing = chain } label: { Image(systemName: "trash") }
                        .help(L("删除代理链")).accessibilityLabel(L("删除代理链"))
                }
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        .font(.callout).padding(.bottom, 8)
                } else if let result = center.chainResults[chain.target], !center.testing.contains(chain.target) {
                    Text(result).font(.callout).textSelection(.enabled).padding(.leading, 40).padding(.bottom, 8)
                }
            }
        }
        .disabled(center.busy)
        .sheet(item: $editor) { chain in ChainEditor(center: center, draft: chain) }
        .alert(L("删除代理链"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { chain in
            Button(L("取消"), role: .cancel) {}
            Button(L("删除"), role: .destructive) { Task { await center.removeChain(chain) } }
        } message: { chain in Text(chain.name) }
    }

    private func path(_ chain: ProxyChain) -> String {
        let entry: String
        switch chain.via {
        case .direct: entry = L("本机")
        case .warp: entry = "WARP"
        case .mesh: entry = "Tailscale · \(chain.peer.type.uppercased()) \(chain.peer.host):\(chain.peer.port)"
        }
        return ([entry] + chain.hops).joined(separator: "  →  ")
    }
}

private struct ChainEditor: View {
    @ObservedObject var center: PolicyCenter
    @State var draft: ProxyChain
    @Environment(\.dismiss) private var dismiss
    @State private var attempted = false

    private var minimum: Int {
        switch draft.via {
        case .direct: return 2
        case .warp: return 1
        case .mesh: return 0
        }
    }

    var body: some View {
        let nodes = center.additionalNodes
        let groups = center.chainGroups
        let editing = center.chains.contains { $0.id == draft.id }
        let problem = center.chainProblem(draft)
        VStack(alignment: .leading, spacing: 12) {
            Text(editing ? L("编辑代理链") : L("添加代理链")).font(.title2.bold())
            TextField(L("代理链名称"), text: $draft.name)
            Picker(L("连接方式"), selection: $draft.via) {
                Text(L("直连")).tag(ChainEntry.direct)
                Text("WARP").tag(ChainEntry.warp)
                Text("Tailscale").tag(ChainEntry.mesh)
            }.pickerStyle(.segmented)
                .onChange(of: draft.via) { _ in
                    draft.hops.removeAll(where: \.isEmpty)
                    while draft.hops.count < minimum { draft.hops.append("") }
                }
            if draft.via == .mesh { ChainPeerFields(peer: $draft.peer) }
            Divider()
            HStack {
                Text(L("按顺序连接，最后一跳为出口。")).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button { draft.hops.append("") } label: {
                    Label(L("添加一跳"), systemImage: "plus")
                }.disabled((nodes.isEmpty && groups.isEmpty) || draft.hops.count >= (draft.via == .mesh ? 3 : 4))
            }
            ForEach(Array(draft.hops.enumerated()), id: \.offset) { index, name in
                hop(index, name: name, nodes: nodes, groups: groups)
            }
            if nodes.isEmpty && groups.isEmpty && !draft.hops.isEmpty {
                Text(L("请先导入可用的代理节点。")).font(.callout).foregroundStyle(.orange)
            } else if let problem, !draft.name.isEmpty {
                Text(problem).font(.callout).foregroundStyle(.orange)
            }
            if attempted && !center.notice.isEmpty { Text(L(center.notice)).foregroundStyle(.red) }
            HStack {
                if center.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("保存")) {
                    attempted = true
                    Task { if await center.saveChain(draft) { dismiss() } }
                }.keyboardShortcut(.defaultAction).disabled(problem != nil)
            }
        }.textFieldStyle(.roundedBorder).padding(24).frame(width: 540)
            .disabled(center.busy).interactiveDismissDisabled(center.busy)
    }

    private func hop(_ index: Int, name: String, nodes: [String], groups: [String]) -> some View {
        HStack {
            Text(String(index + (draft.via == .mesh ? 2 : 1))).monospacedDigit().foregroundStyle(.secondary)
            Picker(L("选择节点或策略组"), selection: Binding(get: { name }, set: { draft.hops[index] = $0 })) {
                if name.isEmpty { Text(L("选择节点或策略组")).tag("") }
                else if !nodes.contains(name) && !groups.contains(name) {
                    Text(name + " · " + L("未匹配节点")).tag(name)
                }
                if !groups.isEmpty {
                    Section(L("策略分组")) {
                        ForEach(groups, id: \.self) { group in Text(group).tag(group) }
                    }
                }
                if !nodes.isEmpty {
                    Section(L("代理节点")) {
                        ForEach(nodes, id: \.self) { node in Text(node).tag(node) }
                    }
                }
            }.labelsHidden().lineLimit(1)
            Button { draft.hops.swapAt(index, index - 1) } label: { Image(systemName: "chevron.up") }
                .disabled(index == 0).help(L("上移")).accessibilityLabel(L("上移"))
            Button { draft.hops.swapAt(index, index + 1) } label: { Image(systemName: "chevron.down") }
                .disabled(index + 1 == draft.hops.count).help(L("下移")).accessibilityLabel(L("下移"))
            Button { draft.hops.remove(at: index) } label: { Image(systemName: "minus") }
                .disabled(draft.hops.count <= minimum).help(L("移除这一跳")).accessibilityLabel(L("移除这一跳"))
        }
    }
}

private struct ChainPeerFields: View {
    @Binding var peer: ProxyNode
    @ObservedObject private var mesh = Mesh.shared
    @State private var port = ""

    var body: some View {
        Text(L("第一跳使用 Tailscale 设备上已运行的代理，可直接作为出口。"))
            .font(.callout).foregroundStyle(.secondary)
        HStack {
            Menu(L("组网设备")) {
                ForEach(mesh.peers) { device in
                    Button(device.Name + " · " + device.IP + (device.Online ? "" : " · " + L("离线"))) {
                        peer.host = device.IP
                    }
                }
            }.fixedSize().disabled(mesh.peers.isEmpty)
            TextField(L("设备 IP 或域名"), text: $peer.host)
            Picker(L("代理协议"), selection: $peer.type) {
                Text("SOCKS5").tag("socks5")
                Text("HTTP").tag("http")
            }.labelsHidden().frame(width: 106)
            TextField(L("端口"), text: $port).frame(width: 74)
                .onAppear { port = peer.port == 0 ? "" : String(peer.port) }
                .onChange(of: port) { peer.port = Int($0) ?? 0 }
        }
        .onChange(of: [peer.host, String(peer.port), peer.type]) { _ in
            peer.username = ""
            peer.password = ""
        }
        HStack {
            TextField(L("用户名（可选）"), text: $peer.username)
            SecureField(L("密码（可选）"), text: $peer.password)
        }
    }
}
