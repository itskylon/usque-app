import CoreLocation
import Foundation
import Network

// A city ID is enough for the map. Do not retain a CLLocation, an IP response
// or a street-level coordinate in the view model, preferences or history.
enum RouteOrigin: Equatable {
    case locating, denied, unavailable, wifiOff, timedOut, inaccurate, outsideAtlas, hidden
    case estimating, ipFailed, proxyExit
    case system(String), ip(String), manual(String)

    var city: RouteAtlas.City? {
        switch self {
        case .system(let id), .ip(let id), .manual(let id): return RouteAtlas.shared.city(id)
        default: return nil
        }
    }

    var node: RouteNode {
        let title: String
        switch self {
        case .system: title = L("本机 · 系统定位")
        case .ip: title = L("本机 · IP 估算")
        case .manual: title = L("本机 · 手选")
        default: title = L("本机")
        }
        let place = city
        return RouteNode(role: .local, title: title, name: place?.label ?? description,
                         label: place?.name, point: place?.point)
    }

    var description: String {
        switch self {
        case .locating: return L("正在定位…")
        case .estimating: return L("正在估算…")
        case .denied: return L("定位未授权")
        case .unavailable: return L("定位不可用")
        case .wifiOff: return L("Wi-Fi 已关闭")
        case .timedOut: return L("定位超时")
        case .inaccurate: return L("定位精度不足")
        case .outsideAtlas: return L("未匹配到城市")
        case .ipFailed: return L("IP 估算失败")
        case .proxyExit: return L("检测到代理出口")
        case .hidden: return L("已隐藏位置")
        default: return L("位置未知")
        }
    }

    var offersIP: Bool {
        switch self {
        case .denied, .unavailable, .wifiOff, .timedOut, .inaccurate, .outsideAtlas, .ipFailed, .proxyExit: return true
        default: return false
        }
    }

    static func from(_ fix: CLLocation, now: Date = Date()) -> Self {
        guard CLLocationCoordinate2DIsValid(fix.coordinate),
              fix.horizontalAccuracy >= 0,
              (-5...300).contains(now.timeIntervalSince(fix.timestamp)) else { return .unavailable }
        guard fix.horizontalAccuracy <= 10_000 else { return .inaccurate }
        guard let city = RouteAtlas.shared.nearby(fix) else { return .outsideAtlas }
        return .system(city.id)
    }
}

extension RouteAtlas {
    // Bound the search: the offline atlas is deliberately sparse. Don't snap
    // a fix at sea or in a remote area to an arbitrarily distant capital.
    func nearby(_ fix: CLLocation, country: String? = nil) -> City? {
        var best: City?
        var radius: CLLocationDistance = 35_000
        for city in cities where (country == nil || country == city.country)
            && abs(city.lat - fix.coordinate.latitude) < 0.33 {
            let distance = CLLocation(latitude: city.lat, longitude: city.lon).distance(from: fix)
            if distance <= radius {
                best = city
                radius = distance
            }
        }
        return best
    }
}

// This is a separate, explicit action. Use the Mac's normal network policy.
// Never override system proxies or try a direct path around a tunnel.
struct OriginNetwork: Equatable {
    let v4, v6: String
    let proxied: Bool
    let connected: Bool

    init(_ session: Session, systemProxy: Bool = false) {
        connected = session.connected
        v4 = session.connected ? session.exit.string(1) : ""
        v6 = session.connected ? session.exit.string(2) : ""
        proxied = systemProxy || session.active(1) || session.active(4)
    }

    func decode(_ data: Data) -> RouteOrigin {
        struct Location: Decodable {
            let ip, country_code: String
            let city: String?
            let latitude, longitude: Double?
        }
        guard !proxied else { return .proxyExit }
        guard data.count <= 16_384, let value = try? JSONDecoder().decode(Location.self, from: data)
        else { return .ipFailed }
        if let address = IPv4Address(value.ip) {
            if connected {
                guard let exit = IPv4Address(v4), exit != address else { return .proxyExit }
            }
        } else if let address = IPv6Address(value.ip) {
            if connected {
                guard let exit = IPv6Address(v6), exit != address, !address.isIPv4Mapped else { return .proxyExit }
            }
        } else { return .ipFailed }
        let country = value.country_code.uppercased()
        if let name = value.city, let city = RouteAtlas.shared.matching(name, country: country) {
            return .ip(city.id)
        }
        if let lat = value.latitude, let lon = value.longitude,
           (-90...90).contains(lat), (-180...180).contains(lon),
           let city = RouteAtlas.shared.nearby(CLLocation(latitude: lat, longitude: lon), country: country) {
            return .ip(city.id)
        }
        return .ipFailed
    }

    func estimate() async -> RouteOrigin {
        guard !proxied else { return .proxyExit }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 8
        let client = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { client.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://api.ip.sb/geoip")!)
        request.setValue("Usque-Native/0.4", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (bytes, reply) = try await client.bytes(for: request)
            guard (reply as? HTTPURLResponse)?.statusCode == 200 else { return .ipFailed }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 16_384 else { return .ipFailed }
                data.append(byte)
            }
            return decode(data)
        } catch { return .ipFailed }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
