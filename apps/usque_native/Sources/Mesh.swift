import AppKit
import Foundation
import Network
import Combine

struct MeshDevice: Decodable, Identifiable, Equatable {
    let Name, IP, OS: String
    let Online: Bool
    let Seen: Int64
    var ID: String? = nil
    var id: String { IP }
    var validAddress: Bool { IPv4Address(IP) != nil || IPv6Address(IP) != nil }
    func sshCommand(user: String = NSUserName()) -> String {
        // Directory accounts may contain a backslash, apostrophe or spaces.
        if !user.hasPrefix("-") && user.allSatisfy({ $0.isLetter || $0.isNumber || "._-".contains($0) }) {
            return "ssh \(user)@\(IP)"
        }
        let quoted = user.replacingOccurrences(of: "'", with: "'\\''")
        return "ssh -l '\(quoted)' \(IP)"
    }
    var kind: Int {
        switch OS.lowercased() {
        case "ios", "android": return 0
        case "linux", "freebsd", "synology": return 2
        default: return 1
        }
    }
    var icon: String { ["iphone", "laptopcomputer", "server.rack"][kind] }
}

struct MeshEvent: Decodable {
    let State, URL, IP, Path, Region: String
    let SSH, Share: String?
    let Usage: [String: MeshShareUsage]?
    let SelfDevice: MeshDevice
    let Peers: [MeshDevice]?
    let MS: Double
    enum CodingKeys: String, CodingKey {
        case State, URL, IP, Path, Region, Peers, MS, SSH, Share, Usage
        case SelfDevice = "Self"
    }
}

// A running snapshot can already be in the pipe when the user flips the switch.
// Only a command reply completes a pending change. No setting survives a session.
typealias MeshShareState = MeshServiceState
typealias MeshSSHState = MeshServiceState

enum MeshServiceState: String {
    case disconnected, off, enabling, on, disabling, unavailable, failed

    var enabled: Bool { self == .on || self == .disabling }
    var pending: Bool { self == .enabling || self == .disabling }

    func request(_ enable: Bool) -> Self? {
        guard self != .disconnected, !pending, enable != enabled else { return nil }
        return enable ? .enabling : .disabling
    }

    func receiving(_ event: MeshEvent, sharing: Bool = false) -> Self {
        let command = sharing ? "Share" : "SSH"
        switch event.State {
        case "Probe", "LogoutFailed": return self
        case "Running" where pending: return self
        case "Running", command:
            switch sharing ? event.Share : event.SSH {
            case "on": return .on
            case "off": return .off
            case "unavailable": return .unavailable
            case "failed": return .failed
            default: return .disconnected
            }
        case "Share", "SSH": return self
        default: return pending ? self : .disconnected
        }
    }
}

struct MeshProbe {
    var path = ""
    var region = ""
    var samples: [Double] = []
    var date = Date()
    var failed = false
}

@MainActor final class Mesh: ObservableObject {
    static let shared = Mesh()
    // Unique to this UI and its own engine. No discovery of other installations.
    static let runtime = URL(fileURLWithPath: "/private/tmp/usque-" + UUID().uuidString)
    private let data = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support")
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "UsqueNative")
        .appendingPathComponent("Tailscale")
    @Published var local: MeshDevice?
    @Published var peers: [MeshDevice] = []
    @Published var probes: [String: MeshProbe] = [:]
    @Published var message = ""
    @Published var active = false
    @Published private(set) var ssh = MeshSSHState.disconnected
    @Published private(set) var share = MeshShareState.disconnected
    @Published private(set) var shareUsage: [String: MeshShareUsage] = [:]
    @Published private var shareIssue = "请先连接设备组网。"
    private var shareObserver: AnyCancellable?
    private weak var store: Store?
    private var shareDeadline: Task<Void, Never>?
    private var granted: MeshShareContext?
    private var allowed = Set<String>()
    @Published var testing = Set<String>()
    @Published var remembered = UserDefaults.standard.bool(forKey: "meshRemembered")
    private var process: Process?
    private var input: Pipe?
    private var deadline: Task<Void, Never>?
    private var sshDeadline: Task<Void, Never>?
    private var opened = false
    private var interactive = false

    func start(interactive: Bool = true) {
        guard process == nil else { return }
        self.interactive = interactive
        opened = false
        message = L("正在连接…")
        let task = Process(), commands = Pipe(), events = Pipe()
        task.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/usque-mesh")
        task.arguments = [data.path, Self.runtime.path]
        task.environment = ["HOME": data.path, "PATH": "/usr/bin:/bin",
                            "USQUE_WARP_SHARE_SOCKET": PolicyRuntime.shareSocket.path]
        task.standardInput = commands
        task.standardOutput = events
        task.standardError = FileHandle.nullDevice
        do {
            if !FileManager.default.fileExists(atPath: Self.runtime.path) {
                try FileManager.default.createDirectory(at: Self.runtime, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }
            try task.run()
        } catch { message = L("组网进程启动失败"); return }
        process = task
        input = commands
        active = true
        deadline = Task {
            try? await Task.sleep(for: .seconds(180))
            if !Task.isCancelled, process === task, local == nil { stop(L("授权超时，请重试")) }
        }
        Task {
            do {
                for try await line in events.fileHandleForReading.bytes.lines {
                    guard process === task else { return }
                    receive(try JSONDecoder().decode(MeshEvent.self, from: Data(line.utf8)))
                }
            } catch { }
            if process === task {
                // Keep the last published routes on unexpected exit so matched traffic fails closed.
                stop(L("组网进程已退出，请重试"), clear: false)
            }
        }
    }

    private func receive(_ e: MeshEvent) {
        let next = ssh.receiving(e)
        if next != ssh { ssh = next }
        if !ssh.pending { sshDeadline?.cancel(); sshDeadline = nil }
        updateSharing(e)
        switch e.State {
        case "SSH", "Share": break
        case "NeedsLogin":
            if local != nil { stop(L("请重新登录")); return }
            guard interactive else { stop(L("请重新登录")); return }
            guard !opened, !e.URL.isEmpty else { return }
            guard let url = URL(string: e.URL), url.scheme == "https", url.host == "login.tailscale.com",
                  NSWorkspace.shared.open(url) else { stop(L("无法打开授权页面")); return }
            opened = true
            message = L("等待浏览器授权…")
        case "NeedsMachineAuth":
            message = L("等待管理员批准")
        case "Running":
            guard e.SelfDevice.validAddress else { return }
            deadline?.cancel()
            if !remembered {
                remembered = true
                UserDefaults.standard.set(true, forKey: "meshRemembered")
            }
            if local == nil { UserDefaults.standard.set(true, forKey: "meshEnabled") }
            if local != e.SelfDevice { local = e.SelfDevice }
            let current = e.Peers ?? []
            if peers != current {
                peers = current
                let online = Set(current.filter(\.Online).map(\.IP))
                probes = probes.filter { online.contains($0.key) }
                testing.formIntersection(online)
            }
            refreshSharing()
            if !message.isEmpty && message != L("退出登录失败") { message = "" }
        case "Probe":
            testing.remove(e.IP)
            guard peers.contains(where: { $0.IP == e.IP && $0.Online }) else { return }
            var sample = MeshProbe(path: e.Path, region: e.Region)
            sample.failed = e.MS <= 0
            if !sample.failed { sample.samples = Array(((probes[e.IP]?.samples ?? []) + [e.MS]).suffix(18)) }
            probes[e.IP] = sample
        case "LoggedOut":
            remembered = false
            UserDefaults.standard.removeObject(forKey: "meshRemembered")
            stop()
        case "LogoutFailed": message = L("退出登录失败")
        case "Stopped": stop(L("请重新登录"))
        default: message = L("正在连接…")
        }
    }

    @discardableResult func setSSH(_ enable: Bool) -> Bool {
        guard active, local != nil, input != nil, let next = ssh.request(enable) else { return false }
        ssh = next
        sshDeadline = Task {
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, ssh.pending else { return }
            // Never leave an unconfirmed listener running in the background.
            stop(L("SSH 操作超时，已断开组网。请重新连接。"), clear: false)
        }
        write(enable ? "ssh-on" : "ssh-off")
        return active
    }

    func testPeer(_ ip: String) {
        guard peers.contains(where: { $0.Online && $0.IP == ip && $0.validAddress }), !testing.contains(ip) else { return }
        testing.insert(ip)
        write(ip)
    }

    func logout() { write("logout") }

    private func write(_ command: String) {
        guard let input else { return }
        do { try input.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8)) }
        catch { stop(L("组网进程已退出，请重试"), clear: false) }
    }

    func stop(_ reason: String = "", clear: Bool = true) {
        deadline?.cancel()
        sshDeadline?.cancel()
        sshDeadline = nil
        ssh = .disconnected
        clearGrant()
        shareDeadline?.cancel()
        shareDeadline = nil
        share = .disconnected
        shareIssue = "请先连接设备组网。"
        if let child = process, child.isRunning { child.terminate() }
        process = nil
        input = nil
        active = false
        local = nil
        peers = []
        probes = [:]
        testing = []
        message = reason
        if clear {
            UserDefaults.standard.removeObject(forKey: "meshEnabled")
            try? FileManager.default.removeItem(at: Self.runtime)
        }
    }
}

extension Mesh {
    var shareAddress: String {
        guard let ip = local?.IP else { return "" }
        return ip.contains(":") ? "[\(ip)]:1091" : "\(ip):1091"
    }
    var shareRequirement: String { shareIssue.isEmpty ? "" : L(shareIssue) }
    var needsCompanyList: Bool { shareIssue == "请先同步公司域名规则。" }
    func verifyCompanyList() async -> Bool {
        guard let store, needsCompanyList else { return false }
        return await store.policies.verifyCompanyList()
    }

    func observeSharing(_ store: Store) {
        self.store = store
        shareObserver = store.$session.combineLatest(store.$catalog, store.$changingMode, store.policies.$shareDomains)
            .sink { [weak self] session, catalog, changing, domains in
                self?.refreshSharing(session: session, catalog: catalog, changing: changing, domains: domains)
            }
    }

    @discardableResult private func refreshSharing() -> MeshShareContext? {
        guard let store else { return nil }
        return refreshSharing(session: store.session, catalog: store.catalog, changing: store.changingMode,
                              domains: store.policies.shareDomains)
    }

    @discardableResult private func refreshSharing(session: Session, catalog: Wire, changing: Bool,
                                                  domains: MeshShareDomains?) -> MeshShareContext? {
        let issue: String
        var context: MeshShareContext?
        let account = catalog.messages(1).first { $0.string(1) == catalog.string(2) } ?? Wire()
        if local == nil || !active {
            issue = "请先连接设备组网。"
        } else if !changing, store?.host.ownsProcess == true, session.phase == 5,
                  let dns = SessionDNS(session: session, account: account), dns.source == .gateway,
                  let profile = UUID(uuidString: dns.profileID),
                  let socket = MeshShareContext.privateInode(PolicyRuntime.shareSocket, kind: S_IFSOCK) {
            if let domains {
                context = MeshShareContext(profile: profile, socket: socket, names: domains)
                issue = ""
            } else { issue = "请先同步公司域名规则。" }
        } else { issue = "请先连接本机 WARP 并启用企业 DNS。" }
        if shareIssue != issue { shareIssue = issue }
        if share == .on || share == .enabling {
            if granted == nil || granted != context ||
                MeshShareContext.privateInode(PolicyRuntime.shareGrant, kind: S_IFREG) == nil {
                // Revoke before waiting for a helper reply, even during startup.
                clearGrant()
                if share == .on { setShare(false) }
            }
        }
        return context
    }

    private func clearGrant() {
        if granted != nil { try? FileManager.default.removeItem(at: PolicyRuntime.shareGrant) }
        granted = nil
        allowed.removeAll()
        if !shareUsage.isEmpty { shareUsage = [:] }
    }

    private func updateSharing(_ event: MeshEvent) {
        if event.State == "SSH" || event.State == "Probe" || event.State == "LogoutFailed" { return }
        if event.State != "Running" && event.State != "Share" {
            clearGrant()
            if share == .on { setShare(false) }
        }
        if event.State == "Running" && share.pending { return }
        let next = share.receiving(event, sharing: true)
        if share != next { share = next }
        if share.pending { return }
        shareDeadline?.cancel()
        shareDeadline = nil
        guard share == .on else { clearGrant(); return }
        guard granted != nil, let usage = event.Usage, Set(usage.keys) == allowed else {
            setShare(false)
            return
        }
        if usage != shareUsage { shareUsage = usage }
    }

    @discardableResult func setShare(_ enable: Bool, ids: Set<String> = []) -> Bool {
        guard active, local != nil, input != nil, let next = share.request(enable) else { return false }
        var command = "share-off"
        if enable {
            guard let context = refreshSharing(), !ids.isEmpty, ids.count <= 128,
                  ids.isSubset(of: Set(peers.filter(\.validAddress).compactMap(\.ID))) else { return false }
            do {
                command = try context.publish(at: PolicyRuntime.shareGrant, ids: ids)
                granted = context
                allowed = ids
            } catch {
                try? FileManager.default.removeItem(at: PolicyRuntime.shareGrant)
                share = .failed
                return false
            }
        } else { clearGrant() }
        share = next
        shareDeadline = Task {
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, share.pending else { return }
            stop(L("共享操作超时，已断开组网。请重新连接。"), clear: false)
        }
        write(command)
        return active
    }
}

#if INTEGRATION
extension Mesh {
    func fixture(_ event: MeshEvent, commands: Pipe? = nil) {
        if let commands {
            input = commands
            active = true
            local = event.SelfDevice
            remembered = true
        }
        receive(event)
    }
}
#endif

#if MESH_FIXTURES
extension Mesh {
    func previewShare(enabled: Bool) {
        shareIssue = ""
        ssh = .off
        share = enabled ? .on : .off
        for index in peers.indices { peers[index].ID = "demo-\(index)" }
        if enabled { shareUsage = ["demo-0": MeshShareUsage(upload: 12345, download: 1234567)] }
    }
}
#endif
