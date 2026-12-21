import AppKit
import AuthenticationServices
import SwiftUI

/// Mirrors the desktop callback contract. Only a single DNS label is accepted,
/// and a callback from any other organization must never reach the engine.
enum EnrollmentAuthorization {
    static func team(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard (1...63).contains(value.utf8.count), !value.hasPrefix("-"), !value.hasSuffix("-"),
              value.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 })
        else { return nil }
        return value
    }

    /// Only the local display name changes. Access must receive the exact team.
    static func accountName(team: String, existing: [String]) -> String {
        let names = Set(existing.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        guard names.contains(team.lowercased()) else { return team }
        for index in 1...(names.count + 1) {
            let suffix = index == 1 ? " (macOS)" : " (macOS \(index))"
            let candidate = String(team.prefix(64 - suffix.count)) + suffix
            if !names.contains(candidate.lowercased()) { return candidate }
        }
        return team
    }

    static func accepts(_ callback: URL, for team: String) -> Bool {
        let raw = callback.absoluteString
        guard raw.utf8.count <= 65_536,
              let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "com.cloudflare.warp",
              parts.percentEncodedHost?.lowercased() == "\(team).cloudflareaccess.com",
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.percentEncodedPath == "/auth", parts.fragment == nil,
              let query = parts.percentEncodedQuery,
              query.hasPrefix("token="), query.count > 6, !query.contains("&") else { return false }
        return raw.dropLast(query.count + 1).lowercased() == "com.cloudflare.warp://\(team).cloudflareaccess.com/auth"
    }
}

@MainActor
private final class SignInBrowser: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var attempt: UUID?
    private weak var anchor: NSWindow?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor ?? ASPresentationAnchor()
    }

    func open(team: String, completion: @escaping (URL?) -> Void) {
        cancel()
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow,
              let url = URL(string: "https://\(team).cloudflareaccess.com/warp") else {
            completion(nil)
            return
        }
        anchor = window
        let id = UUID()
        attempt = id
        let handler: ASWebAuthenticationSession.CompletionHandler = { [weak self] url, _ in
            Task { @MainActor in
                guard let self, self.attempt == id else { return }
                self.attempt = nil
                self.session = nil
                completion(url)
            }
        }
        let browser: ASWebAuthenticationSession
        if #available(macOS 14.4, *) {
            browser = ASWebAuthenticationSession(url: url, callback: .customScheme("com.cloudflare.warp"),
                                                 completionHandler: handler)
        } else {
            browser = ASWebAuthenticationSession(url: url, callbackURLScheme: "com.cloudflare.warp",
                                                 completionHandler: handler)
        }
        browser.presentationContextProvider = self
        session = browser
        guard browser.start() else {
            cancel()
            completion(nil)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 300) { [weak self] in
            guard self?.attempt == id else { return }
            self?.cancel()
            completion(nil)
        }
    }

    func cancel() {
        attempt = nil
        session?.cancel()
        session = nil
    }
}

@MainActor
struct EnrollmentSheet: View {
    let engine: Engine
    /// Empty adds a separate account. A nonempty ID only permits first-run setup.
    let profileID: String
    let onSuccess: () -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser = SignInBrowser()
    @State private var organization = "knwork"
    @State private var accepted = false
    @State private var authenticating = false
    @State private var registering = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Cloudflare Zero Trust", systemImage: "lock.shield").font(.title2.bold())
            Text(profileID.isEmpty ? L("使用组织账号添加独立配置，保留原有账号。") : L("在 Cloudflare 的登录窗口完成验证，随后将此 Mac 注册到组织。"))
                .foregroundStyle(.secondary)
            TextField(L("组织名称"), text: $organization, prompt: Text("knwork"))
                .textFieldStyle(.roundedBorder).controlSize(.large)
                .disabled(authenticating || registering)
            Toggle(L("我同意 Cloudflare 服务条款并已阅读隐私政策"), isOn: $accepted)
                .disabled(authenticating || registering)
            HStack(spacing: 12) {
                Link(L("服务条款"), destination: URL(string: "https://www.cloudflare.com/application/terms/")!)
                Link(L("应用隐私政策"), destination: URL(string: "https://www.cloudflare.com/application/privacypolicy/")!)
                Link(L("Zero Trust 隐私政策"), destination: URL(string: "https://www.cloudflare.com/privacypolicy/")!)
            }.font(.callout)
            if let failure {
                Text(failure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                if registering || authenticating {
                    ProgressView().controlSize(.small)
                    Text(registering ? L("正在注册设备…") : L("等待组织登录…")).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("取消")) { browser.cancel(); dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(registering)
                Button(L("继续登录"), action: signIn)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!accepted || EnrollmentAuthorization.team(organization) == nil || authenticating || registering)
            }
        }
        .padding(24).frame(width: 540)
        .interactiveDismissDisabled(registering)
        .onDisappear { browser.cancel() }
    }

    private func signIn() {
        guard accepted, let team = EnrollmentAuthorization.team(organization) else { return }
        failure = nil
        authenticating = true
        browser.open(team: team) { callback in
            authenticating = false
            guard let callback, EnrollmentAuthorization.accepts(callback, for: team) else {
                failure = L("登录取消、超时或未收到匹配此组织的回调。")
                return
            }
            registering = true
            Task {
                defer { registering = false }
                do {
                    try await register(team: team, callback: callback)
                    dismiss()
                    onSuccess()
                } catch let error as EngineError {
                    failure = error.errorDescription
                } catch {
                    failure = L("暂时无法确认设备注册结果。请刷新账号状态，避免重复注册。")
                }
            }
        }
    }

    private func register(team: String, callback: URL) async throws {
        guard let catalog = try await engine.call(11, Wire().setting(1, 1)).message(12) else {
            throw EngineError.invalidResponse
        }
        let zeroTrust = Wire().setting(1, team).setting(2, callback.absoluteString)
        let identity = Wire().setting(1, 4).setting(3, 1).setting(4, Locale.current.identifier).setting(7, zeroTrust)
        if profileID.isEmpty {
            guard let network = catalog.message(4) else { throw EngineError.invalidResponse }
            let id = UUID().uuidString.lowercased()
            let name = EnrollmentAuthorization.accountName(team: team, existing: catalog.messages(1).map { $0.string(2) })
            let profile = network.setting(1, id).setting(2, name)
            let response = try await engine.call(26, Wire().setting(1, profile).setting(2, identity))
            guard response.message(12)?.messages(1).contains(where: { $0.string(1) == id }) == true else {
                throw EngineError.invalidResponse
            }
            return
        }

        guard catalog.string(2) == profileID else { throw EngineError.rejected("ACTIVE_PROFILE_CHANGED") }
        let operation = UUID().uuidString.lowercased()
        let request = Wire().setting(1, operation).setting(2, profileID).setting(3, identity)
        // Initial provisioning never overwrites an identity. Reconcile ambiguous
        // responses with the durable operation instead of replaying the callback.
        let result: Wire?
        do {
            result = try await engine.call(49, request).message(26)
        } catch EngineError.rejected(let code) {
            throw EngineError.rejected(code)
        } catch {
            result = nil
        }
        var state = result
        for _ in 0..<12 where state == nil || state?.int(3) == 2 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            state = try await engine.call(50, Wire().setting(1, profileID).setting(2, 1)).message(26)
        }
        guard let state, state.string(2) == profileID else { throw EngineError.invalidResponse }
        guard state.int(3) == 4, state.string(1) == operation else {
            if state.int(3) == 2 { throw EngineError.timeout }
            if state.int(3) == 4 { throw EngineError.rejected("IDENTITY_ALREADY_EXISTS") }
            throw EngineError.rejected("ZERO_TRUST_REGISTRATION_FAILED")
        }
    }
}
