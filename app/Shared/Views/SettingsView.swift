import SwiftUI
import AuthenticationServices

/// Settings: a sheet on iPhone and iPad, its own window on the Mac (`TracesApp`'s `Settings` scene).
struct SettingsView: View {
    @Bindable var settings = AppSettings.shared
    @Bindable var proxy = AIProxy.shared
    var doc: DocumentModel?
    @State private var networkTools = true
    @State private var pickingModel: ProviderRef?
    @State private var configuring: ProviderRef?
    @State private var pickedSignedOut = false
    @State private var signingIn = false
    @State private var signInError: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.webAuthenticationSession) private var webAuth

    @State private var choosingLibrary = false
    @State private var library: URL? = { () -> URL? in
        #if os(macOS)
        nil
        #else
        ProjectStore.chosenLibrary
        #endif
    }()
    @State private var libraryError: String?

    init(doc: DocumentModel?) { self.doc = doc }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ProviderStack(providers: Self.providers, active: activeProvider, tint: (Theme.accent, Color(hex: 0x1C7C8C)),
                                  model: modelName, prompt: prompt, use: use,
                                  // Traces AI lists its models before anyone signs in.
                                  pickModel: { id in if hasKey(id) || id == "aiproxy" { pickingModel = ProviderRef(id: id) } else { configuring = ProviderRef(id: id) } },
                                  settings: { id in configuring = ProviderRef(id: id) },
                                  // Signed out, Traces AI's card has Sign In where the gear is: straight to the browser.
                                  needsSignIn: { id in id == "aiproxy" && proxy.account == nil },
                                  signIn: { _ in signIn() }, signingIn: signingIn)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                } header: { Text("Agent") } footer: {
                    Text("The agent runs on the one with the blue ring: tap a card to use it. Each keeps its own model and key.")
                }
                if let e = signInError {
                    Section { Label("Couldn't sign in: \(e)", systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.red) }
                }
                modelerSection
                if AppSettings.managerAvailable { managerSection }
                if let doc {
                    Section {
                        Toggle("Network tools (parts and registry search)", isOn: $networkTools)
                            .onChange(of: networkTools) { _, v in
                                var s = doc.project.settings(); s.networkTools = v
                                try? doc.project.saveSettings(settings: s)
                            }
                    } header: { Text("This project") }
                }
                #if os(macOS)
                updateSection
                #else
                librarySection
                #endif
                Section {
                    LabeledContent("tscircuit engine", value: EngineBridge.shared.version)
                    LabeledContent("Core", value: coreVersion())
                } header: { Text("About") } footer: {
                    Text("Traces is an independent app built on the open-source tscircuit packages (MIT). It is not an official tscircuit product.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Settings")
            #if os(iOS)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            #endif
            .onAppear { if let doc { networkTools = doc.project.settings().networkTools } }
            .task(id: proxy.server) { await proxy.refreshStatus() }
            .task { await settings.loadAIProxyModels() }   // the model names on the cards
            // A Traces AI model picked while signed out: on to the sign-in.
            .sheet(item: $pickingModel, onDismiss: { if pickedSignedOut { pickedSignedOut = false; signIn() } }) { p in
                ModelPickerSheet(provider: p.id) { if p.id == "aiproxy", !hasKey(p.id) { pickedSignedOut = true } }
            }
            .sheet(item: $configuring) { ProviderSettingsSheet(provider: $0.id) }
            #if !os(macOS)
            .fileImporter(isPresented: $choosingLibrary, allowedContentTypes: [.folder]) { r in
                do {
                    try ProjectStore.chooseLibrary(try r.get())
                    libraryError = nil
                } catch { libraryError = error.localizedDescription }
                library = ProjectStore.chosenLibrary
            }
            #endif
        }
        #if os(macOS)
        // The Settings window takes its content's smallest size and can be dragged taller.
        .frame(width: 580).frame(minHeight: 700, maxHeight: 1200)
        #endif
    }
}

extension SettingsView {
    /// Opens Traces AI's sign-in in the system's browser (an `ASWebAuthenticationSession` on the shared browser
    /// session: Safari's sheet on iPhone and iPad, the default browser on the Mac), so the browser's saved
    /// email addresses and cards fill in as usual.
    func signIn() {
        guard !signingIn else { return }
        signingIn = true
        signInError = nil
        let webAuth = webAuth
        Task {
            defer { signingIn = false }
            do {
                try await proxy.signIn { url in
                    try await webAuth.authenticate(using: url, callback: .customScheme("traces"),
                                                   preferredBrowserSession: .shared, additionalHeaderFields: [:])
                }
                await settings.loadAIProxyModels()
            } catch {
                signInError = error.localizedDescription
            }
        }
    }
}

/// Shows Settings when `isPresented` turns on: a sheet on iPhone and iPad, the Settings window on the Mac
/// (which follows the board in front by itself, so `doc` is only for the sheet).
private struct SettingsPresenter: ViewModifier {
    @Binding var isPresented: Bool
    var doc: DocumentModel?
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif

    func body(content: Content) -> some View {
        #if os(macOS)
        content.onChange(of: isPresented) { _, on in
            if on { isPresented = false; openSettings() }
        }
        #else
        content.sheet(isPresented: $isPresented) { SettingsView(doc: doc) }
        #endif
    }
}

extension View {
    func settings(isPresented: Binding<Bool>, doc: DocumentModel?) -> some View {
        modifier(SettingsPresenter(isPresented: isPresented, doc: doc))
    }
}

#if os(macOS)
/// The Mac's Settings window (⌘,): for the board the studio is showing, or the app's when none is open.
struct SettingsWindow: View {
    @State private var doc: DocumentModel?

    var body: some View {
        SettingsView(doc: doc)
            .id(doc?.url)
            .environment(\.palette, .home)
            .tint(Theme.accent)
            .onAppear { doc = AppRouter.shared.document }
            // Each time the window comes forward: the board may have changed meanwhile.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                if doc !== AppRouter.shared.document { doc = AppRouter.shared.document }
            }
    }
}
#endif

#if os(macOS)
extension SettingsView {
    @ViewBuilder var updateSection: some View {
        Section {
            UpdateCard(app: "Traces", automatic: $settings.autoUpdate, accent: Theme.accent)
                .onChange(of: settings.autoUpdate) { _, on in if on { Task { await Updater.shared.check() } } }
        } header: { Text("Updates") } footer: {
            Text("Traces looks for new releases on traces.sammyy.dev, downloads them from GitHub and installs them as it quits. Only releases signed by its developer are installed.")
        }
    }
}
#endif

extension SettingsView {
    /// The providers' cards, in list order.
    static let providers = [
        ProviderCardInfo(id: "aiproxy", title: "Traces AI", tagline: "Every model, no API keys", look: .house, note: "Powered by Intelligram",
                         points: ["One bill for every model in multiple apps",
                                  "Login with just your email",
                                  "Requests can finish streaming in the background"]),
        ProviderCardInfo(id: "openrouter", title: "OpenRouter", tagline: "Any tool-calling model, on your own key", look: .routes),
        ProviderCardInfo(id: "anthropic", title: "Anthropic", tagline: "Claude, straight from Anthropic", look: .clay),
        ProviderCardInfo(id: "openai-api", title: "OpenAI", tagline: "GPT models, straight from OpenAI", look: .bloom),
    ]

    /// The provider the agent runs on: the open board's, else the one new boards start on.
    var activeProvider: String { doc?.agent.provider ?? settings.provider }

    func use(_ provider: String) {
        if let doc { doc.agent.setProvider(provider) } else { settings.provider = provider }
    }

    func hasKey(_ provider: String) -> Bool {
        switch provider {
        case "aiproxy": proxy.account != nil
        case "openrouter": !settings.openRouterKey.isEmpty
        case "openai-api": !settings.openAIKey.isEmpty
        default: !settings.anthropicKey.isEmpty
        }
    }

    func modelName(_ provider: String) -> String? {
        guard hasKey(provider) || provider == "aiproxy", !settings.model(provider: provider).isEmpty else { return nil }
        return settings.label(provider: provider)
    }

    func prompt(_ provider: String) -> String {
        if !hasKey(provider) { return provider == "aiproxy" ? "See models" : "Add a key" }
        return "Choose a model"
    }

    #if !os(macOS)
    /// Where boards are kept on iPhone and iPad: the app's own folder, or one the user picks (iCloud Drive).
    @ViewBuilder var librarySection: some View {
        let iCloud = ProjectStore.iCloudLibrary != nil
        Section {
            LabeledContent("Folder", value: library.map(\.lastPathComponent) ?? (iCloud ? "iCloud Drive ▸ Traces" : UIDevice.current.userInterfaceIdiom == .pad ? "On this iPad" : "On this iPhone"))
            Button("Choose Folder…") { choosingLibrary = true }
            if library != nil {
                Button(iCloud ? "Keep Boards in iCloud Drive ▸ Traces" : "Keep Boards on This Device") {
                    try? ProjectStore.chooseLibrary(nil)
                    library = ProjectStore.chosenLibrary
                }
            }
            if let e = libraryError { Text(e).font(.footnote).foregroundStyle(.red) }
        } header: { Text("Boards") } footer: {
            Text(library != nil
                 ? "New boards go in this folder and its boards are on the start page. Boards made on this device before stay here and stay listed."
                 : iCloud
                 ? "Boards are kept in iCloud Drive ▸ Traces, which syncs with your other devices. Traces on the Mac lists them beside its own."
                 : "iCloud Drive is off, so boards are kept in Traces' own folder on this device, which iCloud doesn't sync. To share them with your Mac, turn on iCloud Drive or choose a folder.")
        }
    }
    #endif

    /// The model the agent hands a drawing to when it needs a part's 3D model made.
    @ViewBuilder var modelerSection: some View {
        let models = settings.workerModels
        Section {
            Picker("Model generator", selection: $settings.modelerModel) {
                Text("Same as the agent").tag("")
                ForEach(models, id: \.id) { Text($0.vision ? $0.name : "\($0.name) (no pictures)").tag($0.id) }
                if !settings.modelerModel.isEmpty, !models.contains(where: { $0.id == settings.modelerModel }) {
                    Text(settings.modelerModel).tag(settings.modelerModel)
                }
            }
        } header: { Text("3D models") } footer: {
            Text("Parts show their real 3D model when they have one. Ask the agent to make one for a part: it can build simple packages itself, and for others it hands the datasheet's drawing (or a picture in the project) to this model, which builds the part from shapes.")
        }
    }

    /// The manager: on or off, and the model it runs on.
    @ViewBuilder var managerSection: some View {
        Section {
            Toggle("Manager", isOn: $settings.managerEnabled)
                .onChange(of: settings.managerEnabled) { _, _ in for d in AppRouter.shared.documents { d.resetAgent() } }
            if settings.managerEnabled {
                Picker("Runs on", selection: $settings.managerProvider) {
                    Text("Traces AI").tag("aiproxy")
                    Text("Claude (Anthropic API)").tag("anthropic")
                    Text("My OpenRouter key").tag("openrouter")
                }
                .onChange(of: settings.managerProvider) { _, p in AgentSession.manager.provider = p }
                if settings.managerProvider == "anthropic" {
                    Picker("Model", selection: $settings.managerAnthropicModel) {
                        ForEach(Price.claudeModels, id: \.id) { Text($0.name).tag($0.id) }
                    }
                } else {
                    NavigationLink {
                        OpenRouterModelList(settings: settings, aiProxy: settings.managerProvider == "aiproxy", manager: true)
                    } label: {
                        let model = settings.managerModel(provider: settings.managerProvider)
                        LabeledContent("Model", value: model.isEmpty ? "Choose…" : settings.label(provider: settings.managerProvider, model: model))
                    }
                }
                if let p = settings.managerProvider == "anthropic" ? Price.claude(settings.managerAnthropicModel)
                    : settings.openRouterInfo(settings.managerModel(provider: settings.managerProvider))?.price {
                    LabeledContent("Price") { PriceTag(price: p) }
                }
            }
        } header: { Text("Manager") } footer: {
            Text(settings.managerEnabled
                 ? "One chat for all your boards, on your strongest model. It makes small changes itself, hands larger jobs to the other models you have set up and checks their work, and keeps todos, a progress log and notes. Pick its model here or in the chat's model menu."
                 : "Off: each board has its own agent and chats, on the model picked for it.")
        }
    }
}

/// A provider by id, for the sheets Settings opens on one.
struct ProviderRef: Identifiable { let id: String }

/// One provider's models, searchable, with prices; a tap picks one and closes.
struct ModelPickerSheet: View {
    let provider: String
    /// Called when a Traces AI model is picked, before the sheet closes.
    var picked: () -> Void = {}
    /// Picks the provider's compaction model (what writes the summary of a long chat) instead of its chat model.
    var compaction = false
    @Bindable var settings = AppSettings.shared
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                switch provider {
                case "aiproxy": OpenRouterModelList(settings: settings, aiProxy: true, compaction: compaction, picked: picked)
                case "openrouter": OpenRouterModelList(settings: settings, compaction: compaction)
                default: list
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
    }

    /// Anthropic's and OpenAI's models: short lists, Claude's with list prices.
    private var list: some View {
        let openAI = provider == "openai-api"
        let all: [(id: String, name: String)] = openAI ? settings.openAIModels.map { ($0.id, $0.name) } : Price.claudeModels
        let q = search.trimmingCharacters(in: .whitespaces)
        let shown = q.isEmpty ? all : all.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.id.localizedCaseInsensitiveContains(q) }
        let chosen = compaction ? settings.compactModel(provider: provider) : settings.model(provider: provider)
        return List {
            if compaction {
                Section { SameAsChatRow(selected: chosen.isEmpty) { settings.setCompactModel("", provider: provider); dismiss() } }
            }
            Section {
                if openAI, let e = settings.openAIError { Text(e).foregroundStyle(.red).font(.footnote) }
                else if all.isEmpty { HStack { ProgressView(); Text("Loading models…").foregroundStyle(.secondary) } }
                ForEach(shown, id: \.id) { m in
                    Button {
                        if compaction { settings.setCompactModel(m.id, provider: provider) }
                        else if openAI { settings.openAIModel = m.id } else { settings.anthropicModel = m.id }
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(m.name).foregroundStyle(.primary)
                                Text(m.id).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                if !openAI, let p = Price.claude(m.id) { PriceTag(price: p).padding(.top, 1) }
                            }
                            Spacer(minLength: 8)
                            if chosen == m.id { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                        .padding(.vertical, 2)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { FloatingSearch(text: $search, prompt: "Search models") }
        .navigationTitle(compaction ? "Compaction model" : openAI ? "OpenAI model" : "Anthropic model")
        .task { if openAI { await settings.loadOpenAIModels() } }
    }
}

/// One provider's settings: its API key (Keychain) and what else is its own, or for Traces AI the
/// account (signing in is on its card).
struct ProviderSettingsSheet: View {
    let provider: String
    @Bindable var settings = AppSettings.shared
    @Bindable var proxy = AIProxy.shared
    @State private var showManage = false
    @State private var pickingCompactor = false
    @Environment(\.dismiss) private var dismiss

    private var title: String { SettingsView.providers.first { $0.id == provider }?.title ?? provider }

    var body: some View {
        NavigationStack {
            Form {
                switch provider {
                case "aiproxy":
                    aiProxySection
                case "anthropic":
                    Section {
                        SecureField("Anthropic API key", text: $settings.anthropicKey)
                            .textContentType(.password)
                        TextField("Model", text: $settings.anthropicModel)
                        Picker("Effort", selection: $settings.effort) {
                            ForEach(["low", "medium", "high", "xhigh", "max"], id: \.self) { Text($0).tag($0) }
                        }
                    } header: { Text("Claude (Anthropic API)") } footer: {
                        Text("The key is stored in the Keychain and sent only to api.anthropic.com. Get one at [platform.claude.com](https://platform.claude.com/settings/keys). Requests opt in to server-side fallbacks, so a refused turn can be retried on a fallback model.")
                    }
                case "openai-api":
                    Section {
                        SecureField("OpenAI API key", text: $settings.openAIKey)
                            .textContentType(.password)
                        TextField("Model", text: $settings.openAIModel)
                        if let e = settings.openAIError { Text(e).font(.footnote).foregroundStyle(.red) }
                    } header: { Text("OpenAI") } footer: {
                        Text("The key is stored in the Keychain and sent only to api.openai.com. Get one at [platform.openai.com](https://platform.openai.com/api-keys).")
                    }
                    .task(id: settings.openAIKey) { await settings.loadOpenAIModels() }
                default:
                    Section {
                        SecureField("OpenRouter API key", text: $settings.openRouterKey)
                            .textContentType(.password)
                        if !settings.openRouterKey.trimmingCharacters(in: .whitespaces).isEmpty {
                            LabeledContent("Balance") {
                                switch openRouterBalance {
                                case .none: ProgressView().controlSize(.small)
                                case .left(let dollars): Text(dollars, format: .currency(code: "USD")).monospacedDigit()
                                case .noLimit: Text("No limit on this key")
                                case .failed(let why): Text(why).foregroundStyle(.red)
                                }
                            }
                        }
                    } header: { Text("OpenRouter") } footer: {
                        Text("Any tool-calling model on OpenRouter, billed to your OpenRouter account, with web search (about $0.007 a search, on the same bill). The key is stored in the Keychain and sent only to openrouter.ai. Get one at [openrouter.ai/keys](https://openrouter.ai/keys).")
                    }
                }
                Section {
                    Button { pickingCompactor = true } label: {
                        HStack {
                            Text("Compaction model").foregroundStyle(.primary)
                            Spacer(minLength: 12)
                            Text(settings.compactLabel(provider: provider)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                } header: { Text("Long chats") } footer: {
                    Text("When a chat nears what its model can take in, the earlier part is replaced by a summary so the chat can go on. This model writes it; a small, fast one keeps it cheap.")
                }
            }
            .formStyle(.grouped)
            .sheet(isPresented: $pickingCompactor) { ModelPickerSheet(provider: provider, compaction: true) }
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task { if provider == "aiproxy" { await proxy.refreshStatus() } }
            .task(id: settings.openRouterKey) { if provider == "openrouter" { await loadOpenRouterBalance() } }
            // Signed out (here, or the key was revoked): back to the card, which has Sign In.
            .onChange(of: proxy.account == nil) { _, out in if out, provider == "aiproxy" { dismiss() } }
            .sheet(isPresented: $showManage) { AIProxyAccountSheet() }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 380)
        #endif
    }

    /// What is left on the OpenRouter key: looked up when the sheet opens and again as the key changes.
    private enum Balance { case left(Double), noLimit, failed(String) }
    @State private var openRouterBalance: Balance?

    private func loadOpenRouterBalance() async {
        openRouterBalance = nil
        let key = settings.openRouterKey.trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return }
        // A key being typed: wait for it to settle.
        try? await Task.sleep(for: .milliseconds(400))
        if Task.isCancelled { return }
        do {
            let left = try await OpenRouter.balance(key: key)
            if Task.isCancelled { return }
            openRouterBalance = left.map { .left($0) } ?? .noLimit
        } catch {
            if Task.isCancelled { return }
            openRouterBalance = .failed((error as? OpenRouter.APIError)?.message ?? "Couldn't reach OpenRouter")
        }
    }

    /// Traces AI's account: today's spend against the limit, Manage account and Sign out.
    @ViewBuilder var aiProxySection: some View {
        Section {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Traces AI").font(.title3.weight(.semibold))
                        if proxy.isTest { AIProxyTestBadge() }
                    }
                    Text("Powered by Intelligram").font(.caption).foregroundStyle(.secondary)
                    Text(proxy.account.map { proxy.status?.email ?? $0.email } ?? "Every model, no API keys")
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                if proxy.account != nil {
                    Label("Signed in", systemImage: "checkmark.seal.fill").labelStyle(.iconOnly)
                        .font(.title3).foregroundStyle(Theme.accent)
                }
            }
            .padding(.vertical, 4)
            if proxy.account != nil {
                if let s = proxy.status {
                    AIProxySpendMeter(spent: s.usage_today ?? 0, limit: s.limit)
                } else if let e = proxy.statusError {
                    Text(e).font(.footnote).foregroundStyle(.secondary)
                } else {
                    LabeledContent("Today") { ProgressView().controlSize(.small) }
                }
                if let note = proxy.billingNote {
                    Label(note, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(Theme.warning)
                }
                HStack {
                    Button("Manage account", systemImage: "creditcard") { showManage = true }
                        .buttonStyle(.borderedProminent).tint(Theme.accent)
                    Spacer()
                    Button("Sign out", role: .destructive) { proxy.signOut() }
                        .buttonStyle(.borderless)
                }
                .padding(.vertical, 2)
            }
        } footer: {
            Text("The card, daily limit, usage, charges and connected apps are in Manage account. Sign out forgets this device's key.")
        }
        .task { await settings.loadAIProxyModels() }
    }
}

/// OpenRouter's tool-calling models, searchable, with prices.
struct OpenRouterModelList: View {
    @Bindable var settings: AppSettings
    /// Choosing Intelligram's model (its list, the echo model on the Test server) instead of OpenRouter's.
    var aiProxy = false
    /// Choosing the manager's model on that provider, not the boards'.
    var manager = false
    /// Choosing that provider's compaction model (what writes the summary of a long chat).
    var compaction = false
    /// Called when a model is picked, before the list closes.
    var picked: () -> Void = {}
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if compaction {
                Section { SameAsChatRow(selected: selected.isEmpty) { settings.setCompactModel("", provider: provider); dismiss() } }
            }
            if let e = settings.openRouterError {
                Text(e).foregroundStyle(.red).font(.footnote)
            } else if models.isEmpty {
                HStack { ProgressView(); Text("Loading models…").foregroundStyle(.secondary) }
            }
            ForEach(filtered) { m in
                Button { choose(m.id); picked(); dismiss() } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                Text(m.name).foregroundStyle(.primary)
                                if m.acceptsImages { Image(systemName: "eye").font(.caption2).foregroundStyle(.secondary) }
                            }
                            Text(m.id).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            if let p = m.price { PriceTag(price: p).padding(.top, 1) }
                        }
                        Spacer(minLength: 8)
                        if selected == m.id { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                    .padding(.vertical, 2)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { FloatingSearch(text: $search, prompt: "Search models") }
        .navigationTitle(compaction ? "Compaction model" : manager ? "Manager's model" : aiProxy ? "Traces AI model" : "OpenRouter model")
        .task { if aiProxy { await settings.loadAIProxyModels() } else { await settings.loadOpenRouterModels() } }
    }

    private var models: [OpenRouter.Model] { aiProxy ? settings.aiProxyModels : settings.openRouterModels }
    private var provider: String { aiProxy ? "aiproxy" : "openrouter" }
    private var selected: String {
        compaction ? settings.compactModel(provider: provider) : manager ? settings.managerModel(provider: provider) : settings.model(provider: provider)
    }

    private func choose(_ id: String) {
        if compaction { settings.setCompactModel(id, provider: provider) }
        else if manager { settings.setManagerModel(id, provider: provider) }
        else if aiProxy { settings.pickAIProxyModel(id) } else { settings.openRouterModel = id }
    }

    private var filtered: [OpenRouter.Model] {
        let q = search.trimmingCharacters(in: .whitespaces)
        let list = q.isEmpty ? models
            : models.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.id.localizedCaseInsensitiveContains(q) }
        // The one in use, then (Traces AI) the server's recommended models in its order, then the rest.
        let first = [selected] + (aiProxy ? settings.aiProxyRecommended : [])
        return first.compactMap { id in list.first { $0.id == id } }.reduce(into: [OpenRouter.Model]()) { out, m in
            if !out.contains(where: { $0.id == m.id }) { out.append(m) }
        } + list.filter { !first.contains($0.id) }
    }
}

/// The first row of a compaction model list: no model of its own, the chat's writes the summary.
struct SameAsChatRow: View {
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Same as the chat").foregroundStyle(.primary)
                    Text("The model the chat runs on writes the summary.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .padding(.vertical, 2)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// A model's price on its own line: "$3 in · $15 out  per M tokens", or a green Free.
/// (Same view in Traces' and Nurby's SettingsView; keep the two in step.)
struct PriceTag: View {
    let price: Price

    var body: some View {
        if price.input == 0 && price.output == 0 {
            Text("Free").font(.caption2.weight(.semibold)).foregroundStyle(.green)
                .padding(.horizontal, 7).padding(.vertical, 2)
                .background(.green.opacity(0.15), in: .capsule)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { amounts; Text("per M tokens").foregroundStyle(.tertiary) }
                amounts
            }
            .font(.caption.monospacedDigit())
            .lineLimit(1)
        }
    }

    private var amounts: some View {
        HStack(spacing: 6) {
            part(price.input, "in")
            Text("·").foregroundStyle(.tertiary)
            part(price.output, "out")
        }
    }

    private func part(_ v: Double, _ what: String) -> some View {
        HStack(spacing: 3) {
            Text(Price.money(v)).fontWeight(.semibold).foregroundStyle(.primary.opacity(0.75))
            Text(what).foregroundStyle(.secondary)
        }
    }
}
