import SwiftUI

/// usque.v1.ConnectionSnapshot.session_dns. Use the live resolver only when
/// the separately fetched account metadata still belongs to this session.
struct SessionDNS: Hashable {
    enum Source: Int { case gateway = 1, warp, custom, system, edge, chain }
    enum Mode: Int { case unknown, plain, doh, dot }

    let profileID: String
    let account: String
    let source: Source
    let mode: Mode
    let servers: [String]
    let policyUnavailable: Bool
    let tunnel: Bool

    init?(session: Session, account: Wire) {
        guard session.connected, let dns = session.raw.message(25),
              !dns.string(1).isEmpty, dns.string(1) == account.string(1),
              let source = Source(rawValue: dns.int(2)), let mode = Mode(rawValue: dns.int(3))
        else { return nil }
        let servers = dns.strings(4)
        let failed = dns.int(5) != 0
        switch source {
        case .gateway:
            guard !failed, mode == .doh, servers.count == 1,
                  servers[0].range(of: #"^https://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.cloudflare-gateway\.com/dns-query\z"#,
                                   options: .regularExpression) != nil else { return nil }
        case .warp, .custom:
            guard mode != .unknown, !servers.isEmpty, servers.allSatisfy({ !$0.isEmpty }) else { return nil }
        case .system, .edge, .chain:
            guard mode == .unknown, servers.isEmpty else { return nil }
        }
        profileID = dns.string(1)
        self.account = account.string(2).orDash
        self.source = source
        self.mode = mode
        self.servers = servers
        policyUnavailable = failed
        tunnel = session.active(1)
    }

    var name: String {
        switch source {
        case .gateway: return "Cloudflare Gateway"
        case .warp: return "WARP DNS"
        case .custom: return L("自定义 DNS")
        case .system: return L("系统 DNS")
        case .edge: return L("远端解析")
        case .chain: return L("由链式出口解析")
        }
    }

    var badge: String? {
        switch mode {
        case .doh: return "DoH"
        case .dot: return "DoT"
        default: return nil
        }
    }

    var protocolName: String {
        switch mode {
        case .doh: return "DNS over HTTPS"
        case .dot: return "DNS over TLS"
        case .plain: return L("标准 DNS")
        case .unknown: return "—"
        }
    }
}

struct DNSRow: View {
    let dns: SessionDNS?
    let connected: Bool
    @State private var open = false
    @Environment(\.colorScheme) private var scheme
    private var cyan: Color { scheme == .dark ? Color(red: 0.38, green: 0.79, blue: 1) : Color(red: 0, green: 0.36, blue: 0.69) }
    private var muted: Color { scheme == .dark ? Color(red: 0.68, green: 0.72, blue: 0.78) : .secondary }

    var body: some View {
        if let dns, !dns.servers.isEmpty {
            Button { open.toggle() } label: { line }
                .buttonStyle(.plain)
                .help(L("DNS 详情"))
                .popover(isPresented: $open, arrowEdge: .bottom) { DNSDetails(dns: dns) }
        } else {
            line
        }
    }

    private var line: some View {
        HStack(spacing: 11) {
            Group {
                if dns?.badge != nil {
                    Image(systemName: "lock.shield.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(Color(red: 0.11, green: 0.22, blue: 0.3),
                            LinearGradient(colors: [Color(red: 0.41, green: 0.96, blue: 0.91),
                                                   Color(red: 0.38, green: 0.79, blue: 1), .blue],
                                           startPoint: .topLeading, endPoint: .bottomTrailing))
                } else {
                    Image(systemName: "network").foregroundStyle(dns == nil ? muted : cyan)
                }
            }
            .font(.system(size: 23, weight: .medium)).frame(width: 36, height: 36)
            .background(cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            ViewThatFits(in: .horizontal) {
                title(compact: false).fixedSize()
                title(compact: true)
            }
            Spacer(minLength: 2)
            if let dns, !dns.servers.isEmpty {
                if dns.source == .gateway {
                    indicator("checkmark.circle.fill", L("已自动适配"))
                        .foregroundStyle(scheme == .dark ? Color(red: 0.3, green: 0.87, blue: 0.64) : Color(red: 0, green: 0.46, blue: 0.28))
                } else if dns.policyUnavailable {
                    indicator("exclamationmark.triangle.fill", L("策略未获取")).foregroundStyle(.orange)
                }
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(open ? cyan : muted).frame(width: 11)
            }
        }
        .frame(height: 38).contentShape(Rectangle())
    }

    private func indicator(_ symbol: String, _ status: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
            Text(status)
        }.font(.system(size: 12, weight: .medium)).fixedSize()
    }

    private func title(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(L("当前 DNS")).font(.system(size: 11.5, weight: .medium)).foregroundStyle(muted)
                if compact { badge }
            }
            HStack(spacing: 7) {
                Text(dns?.name ?? L(connected ? "未获取" : "连接后显示"))
                    .font(.system(size: 15, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.85)
                if !compact { badge }
            }
        }
    }

    @ViewBuilder private var badge: some View {
        if let badge = dns?.badge {
            Text(badge).font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(cyan).padding(.horizontal, 6).padding(.vertical, 2)
                .background(cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 5)).fixedSize()
        }
    }
}

struct DNSDetails: View {
    let dns: SessionDNS
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    private var note: String {
        if dns.policyUnavailable { return L("未能获取企业 DNS 策略，本次连接沿用原有 DNS。") }
        return dns.tunnel ? L("显示本次连接的隧道 DNS，直连流量按分流规则解析。")
                          : L("仅用于本次 WARP 连接，系统 DNS 保持不变。")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(L("DNS 详情")).font(.system(size: 16, weight: .semibold))
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary).frame(width: 20, height: 20)
                        .background(.primary.opacity(0.08), in: Circle())
                }.buttonStyle(.plain).accessibilityLabel(L("关闭")).help(L("关闭"))
            }
            HStack(spacing: 8) {
                Text(L("账号")).foregroundStyle(.secondary).fixedSize()
                Text(verbatim: dns.account).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(dns.account)
                Spacer(minLength: 8)
                Text(L("解析协议")).foregroundStyle(.secondary).fixedSize()
                Text(dns.protocolName).fontWeight(.medium).fixedSize()
            }.font(.system(size: 13))
            VStack(alignment: .leading, spacing: 6) {
                Text(L(dns.source == .custom && dns.badge != nil ? "服务器与端口" : "服务器地址"))
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                ForEach(dns.servers, id: \.self) { address in
                    CopyAddress(text: address, multiline: true)
                        .padding(.horizontal, 12).padding(.vertical, 9).frame(minHeight: 36)
                        .background(Color.black.opacity(scheme == .dark ? 0.20 : 0.045), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.primary.opacity(0.08)))
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "info.circle")
                Text(note).fixedSize(horizontal: false, vertical: true)
            }.font(.system(size: 12)).foregroundStyle(.secondary)
        }.padding(.horizontal, 19).padding(.vertical, 17).frame(width: 504)
    }
}
