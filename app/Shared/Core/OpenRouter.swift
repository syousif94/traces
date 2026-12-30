import Foundation

/// OpenRouter's model list (the agent loop itself runs in the Rust core). Only models that can call
/// tools are kept: the agent needs tools to edit the board.
enum OpenRouter {
    static let base = "https://openrouter.ai/api/v1"

    struct Model: Identifiable, Hashable {
        let id: String
        let name: String
        let acceptsImages: Bool
        let price: Price?
        /// How many tokens the model takes in, when the list says (auto-compaction's threshold).
        var contextLength: Int? = nil

        /// "Claude Sonnet 5.5" rather than "Anthropic: Claude Sonnet 5.5".
        var shortName: String { name.split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? name }
    }

    private struct Listed: Decodable {
        let id: String
        let name: String
        let context_length: Int?
        let supported_parameters: [String]?
        let architecture: Architecture?
        let pricing: Pricing?
        struct Architecture: Decodable { let input_modalities: [String]? }
        /// Dollars per token, as decimal strings.
        struct Pricing: Decodable {
            let prompt: String?
            let completion: String?
            let input_cache_read: String?
            let input_cache_write: String?
        }

        /// Per million tokens. Negative prices mean "varies" (OpenRouter's auto router): unknown.
        var price: Price? {
            func m(_ s: String?) -> Double? { s.flatMap(Double.init).map { $0 * 1_000_000 } }
            guard let i = m(pricing?.prompt), let o = m(pricing?.completion), i >= 0, o >= 0 else { return nil }
            return Price(input: i, output: o, cacheRead: m(pricing?.input_cache_read) ?? i, cacheWrite: m(pricing?.input_cache_write) ?? i)
        }
    }

    struct APIError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Every model OpenRouter (or an OpenRouter-compatible server such as Intelligram, with its key) lists
    /// that can call tools, by name.
    static func toolModels(base: String = base, key: String? = nil) async throws -> [Model] {
        struct List: Decodable { let data: [Listed] }
        var req = URLRequest(url: URL(string: "\(base)/models")!)
        if let key { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw APIError(message: "OpenRouter \(http.statusCode): \(String(data: data, encoding: .utf8) ?? "")")
        }
        return try JSONDecoder().decode(List.self, from: data).data
            .filter { $0.supported_parameters?.contains("tools") ?? false }
            .map { Model(id: $0.id, name: $0.name, acceptsImages: $0.architecture?.input_modalities?.contains("image") ?? false, price: $0.price, contextLength: $0.context_length) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// What is left to spend on a key, in dollars: the account's credits less what it has used, or
    /// (a key with a limit of its own, or one that can't read the account's credits) the key's limit
    /// less its use. Nil for a key that works and has no limit to show. Throws when the key is refused.
    static func balance(key: String) async throws -> Double? {
        func get(_ path: String) async throws -> (Int, [String: Any]) {
            var req = URLRequest(url: URL(string: "\(base)/\(path)")!)
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            let (data, resp) = try await URLSession.shared.data(for: req)
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, obj?["data"] as? [String: Any] ?? [:])
        }
        func number(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        let (status, info) = try await get("key")
        guard (200..<300).contains(status) else {
            throw APIError(message: status == 401 ? "OpenRouter doesn't know this key." : "OpenRouter \(status)")
        }
        let ofKey = number(info["limit_remaining"])
        let (ok, credits) = (try? await get("credits")) ?? (0, [:])
        if (200..<300).contains(ok), let bought = number(credits["total_credits"]), let used = number(credits["total_usage"]) {
            return min(bought - used, ofKey ?? .infinity)
        }
        return ofKey
    }

    static let openAIBase = "https://api.openai.com/v1"

    /// OpenAI's chat models that can call tools, newest names first (its list has no names, prices or abilities).
    static func openAIModels(key: String) async throws -> [Model] {
        struct List: Decodable { struct M: Decodable { let id: String }; let data: [M] }
        var req = URLRequest(url: URL(string: "\(openAIBase)/models")!)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            throw APIError(message: "OpenAI \(http.statusCode): \((obj?["error"] as? [String: Any])?["message"] as? String ?? "")")
        }
        let other = ["audio", "realtime", "tts", "transcribe", "image", "embedding", "instruct", "search", "moderation", "codex"]
        return try JSONDecoder().decode(List.self, from: data).data.map(\.id)
            .filter { id in (id.hasPrefix("gpt-") || id.range(of: "^o[0-9]", options: .regularExpression) != nil) && !other.contains { id.contains($0) } }
            .sorted(by: >)
            .map { Model(id: $0, name: $0, acceptsImages: true, price: nil) }
    }

    /// The newest of a few well-known tool models, for the quick menu.
    static func suggested(_ models: [Model]) -> [String] {
        var out: [String] = []
        for prefix in ["anthropic/claude-sonnet", "anthropic/claude-opus", "openai/gpt-5", "google/gemini-3"] {
            if let m = models.map(\.id).filter({ $0.hasPrefix(prefix) && !$0.contains(":") }).sorted(by: >).first, !out.contains(m) { out.append(m) }
        }
        return out
    }
}
