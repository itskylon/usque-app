import CFNetwork
import Foundation
import os

struct WebTiming: Sendable {
    var date = Date()
    var ttfbMS: Double?
    var dnsMS: Double?
    var tcpMS: Double?
    var tlsMS: Double?
    var status: Int?
    var error: ProbeError?
    var isProxy: Bool?
}

enum ProbeError: String, Sendable {
    case timeout, certificate, unreachable, unavailable
}

enum WebsiteProbe {
    static func measure(_ url: URL, httpPort: Int? = nil, socksPort: Int? = nil) async -> WebTiming {
        guard url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil else { return WebTiming(error: .unavailable) }

        guard let config = configuration(httpPort: httpPort, socksPort: socksPort) else {
            return WebTiming(error: .unavailable)
        }
        let proxyPort = httpPort ?? socksPort
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        let delegate = MetricsDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (_, response) = try await session.data(for: request)
            var result = delegate.timing.withLock { $0 }
            guard let http = response as? HTTPURLResponse, result.ttfbMS != nil,
                  proxyPort == nil || result.isProxy == true else { return WebTiming(error: .unavailable) }
            result.status = http.statusCode
            return result
        } catch let error as URLError {
            switch error.code {
            case .timedOut: return WebTiming(error: .timeout)
            case .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired:
                return WebTiming(error: .certificate)
            case .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed,
                 .notConnectedToInternet:
                return WebTiming(error: .unreachable)
            default: return WebTiming(error: .unavailable)
            }
        } catch {
            return WebTiming(error: .unavailable)
        }
    }

    // Trace describes the Cloudflare edge serving this request, not a handshake.
    // Never use a system/default connection or retain the trace body (it contains an IP).
    static func traceColo(_ ports: TunnelPorts) async -> String? {
        guard ports.socks != nil || ports.http != nil,
              let config = configuration(httpPort: ports.socks == nil ? ports.http : nil, socksPort: ports.socks),
              let url = URL(string: "https://www.cloudflare.com/cdn-cgi/trace") else { return nil }
        let delegate = MetricsDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              delegate.timing.withLock({ $0.isProxy }) == true, data.count <= 8192,
              let body = String(data: data, encoding: .utf8) else { return nil }
        let lines = body.split(whereSeparator: \.isNewline)
        guard lines.contains("warp=on") || lines.contains("warp=plus") else { return nil }
        let codes = lines.filter { $0.hasPrefix("colo=") }
        guard codes.count == 1 else { return nil }
        return RouteNode.validColo(String(codes[0].dropFirst(5)))
    }

    private static func configuration(httpPort: Int?, socksPort: Int?) -> URLSessionConfiguration? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 8
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let proxyPort = httpPort ?? socksPort
        if let proxyPort {
            guard (1...65535).contains(proxyPort) else { return nil }
            let useHTTP = httpPort != nil
            config.connectionProxyDictionary = [
                (useHTTP ? kCFNetworkProxiesHTTPSEnable : kCFNetworkProxiesSOCKSEnable) as String: true,
                (useHTTP ? kCFNetworkProxiesHTTPSProxy : kCFNetworkProxiesSOCKSProxy) as String: "127.0.0.1",
                (useHTTP ? kCFNetworkProxiesHTTPSPort : kCFNetworkProxiesSOCKSPort) as String: proxyPort,
                kCFNetworkProxiesExcludeSimpleHostnames as String: false,
                kCFNetworkProxiesExceptionsList as String: [String]()
            ]
        }
        return config
    }

    private final class MetricsDelegate: NSObject, URLSessionTaskDelegate {
        let timing = OSAllocatedUnfairLock(initialState: WebTiming())

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            guard let tx = metrics.transactionMetrics.last, tx.resourceFetchType == .networkLoad else { return }
            func milliseconds(_ start: Date?, _ end: Date?) -> Double? {
                guard let start, let end, end >= start else { return nil }
                return end.timeIntervalSince(start) * 1000
            }
            // Start at task initiation so TTFB includes connection setup and any retries.
            var sample = WebTiming(ttfbMS: milliseconds(metrics.taskInterval.start, tx.responseStartDate),
                                   tlsMS: milliseconds(tx.secureConnectionStartDate, tx.secureConnectionEndDate),
                                   isProxy: tx.isProxyConnection)
            if !tx.isProxyConnection {
                sample.dnsMS = milliseconds(tx.domainLookupStartDate, tx.domainLookupEndDate)
                // connectEndDate includes TLS. HTTP/3 uses QUIC, so it has no TCP phase.
                if tx.networkProtocolName?.hasPrefix("h3") == false {
                    sample.tcpMS = milliseconds(tx.connectStartDate, tx.secureConnectionStartDate)
                }
            }
            timing.withLock { [sample] in $0 = sample }
        }
    }
}
