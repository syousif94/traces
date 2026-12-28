import Foundation
import Observation
import AuthenticationServices
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Intelligram: pay-as-you-go models without your own key (intelligram/docs/APP_INTEGRATION.md). Signing in
/// by email in the browser gives a key; the agent then runs as the OpenRouter provider on the proxy's
/// `base_url` with that key. Each server (Live / Test) keeps its own sign-in in the Keychain
/// (`aiproxy-live` / `aiproxy-test`), so switching doesn't sign out. URL building and the callback check
/// are in the core (`aiproxy.rs`, tested there).
@Observable @MainActor
final class AIProxy {
    static let shared = AIProxy()
    private let d = UserDefaults.standard

    enum Server: String, CaseIterable { case live, test }

    /// `GET {base_url}/key`.
    struct Status: Decodable, Equatable {
        let email: String?
        let usage_today: Double?
        let usage: Double?
        let limit: Double?
        let billing_status: String?
        let test_mode: Bool?
        let key_id: String?
        let app: String?
        let created_at: Double?
        /// The device the server has for this key: nil until it is reported (`reportDevice`).
        let device: AIProxyDevice?
    }

    /// Which server: Live (real money), or Test (Stripe test mode) when launched with `-aiproxyTest`.
    var server: Server {
        didSet {
            guard server != oldValue else { return }
            load()
            Push.shared.register()
            AppSettings.shared.aiProxyServerChanged()
        }
    }
    private(set) var account: AiProxyAccount?
    private(set) var status: Status?
    /// Why the status couldn't be read (not shown for a sign-out).
    private(set) var statusError: String?
    var isTest: Bool { server == .test }
    var host: String { aiproxyHost(test: isTest) }
    var signedIn: Bool { account != nil }
    /// The OpenRouter base URL for this server: the signed-in one, else `{host}/api/v1`.
    var baseURL: String { account?.baseUrl ?? "\(host)/api/v1" }

    /// `GET {base_url}/apps/traces/models` (no key): the agent models the server's admin recommends, in their
    /// order. The first one the server lists is the default for anyone who hasn't chosen a model; an empty
    /// list leaves the choice to the app. The last answer is kept per server for when it can't be reached.
    private(set) var recommended: [String] = []
    private var recommendedAsked: (server: Server, at: Date)?

    func loadRecommended() async {
        let asked = server
        recommended = d.stringArray(forKey: "aiProxyRecommended.\(asked.rawValue)") ?? []
        // The server's answer may be a minute old anyway: don't ask on every view that loads the models.
        if let last = recommendedAsked, last.server == asked, Date().timeIntervalSince(last.at) < 60 { return }
        guard let url = URL(string: "\(host)/api/v1/apps/traces/models"),
              let (data, resp) = try? await URLSession.shared.data(from: url), (resp as? HTTPURLResponse)?.statusCode == 200,
              let list = Self.parseRecommended(data) else { return }
        recommendedAsked = (asked, Date())
        d.set(list, forKey: "aiProxyRecommended.\(asked.rawValue)")
        if asked == server { recommended = list }
    }

    nonisolated static func parseRecommended(_ data: Data) -> [String]? {
        struct Body: Decodable { struct D: Decodable { let models: [String: [String]] }; let data: D }
        return (try? JSONDecoder().decode(Body.self, from: data)).map { $0.data.models["agent"] ?? [] }
    }

    /// Free, upstream-free test model on the Test server: replies with the last user message.
    static let echoModel = "aiproxy/echo"

    private init() {
        // Live, always: Settings has no switch any more. The Test server (Stripe test mode, the free
        // Echo model) is for development, picked with the launch argument `-aiproxyTest`.
        server = ProcessInfo.processInfo.arguments.contains("-aiproxyTest") ? .test : .live
        load()
    }

    private var keychainAccount: String { "aiproxy-\(server.rawValue)" }

    private struct Stored: Codable { let key: String; let email: String; let base_url: String }

    private func load() {
        status = nil
        statusError = nil
        account = Keychain.get(keychainAccount)
            .flatMap { try? JSONDecoder().decode(Stored.self, from: Data($0.utf8)) }
            // A sign-in saved under the server's earlier address (aiproxy.sammyy.dev) moves to this one.
            .map { AiProxyAccount(key: $0.key, email: $0.email, baseUrl: $0.base_url.hasPrefix(host + "/") ? $0.base_url : "\(host)/api/v1") }
    }

    private func store(_ a: AiProxyAccount?) {
        account = a
        status = nil
        statusError = nil
        let json = a.flatMap { try? JSONEncoder().encode(Stored(key: $0.key, email: $0.email, base_url: $0.baseUrl)) }
        Keychain.set(json.flatMap { String(data: $0, encoding: .utf8) } ?? "", for: keychainAccount)
    }

    /// The code in `traces://signin?code=123456`, which the "Open Traces" button of the sign-in email opens.
    /// Nil for anything else (the key callback is `traces://aiproxy`, checked in the core).
    nonisolated static func signInCode(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "traces", url.host()?.lowercased() == "signin",
              let code = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "code" })?.value,
              code.count == 6, code.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return code
    }

    /// The email's button brought Traces forward with the code. The sign-in page that asked for it is still
    /// open and is the browser's, so the code can't be typed there from here: it goes on the clipboard to paste.
    @discardableResult
    static func receiveSignInCode(_ url: URL) -> Bool {
        guard let code = signInCode(url) else { return false }
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        #else
        UIPasteboard.general.string = code
        #endif
        return true
    }

    /// Opens `{host}/connect` in the system browser sheet and keeps the key it returns.
    /// `authenticate` is SwiftUI's `webAuthenticationSession` (an ASWebAuthenticationSession, not ephemeral).
    func signIn(_ authenticate: (URL) async throws -> URL) async throws {
        let state = UUID().uuidString
        let test = isTest
        guard let url = URL(string: aiproxyConnectUrl(test: test, state: state)) else { return }
        let callback: URL
        do {
            callback = try await authenticate(url)
        } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
            return
        }
        let a = try aiproxyParseCallback(callback: callback.absoluteString, test: test, state: state)
        // The server may have been switched while the browser was open: keep it for the one it came from.
        guard test == isTest else { return }
        store(a)
        Push.shared.register()
        await reportDevice(a)
        await refreshStatus()
    }

    /// "Sign out" forgets this server's key, and tells the server to stop notifying this device.
    func signOut() {
        if let a = account, let token = Push.shared.token { Task { await Self.devices(a, method: "DELETE", path: "/\(token)", body: nil) } }
        store(nil)
    }

    /// `POST {base_url}/devices`: where "your reply is ready" goes for this account. Sent at every
    /// launch and after sign-in (tokens change). The server corrects a wrong `environment` itself.
    func registerDevice(token: String) async {
        guard let a = account else { return }
        #if DEBUG
        let environment = "sandbox"
        #else
        let environment = "production"
        #endif
        #if os(macOS)
        let platform = "macos"
        #else
        let platform = "ios"
        #endif
        let body = ["token": token, "bundle_id": Bundle.main.bundleIdentifier ?? "", "environment": environment, "platform": platform]
        await Self.devices(a, method: "POST", path: "", body: body)
    }

    private static func devices(_ a: AiProxyAccount, method: String, path: String, body: [String: String]?) async {
        guard let url = URL(string: "\(a.baseUrl)/devices\(path)") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(a.key)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        _ = try? await URLSession.shared.data(for: req)
    }

    /// Reads email, today's spend and the limit. A 401 means the key was revoked: signed out.
    func refreshStatus() async {
        guard let a = account, let url = URL(string: "\(a.baseUrl)/key") else { return }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(a.key)", forHTTPHeaderField: "Authorization")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard account?.key == a.key else { return }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 { signOut(); return }
            guard (200..<300).contains(code) else {
                statusError = Self.message(data) ?? "Traces AI answered \(code)"
                return
            }
            struct Wrap: Decodable { let data: Status }
            let s = try JSONDecoder().decode(Wrap.self, from: data).data
            status = s
            statusError = nil
            // A key from an older build, a renamed device, a system update: tell the server.
            if AIProxyDevice.needsReport(server: s.device, current: Self.currentDevice()) { await reportDevice(a) }
        } catch {
            guard account?.key == a.key else { return }
            statusError = error.localizedDescription
        }
    }

    private static func message(_ data: Data) -> String? { AIProxyAPI.message(data) }

    // MARK: The key's device

    /// This device, as `POST /key/device` wants it.
    static func currentDevice() -> AIProxyDevice {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let version = "\(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
        #if os(macOS)
        return AIProxyDevice(name: Host.current().localizedName, model: sysctl("hw.model"), platform: "macos", os: "macOS \(version)").normalized
        #else
        let d = UIDevice.current
        let platform = switch d.userInterfaceIdiom { case .pad: "ipados"; case .vision: "visionos"; case .mac: "macos"; default: "ios" }
        // "iOS 27.0", "iPadOS 27.0". The name is a plain "iPhone" without the device-name entitlement.
        return AIProxyDevice(name: d.name, model: ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? sysctl("hw.machine"),
                             platform: platform, os: "\(d.systemName) \(version)").normalized
        #endif
    }

    private static func sysctl(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        let s = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return s.isEmpty ? nil : s
    }

    /// What was last sent for which key, so a server that keeps it differently isn't sent it at every refresh.
    private var deviceSent: (key: String, device: AIProxyDevice)?
    /// A server from before `/key/device` answered 404: not asked again for a while.
    private var deviceUnsupported: (server: Server, at: Date)?

    /// `POST {base_url}/key/device`: which device this key lives on, for the account page and the other
    /// apps. Sent after sign-in and when `GET /key` shows another one. Silent: a failure is tried again
    /// at the next refresh, and an older server (404) is left alone.
    private func reportDevice(_ a: AiProxyAccount) async {
        let device = Self.currentDevice()
        guard !device.isEmpty, let url = URL(string: "\(a.baseUrl)/key/device") else { return }
        if let sent = deviceSent, sent.key == a.key, sent.device == device { return }
        let asked = server
        if let u = deviceUnsupported, u.server == asked, Date().timeIntervalSince(u.at) < 3600 { return }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("Bearer \(a.key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: device.body)
        guard let (_, resp) = try? await URLSession.shared.data(for: req), let code = (resp as? HTTPURLResponse)?.statusCode else { return }
        if (200..<300).contains(code) { deviceSent = (a.key, device) }
        else if code == 404 { deviceUnsupported = (asked, Date()) }
    }

    // MARK: The account, natively

    /// A server from before `GET /account` answered 404: Manage account opens the web view, and the
    /// native screen isn't tried again for a while.
    private var accountUnsupported: (server: Server, at: Date)?
    var nativeAccountUnavailable: Bool {
        accountUnsupported.map { $0.server == server && Date().timeIntervalSince($0.at) < 600 } ?? false
    }

    /// One call to the account API with the key. A 401 signs out, as everywhere.
    private func call(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> (Int, Data) {
        guard let a = account, let url = URL(string: a.baseUrl + path) else { throw AIProxyAPIError.signedOut }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = method
        req.setValue("Bearer \(a.key)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        let data: Data, resp: URLResponse
        do { (data, resp) = try await URLSession.shared.data(for: req) }
        catch { throw AIProxyAPIError.network(error.localizedDescription) }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401, account?.key == a.key { signOut() }
        return (code, data)
    }

    /// `GET {base_url}/account`. Throws `AIProxyAPIError`; `.unsupported` (an older server) means the web view.
    func loadAccount() async throws -> AIProxyAccountInfo {
        let asked = server
        let (code, data) = try await call("/account")
        do {
            let info = try AIProxyAPI.account(status: code, data: data)
            accountUnsupported = nil
            return info
        } catch AIProxyAPIError.unsupported {
            accountUnsupported = (asked, Date())
            throw AIProxyAPIError.unsupported
        }
    }

    /// `PATCH {base_url}/account {"limit": n}`: the daily limit in dollars. A 400 carries the message to show.
    func setLimit(_ dollars: Double) async throws -> AIProxyAccountInfo {
        let (code, data) = try await call("/account", method: "PATCH", body: ["limit": dollars])
        let info = try AIProxyAPI.account(status: code, data: data)
        await refreshStatus()   // the spend meter in Settings shows the limit too
        return info
    }

    /// `GET {base_url}/account/charges`: the billing history, newest first; `before` gets an older page.
    func loadCharges(before: String? = nil) async throws -> AIProxyChargePage {
        let (code, data) = try await call(AIProxyAPI.chargesPath(before: before))
        return try AIProxyAPI.charges(status: code, data: data)
    }

    /// The account dashboard, signed in with the key in a header (never in the URL).
    func manageRequest() -> URLRequest? {
        guard let a = account, let url = URL(string: "\(host)/manage") else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(a.key)", forHTTPHeaderField: "Authorization")
        return req
    }

    /// "$0.12 of $20 today"
    var spendLabel: String? {
        guard let s = status else { return nil }
        let today = Usage.dollars(s.usage_today ?? 0)
        return s.limit.map { "\(today) of \(Usage.dollars($0)) limit" } ?? today
    }

    /// A line for billing that needs attention.
    var billingNote: String? {
        switch status?.billing_status {
        case "none": "No card yet: add one in Manage account."
        case "past_due": "A payment failed: update your card in Manage account."
        default: nil
        }
    }
}
