import Foundation

func checkMeshSSH() throws {
    func message(_ state: String, _ ssh: String? = nil) throws -> MeshEvent {
        var json: [String: Any] = [
            "State": state, "URL": "", "IP": "", "Path": "", "Region": "", "MS": 0,
            "Self": ["Name": "Mac", "IP": "100.64.0.5", "OS": "macOS", "Online": true, "Seen": 0] as [String: Any]
        ]
        json["SSH"] = ssh
        return try JSONDecoder().decode(MeshEvent.self, from: JSONSerialization.data(withJSONObject: json))
    }
    let running = try message("Running", "off")
    let oldHelper = try message("Running")
    let started = try message("SSH", "on")
    let stopped = try message("SSH", "off")
    let probe = try message("Probe")
    let lost = try message("Unavailable")
    let snapshot = try message("Running", "on")
    let unavailable = try message("SSH", "unavailable")
    let failed = try message("Running", "failed")
    let initial = MeshSSHState.disconnected
    precondition(initial.request(true) == nil && initial.receiving(oldHelper) == .disconnected)
    let idle = initial.receiving(running)
    precondition(idle == .off && idle.request(false) == nil)
    let waiting = idle.request(true)!
    precondition(!waiting.enabled && waiting.pending && waiting.request(true) == nil)
    precondition(waiting.receiving(running).receiving(probe) == .enabling)
    precondition(waiting.receiving(unavailable) == .unavailable && MeshSSHState.unavailable.request(true) == .enabling)
    let open = waiting.receiving(started)
    precondition(open.enabled && !open.pending && open.receiving(probe) == .on)
    precondition(open.receiving(lost).receiving(running) == .off && open.receiving(failed) == .failed)
    let closing = open.request(false)!
    precondition(closing.enabled && closing.pending && closing.receiving(snapshot) == .disabling)
    precondition(closing.receiving(stopped) == .off && closing.request(true) == nil)
    precondition(running.SelfDevice.sshCommand(user: "demo") == "ssh demo@100.64.0.5")
    precondition(running.SelfDevice.sshCommand(user: "a'b") == "ssh -l 'a'\\''b' 100.64.0.5")
    print("PASS Tailscale SSH starts disabled, waits for replies, handles failures and resets on disconnect")
}

@MainActor func checkMeshShare() throws {
    let dir = PolicyRuntime.directory
    let socket = PolicyRuntime.shareSocket
    let grant = PolicyRuntime.shareGrant
    let fm = FileManager.default
    try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    defer {
        Darwin.close(fd)
        try? fm.removeItem(at: socket)
        try? fm.removeItem(at: grant)
        _ = rmdir(dir.path)
    }
    var address = sockaddr_un()
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { dst in
        socket.path.utf8CString.withUnsafeBytes { dst.copyBytes(from: $0) }
    }
    let status = withUnsafePointer(to: &address) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    precondition(status == 0 && chmod(socket.path, 0o600) == 0)
    let host = TestHost(socket: "/nonexistent")
    host.starts = 2
    let store = Store(host: host)
    let id = UUID().uuidString
    store.catalog = Wire().setting(1, Wire().setting(1, id).setting(2, "test")).setting(2, id)
    let dns = Wire().setting(1, id).setting(2, 1).setting(3, 2).setting(4, "https://test.cloudflare-gateway.com/dns-query")
    let connected = Wire().setting(1, 5).setting(25, dns)
    let company = PolicyRule(type: "DOMAIN-SUFFIX", value: "corp.test", target: "KNGROUP", bucket: "company")
    let other = PolicyRule(type: "DOMAIN", value: "outside.test", target: "WARP")
    let rules = [company, other, PolicyRule(type: "DOMAIN", value: "unlisted.test", target: "KNGROUP")]
    precondition(MeshShareDomains(rules)?.exact == [] && MeshShareDomains(rules)?.suffix == ["corp.test"])
    for value in ["", "*", "*.test", "127.0.0.1", "bad..test", "-bad.test"] {
        var invalid = company
        invalid.value = value
        precondition(MeshShareDomains([company, invalid]) == nil)
    }
    let mesh = Mesh(), pipe = Pipe()
    defer { mesh.stop(clear: false) }
    func message(_ state: String, _ share: String) throws -> MeshEvent {
        let json = """
        {"State":"\(state)","IP":"","URL":"","Path":"","Region":"","MS":0,"SSH":"on","Share":"\(share)",
         "Self":{"IP":"100.64.0.1","Name":"test","OS":"macOS","Online":true,"Seen":0,"ID":"self"},
         "Peers":[{"IP":"100.64.0.2","Name":"test","OS":"iOS","Online":true,"Seen":0,"ID":"p"}],
         "Usage":{"p":{"Upload":12,"Download":34}}}
        """
        return try JSONDecoder().decode(MeshEvent.self, from: Data(json.utf8))
    }
    func command() throws -> String {
        var check = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&check, 1, 500) == 1 else { throw EngineError.unavailable }
        return String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
    }
    mesh.observeSharing(store)
    mesh.fixture(try message("Running", "off"), commands: pipe)
    precondition(mesh.ssh.enabled && mesh.share == .off && mesh.shareAddress == "100.64.0.1:1091")
    store.session = Session(raw: connected)
    precondition(mesh.needsCompanyList && !mesh.setShare(true, ids: ["p"]))
    let snapshot = PolicySnapshot(groups: [], rules: rules, skipped: 0)
    store.policies.fixture(PolicyLibrary(snapshot: snapshot), times: [:], file: dir.appendingPathComponent("fixture"))
    store.session = Session(raw: connected.removing(25))
    precondition(!mesh.setShare(true, ids: ["p"]))
    store.session = Session(raw: connected)
    precondition(!mesh.setShare(true) && !mesh.setShare(true, ids: ["self"]) && !mesh.setShare(true, ids: ["lost"]))
    var used = Set<String>()
    for test in 0..<3 {
        precondition(mesh.setShare(true, ids: ["p"]) && mesh.share == .enabling)
        let start = try command()
        precondition(start.hasPrefix("share-on "))
        let request = try JSONSerialization.jsonObject(with: Data(start.dropFirst(9).utf8)) as! [String: Any]
        let record = try JSONSerialization.jsonObject(with: Data(contentsOf: grant)) as! [String: Any]
        let token = request["Version"] as! String
        precondition(used.insert(token).inserted && record["version"] as? String == token)
        precondition(request["IDs"] as? [String] == ["p"] && record["profile"] as? String == id)
        precondition(MeshShareContext.privateInode(grant, kind: S_IFREG) != nil)
        mesh.fixture(try message("Running", "off"))
        precondition(mesh.share == .enabling)
        if test == 2 { store.session = Session(raw: Wire().setting(1, 7)) }
        mesh.fixture(try message("Share", "on"))
        if test < 2 {
            precondition(mesh.share.enabled && mesh.shareUsage["p"]?.download == 34)
            if test == 0 { store.session = Session(raw: Wire().setting(1, 7)) }
            else { store.catalog = store.catalog.setting(2, "different") }
        }
        let stop = try command()
        precondition(stop == "share-off\n" && !fm.fileExists(atPath: grant.path) && mesh.shareUsage.isEmpty)
        mesh.fixture(try message("Share", "off"))
        store.catalog = store.catalog.setting(2, id)
        store.session = Session(raw: connected)
        precondition(mesh.ssh.enabled && mesh.share == .off && !fm.fileExists(atPath: grant.path))
    }
    print("PASS WARP sharing checks current account, company source, DNS, peer IDs, usage, pending revocation and independent SSH")
}
