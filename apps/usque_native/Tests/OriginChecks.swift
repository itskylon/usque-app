import CoreLocation
import Foundation

@MainActor private final class FakeCityRequest: CityPositioning {
    var receive: ((RouteOrigin) -> Void)?
    var isAuthorized = true
    var stopped = false
    func start(_ receive: @escaping (RouteOrigin) -> Void) { self.receive = receive }
    func stop() { stopped = true } // Retain the callback to simulate a late result.
}

private actor FakeIPService {
    private(set) var calls = 0
    func lookup(_ network: OriginNetwork) -> RouteOrigin {
        calls += 1
        return network.decode(Data(#"{"ip":"192.0.2.11","country_code":"CN","city":"Shanghai"}"#.utf8))
    }
}

@MainActor func checkOrigin() async throws {
    func verify(_ ok: Bool, line: Int = #line) throws {
        guard ok else { throw EngineError.rejected("ORIGIN_CHECK_LINE_\(line)") }
    }
    let city = RouteAtlas.shared.matching("Shanghai", country: "CN")!
    let other = RouteAtlas.shared.matching("Tokyo", country: "JP")!
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func fix(_ accuracy: Double = 500, age: Double = 2, lat: Double = 31.22, lon: Double = 121.47) -> RouteOrigin {
        let input = CLLocation(coordinate: .init(latitude: lat, longitude: lon), altitude: 0,
                               horizontalAccuracy: accuracy, verticalAccuracy: -1, timestamp: now.addingTimeInterval(-age))
        return RouteOrigin.from(input, now: now)
    }
    let success = fix()
    try verify(success == .system(city.id) && success.node.point == city.point && !success.offersIP)
    try verify(RouteNode.summary([success.node]) == L("本机"))
    try verify(fix(-1) == .unavailable && fix(10_001) == .inaccurate)
    try verify(fix(age: 301) == .unavailable && fix(age: -10) == .unavailable)
    try verify(fix(lat: 0, lon: 0) == .outsideAtlas && fix(lat: 91) == .unavailable)
    try verify(RouteOrigin.denied.offersIP && RouteOrigin.outsideAtlas.offersIP && !RouteOrigin.locating.offersIP)

    let exit = Wire().setting(1, "192.0.2.10").setting(2, "2001:db8::a")
    let live = Wire().setting(1, 5).setting(7, exit)
    let network = OriginNetwork(Session(raw: live))
    func ipResult(_ ip: String, _ network: OriginNetwork = network) -> RouteOrigin {
        network.decode(Data(#"{"ip":"\#(ip)","country_code":"SG","city":"Singapore"}"#.utf8))
    }
    try verify(ipResult("192.0.2.10") == .proxyExit && ipResult("2001:0DB8:0::a") == .proxyExit)
    try verify(ipResult("::ffff:192.0.2.10") == .proxyExit && ipResult("bad") == .ipFailed)
    try verify(ipResult("2001:db8::2", OriginNetwork(Session(raw: live.setting(7, exit.removing(2))))) == .proxyExit)
    try verify(network.decode(Data(#"{"ip":"192.0.2.11","country_code":"cn","latitude":31.22,"longitude":121.47}"#.utf8)) == .ip(city.id))
    try verify(network.decode(Data(#"{"ip":"192.0.2.11","country_code":"JP","latitude":31.22,"longitude":121.47}"#.utf8)) == .ipFailed)
    try verify(network.decode(Data(repeating: 65, count: 16_385)) == .ipFailed)

    let suite = "UsqueOriginChecks-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(other.id, forKey: "routeOriginCity")
    var requests = [FakeCityRequest]()
    let service = FakeIPService()
    func model() -> OriginLocator {
        OriginLocator(defaults: defaults, makeRequest: {
            let request = FakeCityRequest()
            requests.append(request)
            return request
        }, wifiPower: { nil }, lookup: { await service.lookup($0) })
    }
    let locator = model()
    try verify(requests.isEmpty)
    locator.start()
    locator.start()
    try verify(requests.count == 1 && locator.state == .locating && locator.previousCity?.id == other.id)
    requests[0].receive?(success)
    locator.estimate(network)
    try verify(locator.state == success && locator.previousCity?.id == other.id)
    requests[0].receive?(.denied)
    try verify(locator.state == .denied && locator.state.node.point == nil)
    for kind in [1, 4] {
        let proxy = OriginNetwork(Session(raw: live.appending(15, Wire().setting(1, kind).setting(2, 3))))
        locator.estimate(proxy)
        try verify(locator.state == .proxyExit && ipResult("192.0.2.11", proxy) == .proxyExit)
    }
    try verify(await service.calls == 0)
    locator.estimate(network)
    locator.estimate(network)
    try verify(locator.state == .estimating && !requests[0].stopped)
    let deadline = Date().addingTimeInterval(2)
    while locator.state == .estimating && Date() < deadline { await Task.yield() }
    try verify(await service.calls == 1)
    try verify(locator.state == .ip(city.id) && locator.previousCity?.id == other.id)
    locator.networkChanged()
    try verify(locator.state == .locating && requests.count == 2 && requests[0].stopped)
    requests[0].receive?(success)
    try verify(locator.state == .locating)
    requests[1].receive?(.unavailable)
    locator.estimate(network)
    requests[1].receive?(.locating)
    requests[1].receive?(success)
    await Task.yield()
    try verify(locator.state == success)
    requests[1].receive?(.denied)
    locator.estimate(network)
    locator.select(other)
    requests[1].receive?(success)
    await Task.yield()
    try verify(locator.state == .manual(other.id) && requests[1].stopped)
    let restored = model()
    restored.start()
    try verify(restored.state == .manual(other.id) && requests.count == 2)
    restored.select(nil)
    let hidden = model()
    hidden.start()
    try verify(hidden.state == .hidden && hidden.previousCity == nil && requests.count == 2)
    hidden.useAutomatic()
    try verify(requests.count == 3 && hidden.state == .locating)
    requests[2].receive?(success)
    try verify(hidden.state == success && defaults.persistentDomain(forName: suite)?.isEmpty != false)
    hidden.stop()
    try verify(requests[2].stopped)
    print("PASS one-shot city matching, explicit-only IP, WARP filtering, stale results, manual migration and privacy")

    var power: Bool? = false
    var probes = 0
    let recovering = OriginLocator(defaults: defaults, makeRequest: {
        let request = FakeCityRequest()
        requests.append(request)
        return request
    }, wifiPower: { probes += 1; return power }, retryDelay: .milliseconds(10),
       lookup: { await service.lookup($0) })
    func waitFor(_ state: RouteOrigin, line: Int = #line) async throws {
        let deadline = Date().addingTimeInterval(2)
        while recovering.state != state && Date() < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        try verify(recovering.state == state, line: line)
    }
    let initialCalls = await service.calls
    recovering.start()
    let first = requests.last!
    first.isAuthorized = false
    first.receive?(.denied)
    try verify(recovering.state == .denied)
    first.receive?(.timedOut)
    try verify(recovering.state == .timedOut && probes == 0)
    first.isAuthorized = true
    for result in [success, .outsideAtlas, .inaccurate] {
        first.receive?(result)
        try verify(recovering.state == result && probes == 0)
    }
    first.receive?(.unavailable)
    try await waitFor(.wifiOff)
    try verify(recovering.state.offersIP && recovering.state.node.point == nil)
    power = true
    try await waitFor(.locating)
    try verify(first.stopped && requests.count == 5)
    first.receive?(.denied)
    try verify(recovering.state == .locating)
    requests.last!.receive?(success)
    try verify(recovering.state == success)
    power = nil
    requests.last!.receive?(.unavailable)
    try await waitFor(.unavailable)
    power = false
    requests.last!.receive?(.timedOut)
    try await waitFor(.wifiOff)
    recovering.select(nil)
    power = true
    try await Task.sleep(for: .milliseconds(40))
    try verify(recovering.state == .hidden && requests.count == 5)
    try verify(await service.calls == initialCalls)
    print("PASS authorized Wi-Fi off, radio recovery, unknown power, no automatic IP and no hidden retries")

    recovering.useAutomatic()
    let transient = requests.last!
    transient.receive?(.unavailable)
    let retryDeadline = Date().addingTimeInterval(2)
    while !transient.stopped && Date() < retryDeadline { try await Task.sleep(for: .milliseconds(2)) }
    try verify(transient.stopped && requests.count == 7)
    requests.last!.receive?(.unavailable)
    try await waitFor(.unavailable)
    try verify(requests.count == 7)
    power = false
    recovering.useAutomatic()
    requests.last!.receive?(.unavailable)
    try await waitFor(.wifiOff)
    recovering.estimate(network)
    power = true
    try await waitFor(.ip(city.id))
    try await Task.sleep(for: .milliseconds(40))
    try verify(recovering.state == .ip(city.id) && requests.count == 8)
    try verify(await service.calls == initialCalls + 1)

    power = false
    recovering.useAutomatic()
    requests.last!.receive?(.unavailable)
    try await waitFor(.wifiOff)
    recovering.stop()
    let stoppedProbes = probes
    power = true
    try await Task.sleep(for: .milliseconds(40))
    try verify(probes == stoppedProbes && requests.last!.stopped && requests.count == 9)
    print("PASS bounded location retry, explicit IP override and power monitoring stops on page exit")
}
