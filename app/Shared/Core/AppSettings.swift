import Foundation
import Observation

/// App-wide model settings. Per-project provider/model live in `.traceworks/settings.json`; the API
/// keys are in the Keychain. Providers: "anthropic" (Claude API) and "openrouter".
@Observable @MainActor
final class AppSettings {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    var anthropicModel: String { didSet { d.set(anthropicModel, forKey: "anthropicModel") } }
    var effort: String { didSet { d.set(effort, forKey: "effort") } }
    var anthropicKey: String { didSet { Keychain.set(anthropicKey, for: "anthropic") } }
    var openRouterModel: String { didSet { rememberOpenRouterModel() } }
    var openRouterKey: String { didSet { Keychain.set(openRouterKey, for: "openrouter") } }
    /// The provider new boards start on (the home screen's agent): the one last picked in any board.
    var provider: String { didSet { d.set(provider, forKey: "provider") } }
    /// The last few OpenRouter models used, newest first (the agent header's quick menu).
    private(set) var recentOpenRouterModels: [String]
    var mcpEnabled: Bool { didSet { d.set(mcpEnabled, forKey: "mcpEnabled") } }
    /// DigiKey Product Information API (v4) credentials, for parts search.
    var digikeyClientId: String { didSet { Keychain.set(digikeyClientId, for: "digikeyClientId") } }
    var digikeyClientSecret: String { didSet { Keychain.set(digikeyClientSecret, for: "digikeyClientSecret") } }

    /// OpenRouter's tool-calling models, loaded once for names, prices and image support.
    private(set) var openRouterModels: [OpenRouter.Model] = []
    private(set) var openRouterError: String?
    private var loadingOpenRouter = false

    private init() {
        anthropicModel = d.string(forKey: "anthropicModel") ?? "claude-opus-5-5"
        effort = d.string(forKey: "effort") ?? "high"
        anthropicKey = Keychain.get("anthropic") ?? ""
        openRouterModel = d.string(forKey: "openRouterModel") ?? ""
        openRouterKey = Keychain.get("openrouter") ?? ""
        recentOpenRouterModels = d.stringArray(forKey: "recentOpenRouterModels") ?? []
        // Before this was remembered: OpenRouter if that's the only key there is.
        let ak = Keychain.get("anthropic") ?? "", ok = Keychain.get("openrouter") ?? ""
        provider = d.string(forKey: "provider") ?? (ak.isEmpty && !ok.isEmpty ? "openrouter" : "anthropic")
        mcpEnabled = d.object(forKey: "mcpEnabled") as? Bool ?? true
        digikeyClientId = Keychain.get("digikeyClientId") ?? ""
        digikeyClientSecret = Keychain.get("digikeyClientSecret") ?? ""
    }

    private func rememberOpenRouterModel() {
        d.set(openRouterModel, forKey: "openRouterModel")
        guard !openRouterModel.isEmpty else { return }
        recentOpenRouterModels = Array(([openRouterModel] + recentOpenRouterModels.filter { $0 != openRouterModel }).prefix(5))
        d.set(recentOpenRouterModels, forKey: "recentOpenRouterModels")
    }

    func hasKey(_ provider: String) -> Bool {
        !(provider == "openrouter" ? openRouterKey : anthropicKey).trimmingCharacters(in: .whitespaces).isEmpty
    }

    func loadOpenRouterModels(force: Bool = false) async {
        guard force || openRouterModels.isEmpty, !loadingOpenRouter else { return }
        loadingOpenRouter = true
        defer { loadingOpenRouter = false }
        do {
            openRouterModels = try await OpenRouter.toolModels()
            openRouterError = nil
            if openRouterModel.isEmpty || !openRouterModels.contains(where: { $0.id == openRouterModel }) {
                openRouterModel = OpenRouter.suggested(openRouterModels).first ?? openRouterModels.first?.id ?? ""
            }
        } catch {
            openRouterError = "Couldn't load OpenRouter's models: \(error.localizedDescription)"
        }
    }

    /// The model a project on `provider` should record in its settings.
    func model(provider: String) -> String { provider == "openrouter" ? openRouterModel : anthropicModel }

    func openRouterInfo(_ id: String) -> OpenRouter.Model? { openRouterModels.first { $0.id == id } }

    /// "claude-sonnet-5.5" for "anthropic/claude-sonnet-5.5" until the list has loaded.
    func openRouterName(_ id: String) -> String {
        openRouterInfo(id)?.shortName ?? id.split(separator: "/").last.map(String.init) ?? id
    }

    func modelConfig(provider: String) -> ModelConfig {
        if provider == "openrouter" {
            // Unknown image support counts as yes, as before the list loads.
            return ModelConfig(provider: "openrouter", baseUrl: OpenRouter.base, model: openRouterModel, apiKey: openRouterKey,
                               vision: openRouterInfo(openRouterModel)?.acceptsImages ?? true, effort: "")
        }
        return ModelConfig(provider: "anthropic", baseUrl: "https://api.anthropic.com", model: anthropicModel, apiKey: anthropicKey, vision: true, effort: effort)
    }

    func label(provider: String) -> String {
        if provider == "openrouter" { return openRouterModel.isEmpty ? "OpenRouter" : openRouterName(openRouterModel) }
        return Price.claudeName(anthropicModel).replacingOccurrences(of: "Claude ", with: "")
    }
}
