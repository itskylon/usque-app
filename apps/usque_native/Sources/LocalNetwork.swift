import CoreWLAN
import Foundation
import Network
import SystemConfiguration

struct LocalNetwork: Equatable, Sendable {
    var kind: String = ""
    var ssid: String?
    var ip: String?
    var gateway: String?
    var gatewayMS: Double?

    static func read() async -> LocalNetwork {
        // CoreWLAN and SystemConfiguration can both make synchronous IPC calls.
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: snapshot())
            }
        }
    }

    private static func snapshot() -> LocalNetwork {
        guard let store = SCDynamicStoreCreate(nil, "Usque" as CFString, nil, nil) else { return LocalNetwork() }
        func values(_ path: String) -> [String: Any] {
            SCDynamicStoreCopyValue(store, path as CFString) as? [String: Any] ?? [:]
        }

        // A VPN can own the default route. Fall back to the configured service
        // order and keep address, router and link type on the same interface.
        let order = values("Setup:/Network/Global/IPv4")["ServiceOrder"] as? [String] ?? []
        var fallback: (LocalNetwork, String)?
        for family in ["IPv4", "IPv6"] {
            let global = values("State:/Network/Global/\(family)")
            let primary = global["PrimaryService"] as? String
            let services = primary.map { first in [first] + order.filter { $0 != first } } ?? order
            for service in services {
                let state = values("State:/Network/Service/\(service)/\(family)")
                guard let name = state["InterfaceName"] as? String,
                      name.hasPrefix("en") || name.hasPrefix("pdp_ip"),
                      let addresses = state["Addresses"] as? [String],
                      let address = addresses.first(where: {
                          family == "IPv4" ? IPv4Address($0)?.isLinkLocal == false : IPv6Address($0)?.isLinkLocal == false
                      }) ?? addresses.first else { continue }

                let setup = values("Setup:/Network/Service/\(service)/Interface")
                let hardware = setup["Hardware"] as? String
                let kind = hardware == "AirPort" ? "wifi" : hardware == "Ethernet" ? "ethernet" : "other"
                let router = state["Router"] as? String ?? (service == primary ? global["Router"] as? String : nil)
                let network = LocalNetwork(kind: kind, ip: address, gateway: router)
                if router != nil { return network.measured(on: name) }
                if fallback == nil { fallback = (network, name) }
            }
        }
        return fallback.map { $0.0.measured(on: $0.1) } ?? LocalNetwork()
    }

    private func measured(on name: String) -> LocalNetwork {
        var result = self
        if kind == "wifi", let ssid = CWWiFiClient.shared().interface(withName: name)?.ssid(), !ssid.isEmpty {
            result.ssid = ssid
        }
        if let gateway { result.gatewayMS = Self.ping(gateway, on: name) }
        return result
    }

    private static func ping(_ gateway: String, on name: String) -> Double? {
        let ipv6 = IPv6Address(gateway) != nil
        guard ipv6 || IPv4Address(gateway) != nil else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ipv6 ? "/sbin/ping6" : "/sbin/ping")
        process.arguments = ["-n", "-c", "1", ipv6 ? "-I" : "-b", name, gateway]
        process.environment = ["LC_ALL": "C"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
            if process.isRunning { process.terminate() }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let reply = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard let start = reply.range(of: "time=")?.upperBound else { return nil }
        return Double(reply[start...].prefix { $0.isNumber || $0 == "." })
    }
}
