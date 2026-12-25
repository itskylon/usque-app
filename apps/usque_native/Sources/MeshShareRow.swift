import SwiftUI

struct MeshShareRow: View {
    @ObservedObject var model: Mesh
    @State private var selecting = false
    @State private var verifying = false
    @State private var verifyFailed = false

    private var subtitle: String {
        if !model.share.enabled, !model.shareRequirement.isEmpty { return model.shareRequirement }
        switch model.share {
        case .disconnected: return L("等待组网就绪")
        case .off: return L("让选定的 Tailscale 设备通过本机 WARP 访问公司网站。")
        case .enabling: return L("正在开启 WARP 共享…")
        case .disabling: return L("正在关闭 WARP 共享…")
        case .on: return L("在获准设备上，将公司域名的 HTTP 代理设为此地址。断开连接后共享自动关闭。")
        case .unavailable, .failed: return L("共享不可用，请检查 WARP 和组网连接后重新选择设备。")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "personalhotspot").font(.title3).foregroundStyle(Color.accentColor)
                    .frame(width: 34, height: 34)
                    .background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("WARP 共享")).font(.body.weight(.medium))
                    if model.share == .on {
                        Button { copyMeshText(model.shareAddress) } label: {
                            HStack(spacing: 6) {
                                Text(verbatim: model.shareAddress).font(.system(.callout, design: .monospaced))
                                    .lineLimit(1).truncationMode(.middle)
                                Image(systemName: "doc.on.doc").font(.caption)
                            }
                        }.buttonStyle(.borderless).help(L("复制地址"))
                            .accessibilityLabel(L("复制地址") + " " + model.shareAddress)
                    }
                    Text(subtitle).font(.caption).fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(model.share == .unavailable || model.share == .failed ? Color.orange : .secondary)
                }
                Spacer(minLength: 0)
                if model.needsCompanyList {
                    Button(L("核对 Company.list")) {
                        verifying = true
                        Task {
                            verifyFailed = !(await model.verifyCompanyList())
                            verifying = false
                        }
                    }.disabled(verifying)
                }
                if model.share.pending || verifying { ProgressView().controlSize(.small) }
                Toggle(L("WARP 共享"), isOn: Binding(get: { model.share.enabled }, set: { enable in
                    if enable { selecting = true } else { model.setShare(false) }
                })).toggleStyle(.switch).labelsHidden().controlSize(.small)
                    .disabled(model.share.pending || model.share == .disconnected ||
                              (!model.share.enabled && !model.shareRequirement.isEmpty))
            }
            if model.needsCompanyList && verifyFailed {
                Text(L("请检查 Surge 本地缓存中的公司清单是否与已导入的规则一致。"))
                    .font(.caption).foregroundStyle(.orange).padding(.leading, 44)
            }
            if model.share == .on {
                MeshShareTraffic(model: model).padding(.leading, 44)
            }
        }
        .sheet(isPresented: $selecting) { MeshSharePicker(model: model) }
    }
}

private struct MeshShareTraffic: View {
    @ObservedObject var model: Mesh
    @State private var expanded = true

    var body: some View {
        DisclosureGroup(L("本次共享流量"), isExpanded: $expanded) {
            ForEach(model.peers) { peer in
                if let id = peer.ID, let usage = model.shareUsage[id] {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: peer.Name).lineLimit(1).truncationMode(.middle).help(peer.Name)
                            Text(verbatim: peer.IP).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        amount(usage.download, title: L("下载"), icon: "arrow.down", tint: .blue)
                        amount(usage.upload, title: L("上传"), icon: "arrow.up", tint: .purple)
                    }.padding(.vertical, 4)
                }
            }
        }.font(.callout)
    }

    private func amount(_ bytes: UInt64, title: String, icon: String, tint: Color) -> some View {
        let value = TrafficSize(Double(bytes)).label
        return HStack(spacing: 4) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(verbatim: value).monospacedDigit()
        }.frame(width: 100, alignment: .trailing)
            .accessibilityElement(children: .ignore).accessibilityLabel(title + " " + value).help(title)
    }
}

private struct MeshSharePicker: View {
    @ObservedObject var model: Mesh
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<String>()
    @State private var failed = false

    private var candidates: [MeshDevice] {
        model.peers.filter { $0.validAddress && $0.ID?.isEmpty == false }
    }

    var body: some View {
        let peers = candidates
        let available = Set(peers.compactMap(\.ID))
        VStack(alignment: .leading, spacing: 14) {
            Label(L("WARP 共享"), systemImage: "personalhotspot").font(.title2.bold())
            Text(L("请仅在公司允许时开启。所选设备将使用这台 Mac 的组织身份，只能通过此代理访问公司域名的 HTTP 和 HTTPS 网站。"))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(L("允许的设备")).font(.headline)
                Spacer()
                Text("\(selected.count) / 128").monospacedDigit().foregroundStyle(.secondary)
            }
            if peers.isEmpty {
                Text(L("暂无其他设备")).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 20)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(peers) { peer in
                            if let id = peer.ID {
                                Toggle(isOn: Binding(get: { selected.contains(id) }, set: { checked in
                                    if checked { selected.insert(id) } else { selected.remove(id) }
                                    failed = false
                                })) {
                                    HStack(spacing: 10) {
                                        Image(systemName: peer.icon).foregroundStyle(.secondary).frame(width: 22)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(verbatim: peer.Name).lineLimit(1).truncationMode(.middle).help(peer.Name)
                                            Text(verbatim: peer.IP).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Text(L(peer.Online ? "在线" : "离线")).font(.caption).foregroundStyle(.secondary)
                                    }.contentShape(Rectangle())
                                }.toggleStyle(.checkbox).padding(.horizontal, 10).frame(height: 48)
                                    .disabled(selected.count >= 128 && !selected.contains(id))
                            }
                        }
                    }
                }.frame(height: min(CGFloat(peers.count) * 48, 240))
                    .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
            }
            if !model.shareRequirement.isEmpty {
                Text(model.shareRequirement).foregroundStyle(.orange)
            } else if failed {
                Text(L("共享不可用，请检查 WARP 和组网连接后重新选择设备。")).foregroundStyle(.orange)
            } else {
                Text(L("仅本次连接有效。WARP 或 Tailscale 断开后，共享自动关闭。"))
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("开启共享")) {
                    if model.setShare(true, ids: selected) { dismiss() } else { failed = true }
                }.buttonStyle(.borderedProminent)
                    .disabled(selected.isEmpty || !selected.isSubset(of: available) || !model.shareRequirement.isEmpty ||
                              model.share.pending || model.share.enabled || model.share == .disconnected)
            }
        }.padding(22).frame(width: 468)
            .onChange(of: available) { selected.formIntersection($0) }
            .onChange(of: model.share) { if $0.enabled || $0 == .disconnected { dismiss() } }
    }
}
