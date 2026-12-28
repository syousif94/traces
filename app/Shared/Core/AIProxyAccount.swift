import Foundation

// Intelligram's account API (contract: intelligram/docs/APP_INTEGRATION.md, "The key's device" and
// "Native account screen"): what the server sends, and how its answers are read. Foundation only, so
// `scripts/test-aiproxy-account.sh` can build this file on its own with its tests (app/Tests/AIProxyAccount).
// The calls themselves are in `AIProxy.swift`, the screen in `Views/AIProxyAccountView.swift`.

/// The device a key lives on: `device` in `GET /key` and in the keys of `GET /account`, and the body of
/// `POST /key/device`. Every field is optional text of up to 64 characters.
struct AIProxyDevice: Codable, Equatable, Sendable {
    var name: String?
    var model: String?
    var platform: String?
    var os: String?

    static let fieldLimit = 64

    /// As the server keeps it: trimmed, cut to 64 characters, nothing for an empty field.
    var normalized: AIProxyDevice {
        func tidy(_ s: String?) -> String? {
            guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
            return String(t.prefix(Self.fieldLimit))
        }
        return AIProxyDevice(name: tidy(name), model: tidy(model), platform: tidy(platform), os: tidy(os))
    }

    var isEmpty: Bool { let n = normalized; return n.name == nil && n.model == nil && n.platform == nil && n.os == nil }

    /// Whether this device has to be sent: the server has none for the key, or a different one (a key
    /// from an older build, a renamed device, a system update). Nothing to send when nothing is known.
    static func needsReport(server: AIProxyDevice?, current: AIProxyDevice) -> Bool {
        !current.isEmpty && server?.normalized != current.normalized
    }

    /// "Mac16,10 · macOS 27.0"
    var detail: String? {
        let n = normalized
        let parts = [n.model, n.os].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The body of `POST /key/device`: only the fields there are.
    var body: [String: String] {
        let n = normalized
        var o: [String: String] = [:]
        if let v = n.name { o["name"] = v }
        if let v = n.model { o["model"] = v }
        if let v = n.platform { o["platform"] = v }
        if let v = n.os { o["os"] = v }
        return o
    }
}

/// `GET {base_url}/account` (and the answer to `PATCH /account`). Dollars; times in milliseconds since 1970.
struct AIProxyAccountInfo: Decodable, Equatable, Sendable {
    let email: String?
    let test_mode: Bool?
    let billing_status: String?
    let is_free_tier: Bool?
    let card: String?
    let limit: Double?
    let limit_min: Double?
    let limit_max: Double?
    let limit_remaining: Double?
    let usage_today: Double?
    /// Not charged yet.
    let usage: Double?
    let usage_30d: Double?
    /// The last 30 days.
    let usage_by_app: [AppUsage]?
    /// The billing rules in sentences, shown as footnotes.
    let terms: [String]?
    /// The connected apps, newest first.
    let keys: [Key]?

    struct AppUsage: Decodable, Equatable, Sendable {
        let app: String?
        let name: String?
        let requests: Int?
        let usage: Double?
        var title: String { name ?? app ?? "App" }
    }

    struct Key: Decodable, Equatable, Sendable, Identifiable {
        let id: String
        let app: String?
        let name: String?
        /// This app's own key.
        let current: Bool?
        let created_at: Double?
        let last_used_at: Double?
        let device: AIProxyDevice?
        var title: String { name ?? app ?? "App" }
    }

    enum Billing: Equatable, Sendable {
        case free, active, noCard, pastDue, other(String)

        var label: String {
            switch self {
            case .free: "Free (admin)"
            case .active: "Active"
            case .noCard: "No card"
            case .pastDue: "Payment failed"
            case .other(let s): s.replacingOccurrences(of: "_", with: " ").capitalized
            }
        }

        /// What to do about it, when something is wrong.
        var note: String? {
            switch self {
            case .noCard: "Add a card to use Traces AI."
            case .pastDue: "A payment failed. The account is paused until the card is fixed."
            default: nil
            }
        }
    }

    /// Admin accounts are never charged, whatever the card says.
    var billing: Billing {
        if is_free_tier == true { return .free }
        switch billing_status {
        case "active": return .active
        case "none", nil: return .noCard
        case "past_due": return .pastDue
        case let s?: return .other(s)
        }
    }

    /// The daily limit can be set to this, or why not.
    func limitProblem(_ value: Double?) -> String? {
        guard let value, value.isFinite else { return "Enter an amount in dollars." }
        let lo = limit_min ?? 0, hi = limit_max ?? .infinity
        guard value >= lo, value <= hi else {
            return hi.isFinite ? "Between \(AIProxyMoney.whole(lo)) and \(AIProxyMoney.whole(hi)) a day."
                               : "At least \(AIProxyMoney.whole(lo)) a day."
        }
        return nil
    }
}

/// One row of `GET {base_url}/account/charges`. `total` = `usage` + `service_fee` + `processing_fee`.
struct AIProxyCharge: Decodable, Equatable, Sendable, Identifiable {
    let id: String
    let created_at: Double?
    /// `paid`, `processing`, `open` or `failed`.
    let status: String?
    let requests: Int?
    let period_start: Double?
    let period_end: Double?
    let usage: Double?
    let service_fee: Double?
    let processing_fee: Double?
    let total: Double?

    var statusLabel: String {
        switch status {
        case "paid": "Paid"
        case "processing": "Processing"
        case "open": "Open"
        case "failed": "Failed"
        case let s?: s.replacingOccurrences(of: "_", with: " ").capitalized
        case nil: ""
        }
    }

    var date: Date? { AIProxyMoney.date(created_at) }
}

/// `GET {base_url}/account/charges`: newest first; `before` = the last one's `created_at` gets the next page.
struct AIProxyChargePage: Decodable, Equatable, Sendable {
    let data: [AIProxyCharge]
    let has_more: Bool?

    /// The `before` for the page after these, while there is one.
    static func cursor(after charges: [AIProxyCharge], hasMore: Bool) -> String? {
        guard hasMore, let last = charges.last?.created_at, last.isFinite else { return nil }
        return String(Int64(last))
    }
}

enum AIProxyMoney {
    /// "$14.69"; small amounts keep their fractions of a cent ("$0.0012"), nothing is "$0.00".
    static func string(_ v: Double?) -> String {
        let v = v ?? 0
        return v > 0 && v < 0.01 ? String(format: "$%.4f", v) : String(format: "$%.2f", v)
    }

    /// "$20" for a round amount (limits), else as `string`.
    static func whole(_ v: Double) -> String {
        v == v.rounded() ? String(format: "$%.0f", v) : string(v)
    }

    /// A limit as typed: "25", "$25", "25.50" (a comma also counts as the decimal mark).
    static func parse(_ text: String) -> Double? {
        let t = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "$", with: "").replacingOccurrences(of: ",", with: ".")
        guard !t.isEmpty, let v = Double(t), v.isFinite else { return nil }
        return v
    }

    /// The text for a limit's field: "20", "12.5".
    static func field(_ v: Double) -> String {
        v == v.rounded() ? String(format: "%.0f", v) : String(format: "%.2f", v)
    }

    static func date(_ ms: Double?) -> Date? {
        guard let ms, ms > 0 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }
}

/// What a call to the account API came to, other than an answer.
enum AIProxyAPIError: Error, Equatable, Sendable {
    /// 401: the key was revoked.
    case signedOut
    /// 404: a server from before these endpoints. The account is managed on the web, the device isn't sent.
    case unsupported
    /// Any other refusal, with the server's message to show (400 `invalid_limit` for a limit out of range).
    case server(status: Int, message: String)
    case unreadable
    case network(String)

    var message: String {
        switch self {
        case .signedOut: "You're signed out of Traces AI."
        case .unsupported: "This isn't available on the server yet."
        case .server(_, let m): m
        case .unreadable: "Traces AI sent an answer Traces couldn't read."
        case .network(let m): m
        }
    }
}

enum AIProxyAPI {
    /// `{"error": {"message": …}}`
    static func message(_ data: Data) -> String? {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
            .flatMap { $0["error"] as? [String: Any] }?["message"] as? String
    }

    /// Nil for a 2xx; else what the status means.
    static func failure(status: Int, data: Data) -> AIProxyAPIError? {
        switch status {
        case 200..<300: nil
        case 401: .signedOut
        case 404: .unsupported
        default: .server(status: status, message: message(data) ?? "Traces AI answered \(status)")
        }
    }

    private struct Wrap<T: Decodable>: Decodable { let data: T }

    /// `GET /account`, `PATCH /account`.
    static func account(status: Int, data: Data) throws -> AIProxyAccountInfo {
        if let e = failure(status: status, data: data) { throw e }
        guard let w = try? JSONDecoder().decode(Wrap<AIProxyAccountInfo>.self, from: data) else { throw AIProxyAPIError.unreadable }
        return w.data
    }

    /// `GET /account/charges`.
    static func charges(status: Int, data: Data) throws -> AIProxyChargePage {
        if let e = failure(status: status, data: data) { throw e }
        guard let p = try? JSONDecoder().decode(AIProxyChargePage.self, from: data) else { throw AIProxyAPIError.unreadable }
        return p
    }

    /// The path of a charges page.
    static func chargesPath(before: String?, limit: Int? = nil) -> String {
        var q: [String] = []
        if let limit { q.append("limit=\(limit)") }
        if let before { q.append("before=\(before)") }
        return "/account/charges" + (q.isEmpty ? "" : "?" + q.joined(separator: "&"))
    }
}
