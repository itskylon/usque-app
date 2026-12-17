import SwiftUI

struct OriginSheet: View {
    @ObservedObject var locator: OriginLocator
    let network: OriginNetwork
    @Environment(\.dismiss) private var dismiss
    @State private var choosingCity = false

    var body: some View {
        OriginOptions(state: locator.state, proxied: network.proxied,
                      automatic: locator.useAutomatic, estimate: { locator.estimate(network) },
                      choose: { choosingCity = true }, hide: { locator.select(nil) }, done: { dismiss() })
            .sheet(isPresented: $choosingCity) {
                RouteCityPicker(previous: locator.previousCity) { locator.select($0) }
            }
    }
}

struct OriginOptions: View {
    let state: RouteOrigin
    let proxied: Bool
    let automatic, estimate, choose, hide, done: () -> Void

    private var detail: String {
        switch state {
        case .denied:
            return L("在「系统设置」→「隐私与安全性」→「定位服务」中允许 Usque 定位。")
        case .wifiOff:
            return L("已授权定位。Mac 通过附近的 Wi-Fi 网络判断位置。打开 Wi-Fi 后会自动重试，可继续使用有线网络。")
        case .timedOut: return L("macOS 未及时返回位置，请稍后重试。")
        case .inaccurate: return L("定位误差超过 10 公里，暂时无法确定城市。")
        case .hidden: return L("已关闭本机定位，地图将隐藏路径起点。")
        case .manual: return L("手选城市仅保存在这台 Mac 上。")
        case .ip, .estimating, .ipFailed:
            return L("公网 IP 可能属于代理或运营商，估算城市可能有偏差。")
        case .proxyExit: return L("该 IP 可能属于 WARP 出口，已忽略估算结果。")
        case .outsideAtlas: return L("离线城市库中没有足够近的城市。")
        case .unavailable: return L("暂时无法获取可靠的位置，请稍后重试。")
        case .locating, .system: return L("通过 macOS 获取一次位置，在本机离线匹配城市，不保存坐标。")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("本机位置")).font(.title2.bold())
            HStack(spacing: 12) {
                Image(systemName: state == .wifiOff ? "wifi.slash" : state == .hidden ? "location.slash" : "location.fill")
                    .font(.system(size: 18)).foregroundStyle(Color.accentColor)
                    .frame(width: 40, height: 40)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 3) {
                    if state.city != nil {
                        Text(state.node.title).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(verbatim: state.node.name).font(.headline)
                }
                Spacer()
                if state == .locating || state == .estimating {
                    ProgressView().controlSize(.small)
                } else if state == .denied {
                    Button(L("打开定位设置")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                } else if state == .wifiOff {
                    Button(L("打开 Wi-Fi 设置")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                } else if case .system = state {
                    Button(L("重新定位"), action: automatic)
                } else {
                    Button(L("使用系统定位"), action: automatic)
                }
            }
            Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if state.offersIP {
                Divider()
                VStack(alignment: .leading, spacing: 7) {
                    Button(L("用 IP 估算"), action: estimate).disabled(proxied)
                    Text(proxied ? L("Usque 正在接管系统流量，无法通过 IP 可靠识别本机城市。")
                         : L("仅点击后通过系统网络向 ip.sb 查询公网 IP 所在城市。代理可能影响结果。"))
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            HStack(spacing: 14) {
                Button(L("手动选择城市…"), action: choose).buttonStyle(.link)
                if state != .hidden {
                    Button(L("隐藏位置"), action: hide).buttonStyle(.link)
                }
                Spacer()
                Button(L("完成"), action: done).keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 424).fixedSize(horizontal: false, vertical: true)
            .onExitCommand(perform: done)
    }
}
