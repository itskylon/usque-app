import Combine
import CoreLocation
import CoreWLAN
import Foundation

@MainActor protocol CityPositioning: AnyObject {
    var isAuthorized: Bool { get }
    func start(_ receive: @escaping (RouteOrigin) -> Void)
    func stop()
}

// CoreWLAN can block on IPC. Query the radio off the main actor, independently
// of the default route. No interface means we don't know the power state.
private func readWiFiPower() async -> Bool? {
    CWWiFiClient.shared().interface()?.powerOn()
}

// Constructed on the main run loop only while the path view is open. Keep the
// delegate for authorization changes, but never subscribe to continuous fixes.
@MainActor private final class SystemCityRequest: NSObject, CityPositioning, @preconcurrency CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var receive: ((RouteOrigin) -> Void)?
    private var authorization: CLAuthorizationStatus?
    private var timeout: Task<Void, Never>?
    var isAuthorized: Bool { manager.authorizationStatus == .authorizedAlways }

    func start(_ receive: @escaping (RouteOrigin) -> Void) {
        self.receive = receive
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
        manager.delegate = self
        locationManagerDidChangeAuthorization(manager)
    }

    func stop() {
        receive = nil
        manager.delegate = nil
        cancelFix()
    }

    private func cancelFix() {
        timeout?.cancel()
        timeout = nil
        manager.stopUpdatingLocation()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        guard receive != nil, status != authorization else { return }
        authorization = status
        cancelFix()
        switch status {
        case .notDetermined:
            beginWait(seconds: 45)
            manager.requestWhenInUseAuthorization()
        case .authorizedAlways:
            beginWait(seconds: 15)
            manager.requestLocation()
        case .restricted, .denied: receive?(.denied)
        default: receive?(.unavailable)
        }
    }

    private func beginWait(seconds: UInt64) {
        receive?(.locating)
        timeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            self?.finish(.timedOut)
        }
    }

    private func finish(_ result: RouteOrigin) {
        guard timeout != nil else { return }
        cancelFix()
        receive?(result)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard isAuthorized else { return }
        finish(locations.last.map { RouteOrigin.from($0) } ?? .unavailable)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        finish((error as? CLError)?.code == .denied ? .denied : .unavailable)
    }
}

@MainActor final class OriginLocator: ObservableObject {
    @Published private(set) var state: RouteOrigin = .locating
    private let defaults: UserDefaults
    private let makeRequest: @MainActor () -> CityPositioning
    private let wifiPower: @MainActor () async -> Bool?
    private let retryDelay: Duration
    private let lookup: (OriginNetwork) async -> RouteOrigin
    private var request: CityPositioning?
    private var recoveryTask: Task<Void, Never>?
    private var estimateTask: Task<Void, Never>?

    // Earlier releases only stored a city. Keep it in the picker without
    // turning an old selection into an opt-out of automatic detection.
    var previousCity: RouteAtlas.City? {
        RouteAtlas.shared.city(defaults.string(forKey: "routeOriginCity"))
    }

    init(defaults: UserDefaults = .standard,
         makeRequest: @escaping @MainActor () -> CityPositioning = { SystemCityRequest() },
         wifiPower: @escaping @MainActor () async -> Bool? = { await readWiFiPower() },
         retryDelay: Duration = .seconds(3),
         lookup: @escaping (OriginNetwork) async -> RouteOrigin = { await $0.estimate() }) {
        self.defaults = defaults
        self.makeRequest = makeRequest
        self.wifiPower = wifiPower
        self.retryDelay = retryDelay
        self.lookup = lookup
    }

    func start() {
        start(allowRetry: true)
    }

    private func start(allowRetry: Bool) {
        guard request == nil, estimateTask == nil else { return }
        let mode = defaults.string(forKey: "routeOriginMode")
        if mode == "hidden" {
            state = .hidden
        } else if mode == "manual", let city = previousCity {
            state = .manual(city.id)
        } else {
            state = .locating
            let service = makeRequest()
            request = service
            service.start { [weak self, weak service] result in
                guard let self, let service, self.request === service else { return }
                // Permission can be granted from System Settings during an IP estimate.
                self.estimateTask?.cancel()
                self.estimateTask = nil
                self.recoveryTask?.cancel()
                if (result == .unavailable || result == .timedOut) && service.isAuthorized {
                    self.checkRadio(after: result, allowRetry: allowRetry)
                } else {
                    self.state = result
                }
            }
        }
    }

    // A Mac using Ethernet can regain positioning when Wi-Fi is switched on
    // without changing its network route. Only watch power after a failed fix.
    private func checkRadio(after failure: RouteOrigin, allowRetry: Bool) {
        recoveryTask = Task { [weak self, wifiPower, retryDelay] in
            let power = await wifiPower()
            guard !Task.isCancelled, self?.request?.isAuthorized == true else { return }
            if power == false {
                self?.state = .wifiOff
                while true {
                    do { try await Task.sleep(for: retryDelay) } catch { return }
                    let current = await wifiPower()
                    guard !Task.isCancelled, self?.state == .wifiOff else { return }
                    guard let current else {
                        self?.state = failure
                        return
                    }
                    if current { break }
                }
            } else if power == true && failure == .unavailable && allowRetry {
                // Give macOS a single retry for a transient failure, including
                // the first few seconds after the radio has powered up.
                do { try await Task.sleep(for: retryDelay) } catch { return }
            } else {
                self?.state = failure
                return
            }
            guard !Task.isCancelled, let self, self.request?.isAuthorized == true else { return }
            self.stop()
            self.start(allowRetry: power == false)
        }
    }

    func stop() {
        recoveryTask?.cancel()
        recoveryTask = nil
        request?.stop()
        request = nil
        estimateTask?.cancel()
        estimateTask = nil
    }

    func useAutomatic() {
        stop()
        defaults.removeObject(forKey: "routeOriginMode")
        start()
    }

    func select(_ city: RouteAtlas.City?) {
        stop()
        defaults.set(city?.id, forKey: "routeOriginCity")
        defaults.set(city == nil ? "hidden" : "manual", forKey: "routeOriginMode")
        state = city.map { .manual($0.id) } ?? .hidden
    }

    func estimate(_ network: OriginNetwork) {
        guard state.offersIP else { return }
        recoveryTask?.cancel()
        recoveryTask = nil
        guard !network.proxied else { state = .proxyExit; return }
        state = .estimating
        estimateTask = Task { [weak self, lookup] in
            guard !Task.isCancelled else { return }
            let result = await lookup(network)
            guard !Task.isCancelled else { return }
            self?.state = result
            self?.estimateTask = nil
        }
    }

    func networkChanged() {
        switch state {
        case .ip, .estimating, .proxyExit, .ipFailed:
            stop()
            start()
        default: break
        }
    }
}
