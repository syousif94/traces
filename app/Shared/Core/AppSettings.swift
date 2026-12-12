import Foundation
import Observation

/// App-wide model settings. Per-project provider/model live in `.traceworks/settings.json`; the API
/// keys are in the Keychain. Providers: "anthropic" (Claude API), "openrouter" (your own key) and
/// "aiproxy" (AI Proxy, `AIProxy`: the OpenRouter provider on the proxy's base URL with its key).
@Observable @MainActor
final class AppSettings {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    var anthropicModel: String { didSet { d.set(anthropicModel, forKey: "anthropicModel") } }
    var effort: String { didSet { d.set(effort, forKey: "effort") } }
    var anthropicKey: String { didSet { Keychain.set(anthropicKey, for: "anthropic") } }
    var openRouterModel: String { didSet { rememberOpenRouterModel() } }
    var openRouterKey: String { didSet { Keychain.set(openRouterKey, for: "openrouter") } }
    var aiProxyModel: String { didSet { d.set(aiProxyModel, forKey: "aiProxyModel") } }
    /// The provider new boards start on (the home screen's agent): the one last picked in any board.
    var provider: String { didSet { d.set(provider, forKey: "provider") } }
    /// The last few OpenRouter models used, newest first (the agent header's quick menu).
    private(set) var recentOpenRouterModels: [String]
    var agentAPIEnabled: Bool { didSet { d.set(agentAPIEnabled, forKey: "agentAPIEnabled") } }

    /// OpenRouter's tool-calling models, loaded once for names, prices and image support.
    private(set) var openRouterModels: [OpenRouter.Model] = []
    private(set) var openRouterError: String?
    private var loadingOpenRouter = false
    /// The proxy's own list (`{base_url}/models`, prices with its markup) for the signed-in server.
    private var proxyModels: [OpenRouter.Model] = []
    private var proxyModelsBase = ""

    private init() {
        anthropicModel = d.string(forKey: "anthropicModel") ?? "claude-opus-5-5"
        effort = d.string(forKey: "effort") ?? "high"
        anthropicKey = Keychain.get("anthropic") ?? ""
        openRouterModel = d.string(forKey: "openRouterModel") ?? ""
        openRouterKey = Keychain.get("openrouter") ?? ""
        aiProxyModel = d.string(forKey: "aiProxyModel") ?? ""
        recentOpenRouterModels = d.stringArray(forKey: "recentOpenRouterModels") ?? []
        // Before this was remembered: OpenRouter if that's the only key there is.
        let ak = Keychain.get("anthropic") ?? "", ok = Keychain.get("openrouter") ?? ""
        provider = d.string(forKey: "provider") ?? (ak.isEmpty && !ok.isEmpty ? "openrouter" : "anthropic")
        agentAPIEnabled = d.object(forKey: "agentAPIEnabled") as? Bool ?? true
    }

    private func rememberOpenRouterModel() {
        d.set(openRouterModel, forKey: "openRouterModel")
        guard !openRouterModel.isEmpty else { return }
        recentOpenRouterModels = Array(([openRouterModel] + recentOpenRouterModels.filter { $0 != openRouterModel }).prefix(5))
        d.set(recentOpenRouterModels, forKey: "recentOpenRouterModels")
    }

    func hasKey(_ provider: String) -> Bool {
        if provider == "aiproxy" { return AIProxy.shared.signedIn }
        return !(provider == "openrouter" ? openRouterKey : anthropicKey).trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// AI Proxy's models: the proxy's list once signed in (else OpenRouter's, for choosing ahead),
    /// with the free echo model first on the Test server.
    var aiProxyModels: [OpenRouter.Model] {
        let list = proxyModels.isEmpty ? openRouterModels : proxyModels
        return AIProxy.shared.isTest ? [Self.echo] + list.filter { $0.id != AIProxy.echoModel } : list
    }

    static let echo = OpenRouter.Model(id: AIProxy.echoModel, name: "AI Proxy: Echo (test, free)", acceptsImages: false, price: nil)

    func aiProxyInfo(_ id: String) -> OpenRouter.Model? { aiProxyModels.first { $0.id == id } }

    func loadAIProxyModels() async {
        await loadOpenRouterModels()
        let proxy = AIProxy.shared
        if let a = proxy.account, proxyModelsBase != a.baseUrl,
           let list = try? await OpenRouter.toolModels(base: a.baseUrl, key: a.key) {
            proxyModels = list
            proxyModelsBase = a.baseUrl
        }
        if aiProxyModel.isEmpty || (aiProxyModel == AIProxy.echoModel && !proxy.isTest) {
            aiProxyModel = openRouterModel.isEmpty ? OpenRouter.suggested(aiProxyModels).first ?? "" : openRouterModel
        }
    }

    /// Switching Live / Test: the other server's list, and no echo model on Live.
    func aiProxyServerChanged() {
        proxyModels = []
        proxyModelsBase = ""
        if aiProxyModel == AIProxy.echoModel && !AIProxy.shared.isTest { aiProxyModel = openRouterModel }
        Task { await loadAIProxyModels() }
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
    func model(provider: String) -> String {
        switch provider {
        case "openrouter": openRouterModel
        case "aiproxy": aiProxyModel
        default: anthropicModel
        }
    }

    func openRouterInfo(_ id: String) -> OpenRouter.Model? { openRouterModels.first { $0.id == id } ?? proxyModels.first { $0.id == id } }

    /// "claude-sonnet-5.5" for "anthropic/claude-sonnet-5.5" until the list has loaded.
    func openRouterName(_ id: String) -> String {
        openRouterInfo(id)?.shortName ?? id.split(separator: "/").last.map(String.init) ?? id
    }

    func modelConfig(provider: String) -> ModelConfig {
        if provider == "aiproxy" {
            // The OpenRouter provider on the proxy's base URL with the proxy key.
            let proxy = AIProxy.shared
            return ModelConfig(provider: "openrouter", baseUrl: proxy.baseURL, model: aiProxyModel, apiKey: proxy.account?.key ?? "",
                               vision: aiProxyInfo(aiProxyModel)?.acceptsImages ?? true, effort: "")
        }
        if provider == "openrouter" {
            // Unknown image support counts as yes, as before the list loads.
            return ModelConfig(provider: "openrouter", baseUrl: OpenRouter.base, model: openRouterModel, apiKey: openRouterKey,
                               vision: openRouterInfo(openRouterModel)?.acceptsImages ?? true, effort: "")
        }
        return ModelConfig(provider: "anthropic", baseUrl: "https://api.anthropic.com", model: anthropicModel, apiKey: anthropicKey, vision: true, effort: effort)
    }

    func label(provider: String) -> String {
        if provider == "openrouter" { return openRouterModel.isEmpty ? "OpenRouter" : openRouterName(openRouterModel) }
        if provider == "aiproxy" {
            if aiProxyModel == AIProxy.echoModel { return "Echo" }
            return aiProxyModel.isEmpty ? "AI Proxy" : openRouterName(aiProxyModel)
        }
        return Price.claudeName(anthropicModel).replacingOccurrences(of: "Claude ", with: "")
    }
}
