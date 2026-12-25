import SwiftUI

private extension PriorityRow {
    var title: String { kind == .user ? name : L(name) }
    var locked: Bool { kind == .company || kind == .final }
    var icon: (String, Color) {
        switch kind {
        case .company: return ("lock.shield.fill", OutletTint.warp)
        case .mesh: return ("point.3.connected.trianglepath.dotted", OutletTint.mesh)
        case .custom, .user: return ("slider.horizontal.3", .purple)
        case .apps: return ("square.grid.2x2.fill", .indigo)
        case .direct: return ("arrow.up.right.circle.fill", OutletTint.direct)
        case .final: return ("globe", .secondary)
        }
    }
}

struct PriorityPage: View {
    @Environment(\.windowTier) private var tier
    @ObservedObject var center: PolicyCenter
    @State private var editor: PriorityRow?
    @State private var removing: PriorityRow?
    @State private var reset = false
    @State private var hovered: String?
    @State private var dragPrefix = UUID().uuidString
    @State private var saving = false

    var body: some View {
        let rows = center.priorities
        VStack(spacing: 14) {
            if !center.notice.isEmpty {
                Label(L(center.notice), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
            }
            Panel(L("路由优先级")) {
                HStack(spacing: 10) {
                    Text(L("从上到下依次匹配，拖动调整顺序。"))
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    if saving { ProgressView().controlSize(.small) }
                    Button(L("恢复默认")) { reset = true }
                        .disabled(rows == PriorityRow.reset(rows))
                    Button {
                        editor = .user(name: "", target: "DIRECT", entries: "")
                    } label: {
                        Label(L("添加规则组"), systemImage: "plus")
                    }.buttonStyle(.borderedProminent)
                }.padding(.bottom, 10)
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    Divider()
                    if row.locked {
                        line(row, index, rows)
                    } else {
                        line(row, index, rows)
                            .background(hovered == row.id ? Color.accentColor.opacity(0.1) : .clear,
                                        in: RoundedRectangle(cornerRadius: 8))
                            .dropDestination(for: String.self) { payload, _ in
                                guard !center.busy, !saving, payload.count == 1,
                                      let from = rows.firstIndex(where: { dragPrefix + $0.id == payload[0] }),
                                      from != index, !rows[from].locked else { return false }
                                move(rows, from: from, to: index)
                                return true
                            } isTargeted: { inside in
                                if inside { hovered = row.id }
                                else if hovered == row.id { hovered = nil }
                            }
                    }
                }
                Divider()
                Label(center.active ? L("分流已启用，调整后对新连接生效。") : L("分流未启用，可先保存并预览规则。"),
                      systemImage: center.active ? "checkmark.circle.fill" : "info.circle")
                    .font(.callout).foregroundStyle(.secondary).padding(.top, 11)
            }
            PriorityPreview(center: center)
        }
        .disabled(center.busy || saving)
        .sheet(item: $editor) { row in
            PriorityEditor(center: center, draft: row)
        }
        .alert(L("删除规则组"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { row in
            Button(L("取消"), role: .cancel) {}
            Button(L("删除"), role: .destructive) { save(rows.filter { $0.id != row.id }) }
        } message: { row in Text(row.name) }
        .alert(L("恢复默认"), isPresented: $reset) {
            Button(L("取消"), role: .cancel) {}
            Button(L("恢复默认")) { save(PriorityRow.reset(rows)) }
        } message: { Text(L("重置内置规则的顺序、开关和出口，保留你添加的规则组。")) }
    }

    private func save(_ rows: [PriorityRow]) {
        guard !saving, !center.busy else { return }
        saving = true
        Task {
            _ = await center.savePriorities(rows)
            saving = false
        }
    }

    private func move(_ rows: [PriorityRow], from: Int, to: Int) {
        guard rows.indices.contains(to), !rows[to].locked, !rows[from].locked else { return }
        var next = rows
        next.insert(next.remove(at: from), at: to)
        save(next)
    }

    private func line(_ row: PriorityRow, _ index: Int, _ rows: [PriorityRow]) -> some View {
        tier.row(spacing: tier == .compact ? 2 : 10) {
            HStack(spacing: 10) {
                if row.locked {
                    Image(systemName: "lock.fill").foregroundStyle(.secondary).frame(width: 18)
                        .accessibilityLabel(L("顺序固定"))
                } else {
                    Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
                        .frame(width: 18, height: 36).contentShape(Rectangle())
                        .draggable(dragPrefix + row.id) {
                            Label(row.title, systemImage: row.icon.0).padding(10).background(.regularMaterial)
                        }
                }
                Text(String(format: "%02d", index + 1)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Image(systemName: row.icon.0).foregroundStyle(row.icon.1)
                    .frame(width: 29, height: 29).background(row.icon.1.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
                Text(row.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.title)
                if row.kind == .final {
                    Text("FINAL").font(.caption.monospaced()).foregroundStyle(.secondary)
                } else if row.kind != .mesh && row.enabled {
                    Text(String(center.priorityCounts[row.id, default: 0]))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2).background(.quaternary, in: Capsule())
                        .help(L("规则条数"))
                }
                Spacer(minLength: 4)
                if row.kind == .user {
                    Button { editor = row } label: { Image(systemName: "pencil") }.help(L("编辑"))
                    Button(role: .destructive) { removing = row } label: { Image(systemName: "trash") }.help(L("删除"))
                }
            }
            HStack(spacing: 10) {
                if tier == .compact { Spacer() }
                outlet(row, index, rows)
                    .frame(width: 176, alignment: .trailing)
                if row.locked {
                    Color.clear.frame(width: 104, height: 1)
                } else {
                    HStack(spacing: 8) {
                        Button { move(rows, from: index, to: index - 1) } label: { Image(systemName: "chevron.up") }
                            .help(L("上移")).accessibilityLabel(L("上移") + " " + row.title).disabled(index == 1)
                        Button { move(rows, from: index, to: index + 1) } label: { Image(systemName: "chevron.down") }
                            .help(L("下移")).accessibilityLabel(L("下移") + " " + row.title).disabled(index == rows.count - 2)
                    }
                    Toggle(row.title, isOn: Binding(get: { row.enabled }, set: { enabled in
                        var next = rows
                        next[index].enabled = enabled
                        save(next)
                    })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
            }
        }
        .buttonStyle(.borderless).opacity(row.enabled ? 1 : 0.62).frame(minHeight: tier == .compact ? 72 : 48)
    }

    @ViewBuilder private func outlet(_ row: PriorityRow, _ index: Int, _ rows: [PriorityRow]) -> some View {
        switch row.kind {
        case .company: Text("KNGROUP · WARP").foregroundStyle(OutletTint.warp)
        case .mesh: Text(L("组网设备")).foregroundStyle(OutletTint.mesh)
        default:
            PriorityOutlet(center: center, original: row.kind != .user,
                           fallback: row.kind == .final && row.target.isEmpty ? center.effectiveRules.last?.target : nil,
                           target: Binding(get: { row.target }, set: { value in
                var next = rows
                next[index].target = value
                save(next)
            }))
        }
    }
}

private struct PriorityOutlet: View {
    @ObservedObject var center: PolicyCenter
    var options: [String] { center.outletOptions }
    let original: Bool
    var fallback: String? = nil
    @Binding var target: String

    var body: some View {
        Picker(L("出口"), selection: $target) {
            if original { Text(fallback.map { L("沿用原规则") + " · " + center.outletTitle($0) } ?? L("沿用原规则")).tag("") }
            if !target.isEmpty && !options.contains(target) { Text(center.outletTitle(target)).tag(target) }
            ForEach(options, id: \.self) { Text(center.outletTitle($0)).tag($0) }
        }.labelsHidden().lineLimit(1)
    }
}

struct PriorityEditor: View {
    @ObservedObject var center: PolicyCenter
    @State var draft: PriorityRow
    @Environment(\.dismiss) private var dismiss
    @State private var attempted = false
    private var existing: Bool { center.priorities.contains { $0.id == draft.id } }
    private var name: String { draft.name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(existing ? L("编辑规则组") : L("添加规则组")).font(.title2.bold())
            HStack {
                TextField(L("规则组名称"), text: $draft.name).textFieldStyle(.roundedBorder)
                PriorityOutlet(center: center, original: false, target: $draft.target).frame(width: 184)
            }
            Text(L("每行一个域名、IP 或 CIDR。域名包含子域名，精确匹配请使用 DOMAIN。"))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $draft.entries)
                .font(.system(.body, design: .monospaced)).frame(height: 150).padding(6)
                .scrollContentBackground(.hidden)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
            Text("example.com   ·   DOMAIN,api.example.org   ·   192.0.2.0/24").font(.caption.monospaced()).foregroundStyle(.secondary)
            if attempted, !center.notice.isEmpty { Text(L(center.notice)).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("保存")) {
                    attempted = true
                    var next = center.priorities
                    draft.name = name
                    if let position = next.firstIndex(where: { $0.id == draft.id }) { next[position] = draft }
                    else { next.insert(draft, at: next.firstIndex(where: { $0.kind == .custom }) ?? 1) }
                    Task { if await center.savePriorities(next) { dismiss() } }
                }.keyboardShortcut(.defaultAction)
                    .disabled(name.isEmpty || draft.entries.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.frame(width: 475).padding(24).disabled(center.busy).interactiveDismissDisabled(center.busy)
    }
}

private struct PriorityPreview: View {
    @ObservedObject var center: PolicyCenter
    @State private var host = ""
    @State private var port = "443"
    @State private var checking = false
    @State private var match = ""
    @State private var failed = false

    var body: some View {
        Panel(L("匹配预览")) {
            HStack {
                TextField(L("域名或 IP"), text: $host).onSubmit(run)
                TextField(L("端口"), text: $port).frame(width: 75).onSubmit(run)
                Button(L("预览"), action: run).disabled(host.isEmpty || checking)
            }.textFieldStyle(.roundedBorder).disabled(checking)
            if failed {
                Text(L("无法预览，请检查域名、IP 和端口。")).foregroundStyle(.orange).padding(.top, 8)
            } else if !match.isEmpty {
                Text(match).fontWeight(.medium).textSelection(.enabled).padding(.top, 8)
            }
            Text(L("仅模拟规则匹配，不连接目标网站。")).font(.callout).foregroundStyle(.secondary).padding(.top, 8)
        }
        .onChange(of: host) { _ in clear() }
        .onChange(of: port) { _ in clear() }
        .onChange(of: center.priorities) { _ in clear() }
        .onChange(of: center.library.imported) { _ in clear() }
    }

    private func clear() {
        match = ""
        failed = false
    }

    private func run() {
        guard !checking else { return }
        clear()
        guard let number = Int(port), (1...65535).contains(number) else { failed = true; return }
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = center.priorities
        checking = true
        Task {
            defer { checking = false }
            do {
                let result = try await center.preview(host: address, port: number)
                guard rows == center.priorities else { return }
                let rules = center.effectiveRules
                guard rules.indices.contains(result.index) else { failed = true; return }
                let rule = rules[result.index]
                let title = rows.first { $0.id == rule.bucket }?.title ?? rule.type
                let detail = rule.value.isEmpty ? title : title + " · " + rule.type + " " + rule.value
                var chain = [detail, center.outletTitle(result.target)]
                if let first = result.candidates.first, first != result.target { chain.append(center.outletTitle(first)) }
                if let path = result.path { chain += path }
                if result.candidates.first == "WARP" && center.ports == PolicyPorts() {
                    chain.append(L("当前 WARP 未就绪，公司请求将被阻止。"))
                }
                match = chain.joined(separator: "  →  ")
            } catch { failed = true }
        }
    }
}
