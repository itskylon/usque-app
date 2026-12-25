import SwiftUI

@MainActor final class PolicyCenter: ObservableObject {
    @Published private(set) var library = PolicyLibrary()
    @Published private(set) var shareDomains: MeshShareDomains?
    @Published private(set) var fixedNodes: [String: String] = [:]
    @Published private(set) var latency: [String: Int] = [:]
    @Published private(set) var testing = Set<String>()
    @Published private(set) var busy = false
    @Published private(set) var active = false
    @Published private(set) var notice = ""
    @Published private(set) var ports = PolicyPorts()
    @Published private(set) var chainResults: [String:String] = [:]
    let runtime = PolicyRuntime()
    @Published private var compatible = Set<String>()
    private var file: URL?
    private var timer: Task<Void, Never>?
    private var lastProbe = Date.distantPast
    private var appliedPorts: PolicyPorts?
    var synchronized: Bool { active && appliedPorts == ports }
    var onStopped: (() -> Void)?
    private var cancelledProbe = false
    private var retryAfter: [UUID: Date] = [:]
    private var shuttingDown = false

    var supported: [ProxyNode] { library.nodes.filter { $0.name != "TAILSCALE" && !$0.name.hasPrefix("chain:") && accepts($0) } }
    var routes: [String: [String]] {
        PolicyResolver.routes(groups: library.snapshot.groups, nodes: Set(supported.map(\.name)), latency: latency,
                              chains: Set(chains.map(\.target)), fixedNodes: fixedNodes)
    }
    func accepts(_ node: ProxyNode) -> Bool { compatible.contains(node.name) }

    var priorities: [PriorityRow] { library.priorityRows ?? PriorityRow.defaults }
    // Compile once per library change. Preview and live updates share the exact
    // same ordered rules, even while latency measurements are changing.
    @Published private(set) var outbound: PolicyOutbound = .rules
    private var compiledRules = PriorityPlan.initialRules
    private(set) var effectiveRules = PriorityPlan.initialRules
    private(set) var priorityCounts = ["company": 1]
    private func adopt(_ next: PolicyLibrary, rules: [PolicyRule]) {
        var next = next
        let nested = Set(next.snapshot.groups.map(\.name)).subtracting(["KNGROUP"])
        for i in next.snapshot.groups.indices where next.snapshot.groups[i].isClaude {
            var group = next.snapshot.groups[i]
            group.options.removeAll { nested.contains($0) || $0.hasPrefix("chain:") }
            if group.type != "select" || !group.options.contains(group.selected) { group.selected = "" }
            group.type = "select"
            next.snapshot.groups[i] = group
        }
        let names = Set(next.snapshot.groups.map(\.name))
        fixedNodes = fixedNodes.filter { names.contains($0.key) }
        compiledRules = rules
        effectiveRules = outbound.project(rules)
        priorityCounts = rules.reduce(into: [String: Int]()) { counts, rule in
            if let key = rule.bucket { counts[key, default: 0] += 1 }
        }
        if library != next { chainResults.removeAll() }
        let domains = MeshShareDomains(next.snapshot.rules)
        if domains != shareDomains { shareDomains = domains }
        library = next
    }

    func setOutbound(_ mode: PolicyOutbound) async {
        guard mode != outbound else { return }
        await perform {
            self.outbound = mode
            self.effectiveRules = mode.project(self.compiledRules)
            if self.active { try await self.apply() }
        }
    }

    var outletOptions: [String] {
        var seen = Set<String>()
        return (["DIRECT", "REJECT", "KNGROUP"] + library.snapshot.groups.map(\.name) + additionalNodes + chains.map(\.target))
            .filter { seen.insert($0).inserted }
    }

    func savePriorities(_ rows: [PriorityRow]) async -> Bool {
        guard !busy, !shuttingDown else { return false }
        var saved = false
        await perform {
            var next = self.library
            next.priorityRows = rows
            do {
                try await self.commit(next)
                saved = true
            } catch let error as PriorityPlan.Failure {
                self.notice = "请检查规则组名称、域名及 IP 网段。"
                throw error
            }
        }
        return saved
    }

    private func configuration(rules: [PolicyRule]) -> PolicyConfig {
        let resolved = routes
        return PolicyConfig(rules: rules, routes: resolved, nodes: supported, warpSocks: ports.socks, warpHTTP: ports.http,
                            chains: compiledChains(routes: resolved))
    }

    func preview(host: String, port: Int) async throws -> PolicyPreview {
        let rules = effectiveRules
        let request = configuration(rules: rules)
        let result = try await PolicyRuntime.preview(request, host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                                                     port: port, directory: Mesh.runtime)
        guard rules == effectiveRules, request.routes == routes, request.nodes == supported,
              request.chains == compiledChains(routes: routes), request.warpSocks == ports.socks,
              request.warpHTTP == ports.http else { throw EngineError.invalidResponse }
        return result
    }

    func start() {
        let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let location = base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "UsqueNative")
            .appendingPathComponent("Policies/library.json")
        if FileManager.default.fileExists(atPath: location.path) {
            do {
                let saved = try JSONDecoder().decode(PolicyLibrary.self, from: Data(contentsOf: location))
                let rules = try PriorityPlan.compile(saved.snapshot, rows: saved.priorityRows ?? PriorityRow.defaults)
                adopt(saved, rules: rules)
            }
            catch { notice = "无法读取本机策略，请检查配置文件。"; return }
        }
        file = location
        if !library.feeds.isEmpty {
            let nodes = library.nodes
            busy = true
            Task {
                defer { busy = false }
                do { compatible = try await PolicyRuntime.capabilities(nodes) }
                catch { notice = "无法读取本机策略，请检查配置文件。" }
            }
        }
        runtime.onExit = { [weak self] in
            self?.disable()
            self?.notice = "分流入口启动失败或已停止，请检查端口。"
        }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self, !Task.isCancelled, !self.busy else { continue }
                if self.active && Date().timeIntervalSince(self.lastProbe) > 600 {
                    await self.measure()
                }
                if let feed = self.library.feeds.first(where: {
                    $0.daily && $0.url != nil && Date().timeIntervalSince($0.updated) > 86400 &&
                        (self.retryAfter[$0.id] ?? .distantPast) <= Date()
                }) {
                    self.retryAfter[feed.id] = Date().addingTimeInterval(3600)
                    await self.refresh(feed)
                }
            }
        }
    }

    func shutdown() {
        shuttingDown = true
        timer?.cancel()
        disable()
        try? FileManager.default.removeItem(at: PolicyRuntime.directory)
    }

    func updatePorts(_ new: PolicyPorts) {
        if new != ports { chainResults.removeAll() }
        ports = new
        guard active, appliedPorts != new else { return }
        // Replace the snapshot on the existing pipe without releasing 1090.
        // Do not queue revocation behind a long-running subscription probe.
        cancelledProbe = true
        Task {
            guard active, appliedPorts != ports else { return }
            try? await apply()
        }
    }

    private func perform(_ operation: () async throws -> Void) async {
        guard !busy, !shuttingDown else { return }
        busy = true
        notice = ""
        defer { busy = false }
        do {
            try await operation()
        } catch {
            if notice.isEmpty { notice = "操作失败，已保留上次成功的配置。" }
        }
        while active && appliedPorts != ports {
            do { try await apply() } catch { break }
        }
    }

    private func commit(_ next: PolicyLibrary) async throws {
        guard let file, !shuttingDown else { throw EngineError.unavailable }
        let changed = library.feeds != next.feeds
        let supportedNames = changed ? try await PolicyRuntime.capabilities(next.nodes) : compatible
        guard !shuttingDown else { throw CancellationError() }
        let rules = try PriorityPlan.compile(next.snapshot, rows: next.priorityRows ?? PriorityRow.defaults)
        try next.save(to: file)
        compatible = supportedNames
        adopt(next, rules: rules)
        if changed {
            latency.removeAll()
            lastProbe = .distantPast
        }
        if active { try await apply() }
    }

    // Explicit one-time migration. Read only the cached company list from the
    // current Surge profile. Do not replace existing groups or apply new routes.
    func verifyCompanyList() async -> Bool {
        guard shareDomains == nil, !busy, !shuttingDown, let file else { return false }
        busy = true
        defer { busy = false }
        do {
            let source = try await PolicyImport.companySource()
            let expanded = try await PolicyResolver.expandWithStats([source])
            guard !shuttingDown, shareDomains == nil,
                  let snapshot = MeshShareDomains.verifiedSnapshot(library.snapshot, against: expanded.rules)
            else { return false }
            var next = library
            next.snapshot = snapshot
            try next.save(to: file)
            adopt(next, rules: compiledRules)
            return true
        } catch { return false }
    }

    func syncSurge(includeNodes: Bool) async {
        await perform {
            let imported = try await PolicyImport.load(includeNodes: includeNodes)
            var snapshot = imported.snapshot
            guard !snapshot.groups.isEmpty else { throw EngineError.invalidResponse }
            let expanded = try await PolicyResolver.expandWithStats(snapshot.rules)
            snapshot.rules = expanded.rules
            snapshot.skipped += expanded.skipped
            try Self.validate(snapshot)
            var next = self.library
            if let text = imported.proxySection {
                let nodes = try ProxyFeeds.parse(Data(text.utf8))
                guard !nodes.isEmpty else { throw EngineError.invalidResponse }
                next.feeds.removeAll { $0.url == nil }
                next.feeds.insert(NodeFeed(name: "Surge", url: nil, nodes: nodes, daily: false), at: 0)
            }
            next.snapshot = snapshot
            next.imported = Date()
            try await self.commit(next)
        }
    }

    static func validate(_ snapshot: PolicySnapshot) throws {
        let company = snapshot.rules.filter { $0.target == "KNGROUP" }
        guard !company.isEmpty, company.allSatisfy({ ["DOMAIN", "DOMAIN-SUFFIX"].contains($0.type) && !$0.value.isEmpty }),
              !snapshot.rules.contains(where: { ["RULE-SET", "DOMAIN-SET"].contains($0.type) || $0.value.contains("://") })
        else { throw EngineError.invalidResponse }
    }

    func subscribe(name: String, url: URL, daily: Bool, replacing id: UUID? = nil) async {
        await perform {
            let nodes = try await ProxyFeeds.fetch(url)
            guard !nodes.isEmpty else { throw EngineError.invalidResponse }
            var next = self.library
            let feed = NodeFeed(id: id ?? UUID(), name: name, url: url, nodes: nodes, daily: daily)
            if let id, let index = next.feeds.firstIndex(where: { $0.id == id }) {
                next.feeds[index] = feed
            } else { next.feeds.append(feed) }
            try await self.commit(next)
        }
    }
    func refresh(_ feed: NodeFeed) async {
        if let url = feed.url { await subscribe(name: feed.name, url: url, daily: feed.daily, replacing: feed.id) }
        else { await syncSurge(includeNodes: true) }
    }
    func remove(_ feed: NodeFeed) async {
        await perform {
            var next = self.library
            next.feeds.removeAll { $0.id == feed.id }
            try await self.commit(next)
        }
    }
    // A temporary choice must not overwrite the imported automatic algorithm.
    func fixNode(_ node: String?, in group: PolicyGroup) async {
        guard !group.isClaude, group.name != "KNGROUP", library.snapshot.groups.contains(group),
              ["smart", "url-test", "fallback"].contains(group.type) else { return }
        if let node, !group.options.contains(node) || !additionalNodes.contains(node) { return }
        await perform {
            self.fixedNodes[group.name] = node
            self.chainResults.removeAll()
            if self.active { try await self.apply() }
        }
    }

    func choose(_ group: PolicyGroup, _ choice: String) async {
        guard group.name != "KNGROUP", group.type == "select",
              group.options.contains(choice) || additionalNodes.contains(choice) || (!group.isClaude && chains.contains(where: { $0.target == choice })),
              let index = library.snapshot.groups.firstIndex(of: group) else { return }
        await perform {
            var next = self.library
            if !group.options.contains(choice) { next.snapshot.groups[index].options.append(choice) }
            next.snapshot.groups[index].selected = choice
            let proposed = PolicyResolver.routes(groups: next.snapshot.groups, nodes: Set(self.supported.map(\.name)),
                                                 latency: self.latency, chains: Set(self.chains.map(\.target)),
                                                 fixedNodes: self.fixedNodes)
            if self.chains.contains(where: { chain in
                chain.hops.contains { proposed[$0]?.contains(chain.target) == true }
            }) {
                self.notice = "代理链不能引用自身。"
                return
            }
            try await self.commit(next)
        }
    }
    var additionalNodes: [String] {
        let reserved = Set(library.snapshot.groups.map(\.name))
            .union(PolicyResolver.routes(groups: [], nodes: [], latency: [:]).keys)
        return supported.map(\.name).filter { !reserved.contains($0) }
    }

    func enable(probe: Bool = true) async {
        await perform {
            try await self.apply()
            self.active = true
        }
        if active && probe { await measure() }
    }
    func disable() {
        let wasActive = active
        active = false
        appliedPorts = nil
        cancelledProbe = true
        runtime.stop()
        try? FileManager.default.removeItem(at: PolicyRuntime.company)
        if wasActive { onStopped?() }
    }

    private func apply() async throws {
        let generation = runtime.generation
        do {
            let snapshot = library.snapshot
            try Self.validate(snapshot)
            let company = snapshot.rules.filter { $0.target == "KNGROUP" }
            func domains(_ type: String) -> [String] {
                company.filter { $0.type == type }.map { $0.value.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
            }
            let names = ["exact": domains("DOMAIN"), "suffix": domains("DOMAIN-SUFFIX")]
            try FileManager.default.createDirectory(at: PolicyRuntime.directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(names).write(to: PolicyRuntime.company, options: .atomic)
            guard !shuttingDown else { throw EngineError.unavailable }
            let rules = effectiveRules
            let live = ports
            appliedPorts = nil
            try await runtime.apply(configuration(rules: rules))
            guard generation == runtime.generation else { throw CancellationError() }
            appliedPorts = live
        } catch {
            guard generation == runtime.generation else { throw CancellationError() }
            disable()
            notice = "分流入口启动失败或已停止，请检查端口。"
            throw error
        }
    }

    func measure(_ name: String? = nil, subset: Set<String>? = nil) async {
        await perform {
            defer {
                self.testing.removeAll()
            }
            self.cancelledProbe = false
            let nodes = self.supported.filter { (name == nil || $0.name == name) && (subset?.contains($0.name) ?? true) }
            guard !self.cancelledProbe else { return }
            self.testing = Set(nodes.map(\.name))
            if name == nil && subset == nil { self.lastProbe = Date() }
            var iterator = nodes.makeIterator()
            await withTaskGroup(of: (String, Int).self) { group in
                for _ in 0..<6 {
                    if let node = iterator.next() { group.addTask { (node.name, PolicyRuntime.probe(node)) } }
                }
                for await (id, ms) in group {
                    guard !self.cancelledProbe else { group.cancelAll(); break }
                    self.latency[id] = ms
                    self.testing.remove(id)
                    if !self.shuttingDown, let node = iterator.next() {
                        group.addTask { (node.name, PolicyRuntime.probe(node)) }
                    }
                }
            }
            if self.active && !self.cancelledProbe { try await self.apply() }
        }
    }
    #if INTEGRATION
    func fixture(_ data: PolicyLibrary, times: [String:Int], file: URL) {
        self.file = file
        adopt(data, rules: try! PriorityPlan.compile(data.snapshot, rows: data.priorityRows ?? PriorityRow.defaults))
        latency = times
        compatible = Set(data.nodes.map(\.name))
    }
    #endif
    #if UI_CHECK
    func fixture(_ data: PolicyLibrary, times: [String: Int]) {
        adopt(data, rules: try! PriorityPlan.compile(data.snapshot, rows: data.priorityRows ?? PriorityRow.defaults))
        latency = times
        compatible = Set(data.nodes.map(\.name))
    }
    #endif
}

extension PolicyCenter {
    var chains: [ProxyChain] { library.chains ?? [] }

    var chainGroups: [String] {
        let resolved = routes, nodes = Set(additionalNodes)
        return library.snapshot.groups.map(\.name).filter {
            guard let choices = resolved[$0] else { return false }
            return !choices.isEmpty && choices.allSatisfy(nodes.contains)
        }
    }

    private func compiledChains(routes: [String:[String]]) -> [String:CompiledChain] {
        let nodes = Set(additionalNodes)
        var result = [String:CompiledChain]()
        for (id, values) in Dictionary(grouping: chains, by: \.target) where values.count == 1 {
            result[id] = values[0].compile(routes: routes, nodes: nodes)
        }
        return result
    }

    func outletTitle(_ target: String) -> String {
        guard target.hasPrefix("chain:") else { return target }
        return "⛓ " + (chains.first { $0.target == target }?.name ?? L("不可用"))
    }

    func chainProblem(_ chain: ProxyChain) -> String? {
        let name = chain.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 64, !name.contains(where: { $0.isNewline }),
              !chains.contains(where: { $0.id != chain.id && $0.name == name }) else {
            return L("请输入不重复的代理链名称，最多 64 个字符。")
        }
        guard chain.compile(routes: routes, nodes: Set(additionalNodes)) != nil else {
            return L("请检查入口和每一跳，避免重复、嵌套或不可用的节点。")
        }
        return nil
    }

    func saveChain(_ draft: ProxyChain) async -> Bool {
        guard !busy, !shuttingDown, chainProblem(draft) == nil else { return false }
        var chain = draft
        chain.name = chain.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if chain.via != .mesh { chain.peer = ProxyChain().peer }
        var saved = false
        await perform {
            var next = self.library, updated = self.chains
            if let index = updated.firstIndex(where: { $0.id == chain.id }) { updated[index] = chain }
            else { updated.append(chain) }
            next.chains = updated
            try await self.commit(next)
            saved = true
        }
        return saved
    }

    func removeChain(_ chain: ProxyChain) async {
        guard chains.contains(chain) else { return }
        guard !priorities.contains(where: { $0.target == chain.target }),
              !library.snapshot.groups.contains(where: { $0.selected == chain.target }),
              !library.snapshot.rules.contains(where: { $0.target == chain.target }) else {
            notice = "请先在策略分组或路由优先级中更换出口，再删除代理链。"
            return
        }
        await perform {
            var next = self.library
            next.chains?.removeAll { $0.id == chain.id }
            for index in next.snapshot.groups.indices {
                next.snapshot.groups[index].options.removeAll { $0 == chain.target }
            }
            try await self.commit(next)
        }
    }

    func testChain(_ chain: ProxyChain) async {
        guard chains.contains(chain), !busy, !shuttingDown else { return }
        await perform {
            self.testing.insert(chain.target)
            defer { self.testing.remove(chain.target) }
            let request = self.configuration(rules: self.effectiveRules)
            let result = try? await PolicyRuntime.probeChain(request, id: chain.target, directory: Mesh.runtime)
            guard request.warpSocks == self.ports.socks, request.warpHTTP == self.ports.http else { return }
            self.chainResults[chain.target] = result ?? L("测试失败")
        }
    }
}
