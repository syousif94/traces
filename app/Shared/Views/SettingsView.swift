import SwiftUI

struct SettingsView: View {
    @Bindable var settings = AppSettings.shared
    var doc: DocumentModel?
    @State private var networkTools = true
    /// Which provider's settings are showing; starts on the one new boards use.
    @State private var providerTab = AppSettings.shared.provider == "openrouter" ? "openrouter" : "anthropic"
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Provider", selection: $providerTab) {
                        Text("Anthropic").tag("anthropic")
                        Text("OpenRouter").tag("openrouter")
                    }
                    .pickerStyle(.segmented).labelsHidden()
                }
                .listRowBackground(Color.clear)
                if providerTab == "anthropic" {
                    Section {
                        SecureField("Anthropic API key", text: $settings.anthropicKey)
                            .textContentType(.password)
                        HStack {
                            TextField("Model", text: $settings.anthropicModel)
                            Menu {
                                ForEach(Price.claudeModels, id: \.id) { m in
                                    Button { settings.anthropicModel = m.id } label: {
                                        Text(m.name)
                                        if let p = Price.claude(m.id) { Text(p.label) }
                                    }
                                }
                            } label: { Image(systemName: "list.bullet") }
                            .menuStyle(.button).buttonStyle(.borderless).fixedSize()
                            .accessibilityLabel("Choose a Claude model")
                        }
                        if let p = Price.claude(settings.anthropicModel) {
                            LabeledContent("Price", value: "\(p.label) · cache reads \(Price.money(p.cacheRead))")
                        }
                        Picker("Effort", selection: $settings.effort) {
                            ForEach(["low", "medium", "high", "xhigh", "max"], id: \.self) { Text($0).tag($0) }
                        }
                    } header: { Text("Claude (Anthropic API)") } footer: {
                        Text("The key is stored in the Keychain and sent only to api.anthropic.com. Requests opt in to server-side fallbacks, so a refused turn can be retried on a fallback model. Prices are dollars per million input / output tokens, at Anthropic's list rates.")
                    }
                } else {
                    Section {
                        SecureField("OpenRouter API key", text: $settings.openRouterKey)
                            .textContentType(.password)
                        NavigationLink {
                            OpenRouterModelList(settings: settings)
                        } label: {
                            LabeledContent("Model", value: settings.openRouterModel.isEmpty ? "Choose…" : settings.openRouterName(settings.openRouterModel))
                        }
                        if let p = settings.openRouterInfo(settings.openRouterModel)?.price {
                            LabeledContent("Price", value: p.label)
                        }
                    } header: { Text("OpenRouter") } footer: {
                        Text("Any tool-calling model on OpenRouter, billed to your OpenRouter account. The key is stored in the Keychain and sent only to openrouter.ai. Get one at [openrouter.ai/keys](https://openrouter.ai/keys).")
                    }
                }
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
                Section {
                    Toggle("Run MCP server", isOn: $settings.mcpEnabled)
                        .onChange(of: settings.mcpEnabled) { _, on in if on { MCPServer.shared.start() } else { MCPServer.shared.stop() } }
                    if settings.mcpEnabled {
                        Text(MCPServer.shared.helperCommand).font(Theme.mono(12)).textSelection(.enabled)
                    }
                } header: { Text("MCP") } footer: {
                    Text("Lets Claude Code or Claude Desktop drive the open project with the same tools as the built-in agent. Add the command above as a stdio MCP server.")
                }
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
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { if let doc { networkTools = doc.project.settings().networkTools } }
        }
        .frame(minWidth: 480, minHeight: 560)
    }
}

/// OpenRouter's tool-calling models, searchable, with prices.
struct OpenRouterModelList: View {
    @Bindable var settings: AppSettings
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if let e = settings.openRouterError {
                Text(e).foregroundStyle(.red).font(.footnote)
            } else if settings.openRouterModels.isEmpty {
                HStack { ProgressView(); Text("Loading models…").foregroundStyle(.secondary) }
            }
            ForEach(filtered) { m in
                Button { settings.openRouterModel = m.id; dismiss() } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                Text(m.name).foregroundStyle(.primary)
                                if m.acceptsImages { Image(systemName: "eye").font(.caption2).foregroundStyle(.secondary) }
                            }
                            Text(m.id).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let p = m.price { Text(p.label).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                        if settings.openRouterModel == m.id { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .searchable(text: $search, prompt: "Search models")
        .navigationTitle("OpenRouter model")
        .task { await settings.loadOpenRouterModels() }
        .safeAreaInset(edge: .bottom) {
            Text("Only models that can call tools are listed. Prices are dollars per million input / output tokens; \(Image(systemName: "eye")) reads images.")
                .font(.caption).foregroundStyle(.secondary).padding(8).frame(maxWidth: .infinity)
                .background(.bar)
        }
    }

    private var filtered: [OpenRouter.Model] {
        let q = search.trimmingCharacters(in: .whitespaces)
        let list = q.isEmpty ? settings.openRouterModels
            : settings.openRouterModels.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.id.localizedCaseInsensitiveContains(q) }
        return list.filter { $0.id == settings.openRouterModel } + list.filter { $0.id != settings.openRouterModel }
    }
}
