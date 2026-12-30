import Foundation
import Observation

/// App-wide model settings. Per-project provider/model live in `.traceworks/settings.json`; the API
/// keys are in the Keychain. Providers: "aiproxy" (Traces AI: Intelligram, `AIProxy`, which is the
/// OpenRouter provider on the proxy's base URL with its key), "openrouter", "anthropic" (Claude API) and
/// "openai-api" (OpenAI's own API; not "openai", which old projects used for a local provider), each of
/// the last three with the user's own key.
@Observable @MainActor
final class AppSettings {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    var anthropicModel: String { didSet { d.set(anthropicModel, forKey: "anthropicModel") } }
    var effort: String { didSet { d.set(effort, forKey: "effort") } }
    var anthropicKey: String { didSet { Keychain.set(anthropicKey, for: "anthropic") } }
    var openRouterModel: String { didSet { rememberOpenRouterModel() } }
    var openRouterKey: String { didSet { Keychain.set(openRouterKey, for: "openrouter") } }
    var openAIModel: String { didSet { d.set(openAIModel, forKey: "openAIModel") } }
    var openAIKey: String { didSet { Keychain.set(openAIKey, for: "openai"); openAIModels = []; openAIError = nil } }
    /// OpenAI's chat models for the saved key (no prices: its list has none).
    private(set) var openAIModels: [OpenRouter.Model] = []
    private(set) var openAIError: String?
    var aiProxyModel: String { didSet { d.set(aiProxyModel, forKey: "aiProxyModel") } }
    /// Whether Intelligram's model is one the user chose, rather than the default. Until they choose, it
    /// follows the server's recommended default (`AIProxy.recommended`).
    private var aiProxyModelPicked: Bool {
        get { d.bool(forKey: "aiProxyModelPicked") }
        set { d.set(newValue, forKey: "aiProxyModelPicked") }
    }
    /// The user's own choice of Intelligram model.
    func pickAIProxyModel(_ id: String) {
        aiProxyModelPicked = true
        aiProxyModel = id
    }
    /// The provider new boards start on (the home screen's agent): the one last picked in any board,
    /// Traces AI until then.
    var provider: String { didSet { d.set(provider, forKey: "provider") } }
    /// The last few OpenRouter models used, newest first (the agent header's quick menu).
    private(set) var recentOpenRouterModels: [String]
    /// The model that makes 3D models of parts from drawings (the agent's `generate_model`), as
    /// "provider:model" (a `WorkerModel.id`); empty: the model the agent itself runs on.
    var modelerModel: String { didSet { d.set(modelerModel, forKey: "modelerModel") } }
    /// Its settings, when one is picked and its provider is set up.
    var modelerConfig: ModelConfig? { modelerModel.isEmpty ? nil : modelConfig(worker: modelerModel) }
    var agentAPIEnabled: Bool { didSet { d.set(agentAPIEnabled, forKey: "agentAPIEnabled") } }
    /// Mac: look for new releases and install them on quit (`Updater`).
    var autoUpdate: Bool { didSet { d.set(autoUpdate, forKey: "autoUpdate") } }
    /// The manager: one chat across all boards, on its own (strongest) model, which delegates larger
    /// jobs to the other models. Off: each board has its own agent and chats.
    /// The manager is switched off for now: with this false it never runs and Settings doesn't show
    /// it (the saved choice is kept for when it comes back). Everything else of it stays in place.
    static let managerAvailable = false
    var managerEnabled: Bool { didSet { d.set(managerEnabled, forKey: "managerEnabled") } }
    var managerProvider: String { didSet { d.set(managerProvider, forKey: "managerProvider") } }
    /// The manager's model on each provider ("" on OpenRouter and Intelligram: the one picked there).
    var managerAnthropicModel: String { didSet { d.set(managerAnthropicModel, forKey: "managerAnthropicModel") } }
    var managerOpenRouterModel: String { didSet { d.set(managerOpenRouterModel, forKey: "managerOpenRouterModel") } }
    var managerAIProxyModel: String { didSet { d.set(managerAIProxyModel, forKey: "managerAIProxyModel") } }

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
        openAIModel = d.string(forKey: "openAIModel") ?? ""
        openAIKey = Keychain.get("openai") ?? ""
        recentOpenRouterModels = d.stringArray(forKey: "recentOpenRouterModels") ?? []
        // Until one is picked: Traces AI.
        let first = d.string(forKey: "provider") ?? "aiproxy"
        provider = first
        agentAPIEnabled = d.object(forKey: "agentAPIEnabled") as? Bool ?? true
        autoUpdate = d.object(forKey: "autoUpdate") as? Bool ?? true
        modelerModel = d.string(forKey: "modelerModel") ?? ""
        managerEnabled = Self.managerAvailable && (d.object(forKey: "managerEnabled") as? Bool ?? true)
        managerProvider = d.string(forKey: "managerProvider") ?? first
        managerAnthropicModel = d.string(forKey: "managerAnthropicModel") ?? "claude-fable-5-2"
        managerOpenRouterModel = d.string(forKey: "managerOpenRouterModel") ?? ""
        managerAIProxyModel = d.string(forKey: "managerAIProxyModel") ?? ""
    }

    private func rememberOpenRouterModel() {
        d.set(openRouterModel, forKey: "openRouterModel")
        guard !openRouterModel.isEmpty else { return }
        recentOpenRouterModels = Array(([openRouterModel] + recentOpenRouterModels.filter { $0 != openRouterModel }).prefix(5))
        d.set(recentOpenRouterModels, forKey: "recentOpenRouterModels")
    }

    /// Testing: launched with `-anthropicBase http://127.0.0.1:<port>`, Claude calls go to a stand-in
    /// server there (no key needed), so agent and manager turns can be scripted end to end.
    static let anthropicBase = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["anthropicBase"] as? String

    func hasKey(_ provider: String) -> Bool {
        if provider == "anthropic", Self.anthropicBase != nil { return true }
        if provider == "aiproxy" { return AIProxy.shared.signedIn }
        let key = provider == "openrouter" ? openRouterKey : provider == "openai-api" ? openAIKey : anthropicKey
        return !key.trimmingCharacters(in: .whitespaces).isEmpty
    }

    func loadOpenAIModels() async {
        let key = openAIKey.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, openAIModels.isEmpty else { return }
        do {
            let list = try await OpenRouter.openAIModels(key: key)
            guard key == openAIKey.trimmingCharacters(in: .whitespaces) else { return }
            openAIModels = list
            openAIError = nil
            if openAIModel.isEmpty { openAIModel = list.first?.id ?? "" }
        } catch {
            openAIError = "Couldn't load OpenAI's models: \(error.localizedDescription)"
        }
    }

    /// Intelligram's models: the proxy's list once signed in (else OpenRouter's, for choosing ahead),
    /// with the free echo model first on the Test server.
    var aiProxyModels: [OpenRouter.Model] {
        let list = proxyModels.isEmpty ? openRouterModels : proxyModels
        return AIProxy.shared.isTest ? [Self.echo] + list.filter { $0.id != AIProxy.echoModel } : list
    }

    static let echo = OpenRouter.Model(id: AIProxy.echoModel, name: "Traces AI: Echo (test, free)", acceptsImages: false, price: nil)

    func aiProxyInfo(_ id: String) -> OpenRouter.Model? { aiProxyModels.first { $0.id == id } }

    func loadAIProxyModels() async {
        await loadOpenRouterModels()
        let proxy = AIProxy.shared
        // The server's list is public: signed out, the same models and prices show, with no key.
        let base = proxy.baseURL
        if proxyModelsBase != base, let list = try? await OpenRouter.toolModels(base: base, key: proxy.account?.key) {
            proxyModels = list
            proxyModelsBase = base
        }
        await proxy.loadRecommended()
        let recommended = aiProxyRecommended.first
        if aiProxyModel.isEmpty || (aiProxyModel == AIProxy.echoModel && !proxy.isTest) {
            aiProxyModelPicked = false
            aiProxyModel = recommended ?? (openRouterModel.isEmpty ? OpenRouter.suggested(aiProxyModels).first ?? "" : openRouterModel)
        } else if !aiProxyModelPicked, let recommended, recommended != aiProxyModel {
            aiProxyModel = recommended
        }
    }

    /// The server's recommended models that it lists, in the admin's order.
    var aiProxyRecommended: [String] {
        let list = aiProxyModels
        return AIProxy.shared.recommended.filter { id in list.contains { $0.id == id } }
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
        case "openai-api": openAIModel
        default: anthropicModel
        }
    }

    func openRouterInfo(_ id: String) -> OpenRouter.Model? { openRouterModels.first { $0.id == id } ?? proxyModels.first { $0.id == id } }

    /// "claude-sonnet-5.5" for "anthropic/claude-sonnet-5.5" until the list has loaded.
    func openRouterName(_ id: String) -> String {
        openRouterInfo(id)?.shortName ?? id.split(separator: "/").last.map(String.init) ?? id
    }

    /// The model that writes the summary when a long chat is compacted, by provider ("" or none: the chat's own).
    private(set) var compactModels: [String: String] = (UserDefaults.standard.dictionary(forKey: "compactModels") as? [String: String]) ?? [:]
    func compactModel(provider: String) -> String { compactModels[provider] ?? "" }
    func setCompactModel(_ id: String, provider: String) {
        compactModels[provider] = id.isEmpty ? nil : id
        d.set(compactModels, forKey: "compactModels")
    }
    /// What Settings calls it: the model's name, or that it is the chat's own.
    func compactLabel(provider: String) -> String {
        let id = compactModel(provider: provider)
        if id.isEmpty { return "Same as the chat" }
        switch provider {
        case "openrouter", "aiproxy": return openRouterName(id)
        case "anthropic": return Price.claudeModels.first { $0.id == id }?.name ?? id
        default: return id
        }
    }

    /// The manager's model on `provider`.
    func managerModel(provider: String) -> String {
        switch provider {
        case "openrouter": managerOpenRouterModel.isEmpty ? openRouterModel : managerOpenRouterModel
        case "aiproxy": managerAIProxyModel.isEmpty ? aiProxyModel : managerAIProxyModel
        default: managerAnthropicModel
        }
    }

    func setManagerModel(_ id: String, provider: String) {
        switch provider {
        case "openrouter": managerOpenRouterModel = id
        case "aiproxy": managerAIProxyModel = id
        default: managerAnthropicModel = id
        }
    }

    var managerConfig: ModelConfig { modelConfig(provider: managerProvider, model: managerModel(provider: managerProvider)) }

    /// A model the manager can hand a task to.
    struct WorkerModel {
        /// "provider:model", as `modelConfig(worker:)` takes it.
        let id: String
        let name: String
        let price: Price?
        let vision: Bool
    }

    /// The models set up for use, a few per provider: what the manager's `list_models` shows.
    var workerModels: [WorkerModel] {
        var out: [WorkerModel] = []
        if hasKey("anthropic") {
            out += Price.claudeModels.map { WorkerModel(id: "anthropic:\($0.id)", name: $0.name, price: Price.claude($0.id), vision: true) }
        }
        func some(_ ids: [String]) -> [String] {
            var seen: [String] = []
            for id in ids where !id.isEmpty && !seen.contains(id) { seen.append(id) }
            return Array(seen.prefix(6))
        }
        if hasKey("aiproxy") {
            let ids = some([aiProxyModel] + aiProxyRecommended + OpenRouter.suggested(aiProxyModels) + recentOpenRouterModels.filter { id in aiProxyModels.contains { $0.id == id } })
            out += ids.map { WorkerModel(id: "aiproxy:\($0)", name: "\(openRouterName($0)) (Traces AI)", price: aiProxyInfo($0)?.price, vision: aiProxyInfo($0)?.acceptsImages ?? true) }
        }
        if hasKey("openrouter") {
            let ids = some([openRouterModel] + recentOpenRouterModels + OpenRouter.suggested(openRouterModels))
            out += ids.map { WorkerModel(id: "openrouter:\($0)", name: "\(openRouterName($0)) (OpenRouter)", price: openRouterInfo($0)?.price, vision: openRouterInfo($0)?.acceptsImages ?? true) }
        }
        return out
    }

    /// The settings for a `WorkerModel.id`, if its provider is set up.
    func modelConfig(worker id: String) -> ModelConfig? {
        guard let colon = id.firstIndex(of: ":") else { return nil }
        let provider = String(id[..<colon]), model = String(id[id.index(after: colon)...])
        guard ["anthropic", "openrouter", "aiproxy"].contains(provider), !model.isEmpty, hasKey(provider) else { return nil }
        return modelConfig(provider: provider, model: model)
    }

    /// `model`: another model than the one picked for the provider (the manager's, a worker's).
    func modelConfig(provider: String, model: String? = nil) -> ModelConfig {
        if provider == "aiproxy" {
            // The OpenRouter provider on the proxy's base URL with the proxy key.
            let proxy = AIProxy.shared
            let model = model ?? aiProxyModel
            // Its calls are background requests: the server finishes them while the app is away.
            return ModelConfig(provider: "openrouter", baseUrl: proxy.baseURL, model: model, apiKey: proxy.account?.key ?? "",
                               vision: aiProxyInfo(model)?.acceptsImages ?? true, effort: "", background: true,
                               compactModel: compactModel(provider: provider), contextWindow: UInt32(clamping: aiProxyInfo(model)?.contextLength ?? 0))
        }
        if provider == "openrouter" {
            // Unknown image support counts as yes, as before the list loads.
            let model = model ?? openRouterModel
            return ModelConfig(provider: "openrouter", baseUrl: OpenRouter.base, model: model, apiKey: openRouterKey,
                               vision: openRouterInfo(model)?.acceptsImages ?? true, effort: "", background: false,
                               compactModel: compactModel(provider: provider), contextWindow: UInt32(clamping: openRouterInfo(model)?.contextLength ?? 0))
        }
        if provider == "openai-api" {
            // The same Chat Completions form on OpenAI's own server (the core sends it without OpenRouter's extras).
            return ModelConfig(provider: "openai-api", baseUrl: OpenRouter.openAIBase, model: model ?? openAIModel, apiKey: openAIKey,
                               vision: true, effort: "", background: false, compactModel: compactModel(provider: provider))
        }
        if let base = Self.anthropicBase {
            return ModelConfig(provider: "anthropic", baseUrl: base, model: model ?? anthropicModel, apiKey: anthropicKey.isEmpty ? "local" : anthropicKey, vision: true, effort: effort, background: false,
                               compactModel: compactModel(provider: "anthropic"))
        }
        return ModelConfig(provider: "anthropic", baseUrl: "https://api.anthropic.com", model: model ?? anthropicModel, apiKey: anthropicKey, vision: true, effort: effort, background: false,
                           compactModel: compactModel(provider: "anthropic"))
    }

    func label(provider: String, model: String? = nil) -> String {
        if provider == "openrouter" {
            let model = model ?? openRouterModel
            return model.isEmpty ? "OpenRouter" : openRouterName(model)
        }
        if provider == "aiproxy" {
            let model = model ?? aiProxyModel
            if model == AIProxy.echoModel { return "Echo" }
            return model.isEmpty ? "Traces AI" : openRouterName(model)
        }
        if provider == "openai-api" {
            let model = model ?? openAIModel
            return model.isEmpty ? "OpenAI" : model
        }
        return Price.claudeName(model ?? anthropicModel).replacingOccurrences(of: "Claude ", with: "")
    }
}
