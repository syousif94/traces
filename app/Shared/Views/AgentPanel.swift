import SwiftUI

struct AgentPanel: View {
    @Environment(\.palette) private var palette

    @Bindable var doc: DocumentModel
    var compact = false
    var onClose: (() -> Void)?
    var openSettings: (() -> Void)?
    /// Room kept on the right for a camera that the panel runs past (`StudioWorkspace.cameraStrip`),
    /// so the input stays out from under it.
    var cameraClearance: CGFloat = 0
    @State private var speech = SpeechInput()
    @State private var pendingSend: Task<Void, Never>?
    @State private var showDiff = false
    @State private var showManage = false
    @State private var showManagerState = false
    /// Tool and thinking rows that are open.
    @State private var expanded: Set<String> = []
    private var session: AgentSession { doc.agent }

    var body: some View {
        VStack(spacing: 0) {
            header
            // The list of chats and a chat are two pages: opening one pushes it in from the right, back
            // slides the list in again from the left.
            ZStack {
                if session.items.isEmpty && doc.pendingChange == nil {
                    ScrollView { emptyState.padding(16).frame(maxWidth: .infinity, alignment: .leading) }
                        .modifier(MoreBelowRule())
                        .transition(.move(edge: .leading).combined(with: .opacity))
                } else {
                    transcript.transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .animation(.snappy(duration: 0.3), value: session.items.isEmpty)
            input
        }
        .sheet(isPresented: $showDiff) { ReviewDiffSheet(doc: doc) }
        .sheet(isPresented: $showManage) { ManageAccountSheet() }
        .sheet(isPresented: $showManagerState) { ManagerStateSheet(session: session) }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: compact ? 8 : 10) {
                    if compact { compactItems } else { ForEach(visibleItems) { row($0) } }
                    if session.running, session.items.last?.live != true {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Working…").foregroundStyle(Theme.muted) }
                            .font(.callout).id("running")
                    }
                    if let change = doc.pendingChange, !session.running { diffCard(change).id("diff") }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(16)
            }
            #if os(iOS)
            // A tap on the messages puts the keyboard away (taps on rows still work).
            .simultaneousGesture(TapGesture().onEnded {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            })
            #endif
            .onChange(of: session.items.count) { _, _ in withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
            // Streaming thinking grows the last row: keep it in view.
            .onChange(of: session.items.last?.live == true ? session.items.last?.text.count : nil) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: doc.pendingChange?.added) { _, _ in withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
            .modifier(MoreBelowRule())
        }
    }

    /// As in Nurby: "Chat", with a back chevron to the project's list of chats while one is open;
    /// the cost, new chat and settings on the right. An empty chat is the list, so it has neither
    /// button. The model is chosen in the message box.
    private var header: some View {
        let inChat = !session.items.isEmpty
        return HStack(spacing: 8) {
            if inChat {
                Button { session.newThread() } label: { HeaderIcon(symbol: "chevron.left") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("All chats")
                    .disabled(session.running)
            }
            Text("Chat").font(.headline).padding(.leading, inChat ? 2 : 6)
            Spacer(minLength: 4)
            if session.total.promptTokens > 0 { threadCost }
            if session.isManager {
                Button { session.refreshState(); showManagerState = true } label: {
                    HeaderIcon(symbol: "checklist")
                        .overlay(alignment: .topTrailing) {
                            let n = session.managerState.openTodos
                            if n > 0 {
                                Text("\(n)").font(.caption2.weight(.bold).monospacedDigit()).foregroundStyle(.white)
                                    .padding(.horizontal, 5).frame(minWidth: 16, minHeight: 16).background(palette.accent, in: .capsule)
                                    .offset(x: 4, y: -2)
                            }
                        }
                }
                .buttonStyle(.plain).accessibilityLabel("Manager's todos and progress")
            }
            if inChat {
                Button { session.newThread() } label: { HeaderIcon(symbol: "square.and.pencil") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("New chat")
                    .disabled(session.running)
            }
            if let openSettings {
                Button(action: openSettings) { HeaderIcon(symbol: "gearshape") }.buttonStyle(.plain).accessibilityLabel("Settings")
            }
            if let onClose {
                Button(action: onClose) { HeaderIcon(symbol: "xmark") }.buttonStyle(.plain).accessibilityLabel("Close agent")
            }
        }
        .frame(minHeight: 34)
        .tint(.primary)
        .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 4)
        .onAppear { session.refreshChats() }
    }

    private func subtitle(_ c: AgentSession.Chat) -> String {
        let when = c.updated.formatted(.relative(presentation: .named))
        return when + (c.cost.map { " · " + Usage.dollars($0) } ?? "")
    }

    /// Provider and model, in the message box (as Nurby's composer has it).
    private var modelMenu: some View {
        Menu {
            if session.provider == "anthropic" {
                Section("Claude model") {
                    ForEach(Price.claudeModels, id: \.id) { m in
                        Button { session.setModel(m.id) } label: {
                            if session.model == m.id { Label(m.name, systemImage: "checkmark") } else { Text(m.name) }
                            if let p = Price.claude(m.id) { Text(p.label) }
                        }
                    }
                }
            } else if session.provider == "openai-api" {
                Section("OpenAI model") {
                    ForEach(AppSettings.shared.openAIModels.prefix(8)) { m in
                        Button { session.setModel(m.id) } label: {
                            if session.model == m.id { Label(m.name, systemImage: "checkmark") } else { Text(m.name) }
                        }
                    }
                }
            } else if session.provider == "aiproxy" {
                let settings = AppSettings.shared
                let ids = settings.aiProxyModels.map(\.id)
                let quick = ([session.model] + (AIProxy.shared.isTest ? [AIProxy.echoModel] : []) + settings.recentOpenRouterModels
                             + OpenRouter.suggested(settings.aiProxyModels)).filter { !$0.isEmpty && (ids.isEmpty || ids.contains($0)) }
                Section(AIProxy.shared.isTest ? "Traces AI (Test server)" : "Traces AI") {
                    ForEach(quick.indices.filter { quick.firstIndex(of: quick[$0]) == $0 }.map { quick[$0] }, id: \.self) { aiProxyButton($0) }
                }
            } else {
                let settings = AppSettings.shared
                let recent = settings.recentOpenRouterModels
                let suggested = OpenRouter.suggested(settings.openRouterModels).filter { !recent.contains($0) }
                if !recent.isEmpty { Section("Recent") { ForEach(recent, id: \.self) { openRouterButton($0) } } }
                if !suggested.isEmpty { Section("Suggested") { ForEach(suggested, id: \.self) { openRouterButton($0) } } }
            }
            Divider()
            Picker("Provider", selection: Binding(get: { session.provider }, set: { session.setProvider($0) })) {
Text("Traces AI").tag("aiproxy")
                Text("OpenRouter").tag("openrouter")
                Text("Anthropic").tag("anthropic")
                Text("OpenAI").tag("openai-api")
            }
            .pickerStyle(.menu)
            if let openSettings { Button("All models…", systemImage: "list.bullet", action: openSettings) }
        } label: {
            HStack(spacing: 4) {
                if session.provider == "aiproxy", AIProxy.shared.isTest { AIProxyTestBadge() }
                Text(session.modelLabel).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(.footnote.weight(.medium)).foregroundStyle(.primary)
            .padding(.horizontal, 12).frame(height: 32)
            .background(.primary.opacity(0.08), in: .capsule)
        }
        .menuStyle(.button).buttonStyle(.plain).fixedSize()
        .accessibilityLabel("Model")
        .task { await AppSettings.shared.loadOpenRouterModels() }
        .task(id: session.provider) {
            if session.provider == "aiproxy" { await AppSettings.shared.loadAIProxyModels() }
            if session.provider == "openai-api" { await AppSettings.shared.loadOpenAIModels() }
        }
    }

    private func aiProxyButton(_ id: String) -> some View {
        let settings = AppSettings.shared
        let name = id == AIProxy.echoModel ? "Echo (test, free)" : settings.openRouterName(id)
        return Button { session.setModel(id) } label: {
            if session.model == id { Label(name, systemImage: "checkmark") } else { Text(name) }
            if let p = settings.aiProxyInfo(id)?.price { Text(p.label) }
        }
    }

    /// The running cost of this thread; tap for the token breakdown.
    private var threadCost: some View {
        let t = session.total
        return Menu {
            Text("This thread: \(t.cost.map(Usage.dollars) ?? "no price (local model)")")
            Text("\(Usage.tokens(t.input)) input · \(Usage.tokens(t.output)) output")
            Text("\(Usage.tokens(t.cacheRead)) cache read · \(Usage.tokens(t.cacheWrite)) cache write")
        } label: {
            Label(t.cost.map(Usage.dollars) ?? "\(Usage.tokens(t.promptTokens + t.output)) tokens", systemImage: "dollarsign.circle")
                .font(.caption.weight(.medium).monospacedDigit()).foregroundStyle(.secondary)
                .padding(.horizontal, 10).frame(height: 28)
                .background(.primary.opacity(0.07), in: .capsule)
        }
        .menuStyle(.button).buttonStyle(.plain).fixedSize()
        .accessibilityLabel("Thread cost")
    }

    /// What one model call cost: "$0.012 · 18.2k in · 640 out".
    private func usageLine(_ u: Usage) -> some View {
        Text(u.label).font(.caption2.monospacedDigit()).foregroundStyle(.tertiary).lineLimit(1)
    }

    private var hasKey: Bool { AppSettings.shared.hasKey(session.provider) }

    private func openRouterButton(_ id: String) -> some View {
        let settings = AppSettings.shared
        return Button { session.setModel(id) } label: {
            if session.model == id { Label(settings.openRouterName(id), systemImage: "checkmark") } else { Text(settings.openRouterName(id)) }
            if let p = settings.openRouterInfo(id)?.price { Text(p.label) }
        }
    }

    @ViewBuilder private var emptyState: some View {
        if !hasKey {
            VStack(spacing: 12) {
                Image(systemName: "key.horizontal.fill").font(.system(size: 30)).foregroundStyle(palette.accent)
                    .frame(width: 68, height: 68).background(palette.accent.opacity(0.14), in: .circle)
                Text("Design by describing it").font(.title3.weight(.bold))
                Text("The agent edits this board's tscircuit code with the same tools you use, on a branch you review. Sign in to Traces AI to pay as you go, or use your own OpenRouter, Anthropic or OpenAI key.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if let openSettings {
                    Button(action: openSettings) {
                        Label(session.provider == "aiproxy" ? "Sign in to Traces AI" : "Add an API key", systemImage: "plus").font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 18).frame(height: 40)
                            .background(palette.accent, in: .capsule).foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity).padding(.vertical, 8)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(session.isManager
                     ? "The manager works across your boards: it makes small changes itself, hands larger jobs to other models and checks their work. Edits land on an agent branch you review as a diff."
                     : "Ask for a change to the board. Edits land on an agent branch you review as a diff.")
                    .font(.subheadline).foregroundStyle(.secondary)
                ForEach(["Add ESD protection on the USB data lines", "Move the LEDs to the bottom edge", "Fix the DRC errors"], id: \.self) { s in
                    Button { session.send(s) } label: {
                        Text(s).font(.subheadline).padding(.horizontal, 12).frame(minHeight: 34)
                            .background(.primary.opacity(0.06), in: .capsule)
                    }
                    .buttonStyle(.plain)
                }
                chatList
            }
        }
    }

    /// On an empty chat: this project's saved chats (the manager's own, when it is on) to pick up.
    @ViewBuilder private var chatList: some View {
        // Typing on the list searches it; sending starts a new chat as always.
        let searching = !session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let chats = session.chats.filter { $0.matches(session.draft) }
        if !chats.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(searching ? "Chats saying that" : "Chats").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.bottom, 2)
                ForEach(chats) { c in
                    Button { session.open(c) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "bubble.left").font(.system(size: 14)).foregroundStyle(.secondary).frame(width: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(c.title).font(.subheadline).lineLimit(1)
                                Text(subtitle(c)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 8).frame(height: 46)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 10)
        }
    }

    /// AI Proxy refusals: signed out → Sign in (in Settings); payment or the daily limit → Manage account.
    @ViewBuilder private func proxyAction(_ i: AgentSession.Item) -> some View {
        let signedIn = AIProxy.shared.signedIn
        if i.proxyStatus == 401, !signedIn, let openSettings {
            Button("Sign in", systemImage: "person.crop.circle", action: openSettings)
                .font(.footnote.weight(.semibold)).buttonStyle(.bordered).buttonBorderShape(.capsule)
        } else if [402, 429].contains(i.proxyStatus), signedIn {
            Button("Manage account", systemImage: "creditcard") { showManage = true }
                .font(.footnote.weight(.semibold)).buttonStyle(.bordered).buttonBorderShape(.capsule)
        }
    }

    /// A delegated chat's steps show while it runs, and afterwards when its `delegate` row is open.
    private var visibleItems: [AgentSession.Item] {
        let items = session.items
        guard items.contains(where: { $0.task != nil }) else { return items }
        let running = Set(items.filter { $0.kind == .tool && $0.running }.map(\.id))
        return items.filter { i in i.task.map { running.contains($0) || expanded.contains($0) } ?? true }
    }

    /// A step of a delegated chat sits in from the manager's own, along a rule.
    @ViewBuilder private func row(_ i: AgentSession.Item) -> some View {
        if i.task != nil {
            item(i).padding(.leading, 14)
                .overlay(alignment: .leading) { Capsule().fill(.primary.opacity(0.14)).frame(width: 2) }
        } else {
            item(i)
        }
    }

    @ViewBuilder private func item(_ i: AgentSession.Item) -> some View {
        switch i.kind {
        case .user:
            HStack { Spacer(minLength: 40); Text(i.text).padding(.horizontal, 16).padding(.vertical, 12)
                .background(Theme.userBubble, in: RoundedRectangle(cornerRadius: 18, style: .continuous)).foregroundStyle(.white)
                #if os(iOS)
                .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 18, style: .continuous))
                #endif
                .contextMenu { copyButton(i.text) } }
        case .text:
            VStack(alignment: .leading, spacing: 4) {
                Text(.init(i.text)).foregroundStyle(Theme.text)
                    #if os(macOS)
                    .textSelection(.enabled)   // drag to select part; right-click copies the whole reply
                    #endif
                if let u = i.usage { usageLine(u) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .contextMenu { copyButton(i.text) }
        case .error:
            VStack(alignment: .leading, spacing: 8) {
                Label(i.text, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warning).font(.callout)
                    .contextMenu { copyButton(i.text) }
                proxyAction(i)
            }
        case .thinking:
            thinkingRow(i)
        case .tool:
            let open = expanded.contains(i.id)
            let hasDetail = !i.input.isEmpty || !i.result.isEmpty || i.image != nil
            VStack(alignment: .leading, spacing: 8) {
                Button { toggle(i.id) } label: {
                    HStack {
                        if hasDetail {
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                                .rotationEffect(.degrees(open ? 90 : 0))
                        }
                        Text("\(i.name)\(i.args.isEmpty ? "" : " " + i.args)").lineLimit(1)
                        Spacer()
                        if let u = i.usage { usageLine(u) }
                        if i.running { ProgressView().controlSize(.mini) } else {
                            Text(i.chip).foregroundStyle(chipColor(i))
                        }
                    }
                    .frame(minHeight: 40)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(!hasDetail)
                .contextMenu {
                    copyButton("\(i.name)\(i.args.isEmpty ? "" : " " + i.args)", "Copy Call")
                    if !i.input.isEmpty, i.input != "{}" { copyButton(i.input, "Copy Arguments") }
                    if !i.result.isEmpty { copyButton(i.result, i.ok ? "Copy Result" : "Copy Error") }
                }
                if open {
                    if let data = i.image, let img = Self.image(data) {
                        img.resizable().scaledToFit().frame(maxHeight: 260)
                            .clipShape(.rect(cornerRadius: 10, style: .continuous))
                    }
                    if !i.input.isEmpty, i.input != "{}" { detailBlock("Arguments", i.input) }
                    if !i.result.isEmpty { detailBlock(i.ok ? "Result" : "Error", i.result) }
                }
            }
            .font(Theme.mono(13))
            .padding(.horizontal, 14).padding(.bottom, open ? 12 : 0)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func toggle(_ id: String) {
        withAnimation(.snappy(duration: 0.25)) {
            if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
        }
    }

    /// The model's thinking: while it streams, its last four lines show and scroll up as more
    /// arrives; tap to read all of it.
    private func thinkingRow(_ i: AgentSession.Item) -> some View {
        let open = expanded.contains(i.id)
        return VStack(alignment: .leading, spacing: 6) {
            Button { toggle(i.id) } label: {
                HStack(spacing: 6) {
                    Label(i.live ? "Thinking…" : "Thought", systemImage: "brain")
                        .symbolEffect(.pulse, isActive: i.live)
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Spacer(minLength: 0)
                }
                .font(.callout).foregroundStyle(Theme.muted)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .contextMenu { if !i.text.isEmpty { copyButton(i.text, "Copy Thinking") } }
            if open {
                Text(i.text).font(.callout).foregroundStyle(Theme.muted).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if i.live, !i.text.isEmpty {
                // The tail, in a four-line window that fades out at the top.
                Text(Self.tail(i.text))
                    .font(.callout).foregroundStyle(Theme.muted)
                    .lineLimit(4).truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .bottomLeading)
                    .mask(LinearGradient(stops: [.init(color: .black.opacity(0.35), location: 0), .init(color: .black, location: 0.45)],
                                         startPoint: .top, endPoint: .bottom))
            }
        }
    }

    /// About the last four lines of some text, so `.head` truncation keeps the newest words.
    private static func tail(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).suffix(4).joined(separator: "\n")
        return lines.count > 600 ? "…" + lines.suffix(600) : lines
    }

    /// A context-menu item that puts `text` on the clipboard.
    private func copyButton(_ text: String, _ title: String = "Copy") -> some View {
        Button(title, systemImage: "doc.on.doc") {
            #if os(macOS)
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
            #else
            UIPasteboard.general.string = text
            #endif
        }
    }

    private func detailBlock(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ScrollView([.horizontal, .vertical], showsIndicators: false) {
                Text(text).font(Theme.mono(12)).textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(8)
            }
            .frame(maxHeight: 220)
            .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private static func image(_ data: Data) -> Image? {
        #if os(macOS)
        NSImage(data: data).map { Image(nsImage: $0) }
        #else
        UIImage(data: data).map { Image(uiImage: $0) }
        #endif
    }

    /// iPhone: user bubble, then compact wrapped chips, then text.
    @ViewBuilder private var compactItems: some View {
        let groups = groupedItems()
        ForEach(groups.indices, id: \.self) { gi in
            let g = groups[gi]
            if g.first?.kind == .tool {
                FlowLayout(spacing: 8) {
                    ForEach(g) { t in
                        Button { toggle(t.id) } label: {
                            HStack(spacing: 6) {
                                Text(t.name == "edit_file" || t.name == "read_file" ? "\(t.name.replacingOccurrences(of: "_file", with: "")) \(t.args)" : t.name)
                                if t.running { ProgressView().controlSize(.mini) } else { Image(systemName: t.ok ? "checkmark" : "xmark").font(.system(size: 11, weight: .bold)) }
                            }
                            .font(Theme.mono(14)).padding(.horizontal, 12).frame(minHeight: 40)
                            .background(Color.primary.opacity(expanded.contains(t.id) ? 0.14 : 0.06), in: .capsule)
                        }
                        .buttonStyle(.plain)
                    }
                }
                // Tapped chips open below the run, one after another.
                ForEach(g.filter { expanded.contains($0.id) }) { t in item(t) }
                // The model calls behind this run of tool calls.
                let used = g.compactMap(\.usage)
                if !used.isEmpty {
                    usageLine(used.dropFirst().reduce(used[0]) { a, b in
                        Usage(input: a.input + b.input, output: a.output + b.output, cacheRead: a.cacheRead + b.cacheRead,
                              cacheWrite: a.cacheWrite + b.cacheWrite, cost: a.cost.map { $0 + (b.cost ?? 0) } ?? b.cost)
                    })
                }
            } else {
                ForEach(g) { row($0) }
            }
        }
    }

    private func groupedItems() -> [[AgentSession.Item]] {
        var out: [[AgentSession.Item]] = []
        for i in visibleItems {
            if i.kind == .tool, let last = out.last, last.first?.kind == .tool { out[out.count - 1].append(i) } else { out.append([i]) }
        }
        return out
    }

    private func chipColor(_ i: AgentSession.Item) -> Color {
        if !i.ok { return Theme.danger }
        if i.chip.contains("warning") { return Theme.warning }
        if i.chip.hasPrefix("+") || i.chip == "0 errors" || i.chip == "0 issues" || i.chip == "viewed" || i.chip == "done" { return Theme.success }
        if i.chip.contains("error") { return Theme.danger }
        return Theme.muted
    }

    private func diffCard(_ change: AgentChange) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("\(change.files.count) file\(change.files.count == 1 ? "" : "s") changed").font(.system(size: 15, weight: .semibold))
                Spacer()
                Text("+\(change.added)").foregroundStyle(Theme.success) + Text(" −\(change.removed)").foregroundStyle(Theme.danger)
            }
            .font(Theme.mono(13))
            if compact {
                ForEach(change.files.prefix(2), id: \.path) { f in
                    VStack(alignment: .leading, spacing: 0) {
                        HStack { Text(f.path).font(Theme.mono(14, .semibold)); Spacer(); Text("+\(f.added) −\(f.removed)").font(Theme.mono(13)).foregroundStyle(Theme.muted) }
                            .padding(10).background(Theme.surfaceRaised)
                        HunkView(diff: f, maxRows: 12)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.separator.opacity(0.6)))
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { buttons(change) }
                VStack(spacing: 8) { buttons(change) }
            }
        }
        .padding(16)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    @ViewBuilder private func buttons(_ change: AgentChange) -> some View {
        Button("Accept & commit") { Task { await doc.acceptAgentChange(summary: session.lastSummary, request: session.lastRequest) } }
            .buttonStyle(PillButtonStyle(kind: .success))
            .keyboardShortcut(.return, modifiers: .command)
        if !compact { Button("Review diff") { showDiff = true }.buttonStyle(PillButtonStyle(kind: .secondary)) }
        Button("Discard") { Task { await doc.discardAgentChange() } }.buttonStyle(PillButtonStyle(kind: .secondary))
    }

    /// The message box, laid out like Nurby's composer: the text on top, the model menu and the
    /// mic / send / stop buttons under it.
    private var input: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(speech.listening ? "Listening…" : (doc.pendingChange != nil ? "Ask for a follow-up…" : "Ask or hold to talk…"), text: Binding(get: { session.draft }, set: { session.draft = $0 }), axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1...5)
                .padding(.horizontal, 10).padding(.top, 6)
                .onSubmit { session.send() }
                .disabled(session.running)
            HStack(spacing: 8) {
                modelMenu
                Spacer(minLength: 0)
                if pendingSend != nil {
                    Button("Cancel") { pendingSend?.cancel(); pendingSend = nil }.font(.callout).buttonStyle(.plain).foregroundStyle(palette.accent)
                }
                micButton
                if session.running {
                    Button { session.cancel() } label: { Image(systemName: "stop.fill").frame(width: 40, height: 40) }
                        .buttonStyle(.plain).background(Color.primary.opacity(0.07), in: .circle)
                        .accessibilityLabel("Stop the agent")
                } else if !session.draft.isEmpty {
                    Button { session.send() } label: { Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold)).frame(width: 40, height: 40) }
                        .buttonStyle(.plain).foregroundStyle(Theme.onAccent)
                        .background(palette.accent, in: .circle)
                        .accessibilityLabel("Send")
                }
            }
        }
        .padding(8)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(12)
        .padding(.trailing, cameraClearance)
        .alert("Speech", isPresented: Binding(get: { speech.error != nil }, set: { if !$0 { speech.error = nil } })) {} message: { Text(speech.error ?? "") }
    }

    /// Hold to talk; the transcript shows in the input for a second before sending.
    private var micButton: some View {
        Image(systemName: speech.listening ? "waveform" : "mic")
            .font(.system(size: 17, weight: .semibold))
            .frame(width: 40, height: 40)
            .foregroundStyle(speech.listening ? Theme.onAccent : Color.primary)
            .background(speech.listening ? palette.accent : Color.primary.opacity(0.07), in: .circle)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in if !speech.listening { speech.start() } }
                .onEnded { _ in
                    let text = speech.finish().trimmingCharacters(in: .whitespaces)
                    guard !text.isEmpty else { return }
                    session.draft = text
                    pendingSend = Task {
                        try? await Task.sleep(for: .seconds(1.2))
                        guard !Task.isCancelled else { return }
                        session.send()
                        pendingSend = nil
                    }
                })
            .onChange(of: speech.transcript) { _, t in if speech.listening { session.draft = t } }
            .accessibilityLabel("Hold to talk")
            .accessibilityAddTraits(.isButton)
    }
}

struct ReviewDiffSheet: View {
    @Bindable var doc: DocumentModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(doc.pendingChange?.files ?? [], id: \.path) { f in
                        VStack(alignment: .leading, spacing: 0) {
                            HStack { Text(f.path).font(Theme.mono(14, .semibold)); Spacer(); Text("+\(f.added) −\(f.removed)").font(Theme.mono(13)).foregroundStyle(Theme.muted) }
                                .padding(10).background(Theme.surfaceRaised)
                            HunkView(diff: f)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.separator.opacity(0.6)))
                    }
                }
                .padding(20)
            }
            .background(Theme.canvas)
            .navigationTitle(doc.branch)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Accept & commit") { Task { await doc.acceptAgentChange(summary: doc.agent.lastSummary, request: doc.agent.lastRequest); dismiss() } }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 480)
        #endif
    }
}

/// Wrapping row layout for chips.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? 400
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, w: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > maxW, x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            x += sz.width + spacing; rowH = max(rowH, sz.height); w = max(w, x)
        }
        return CGSize(width: min(maxW, w), height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
    }
}

/// A hairline along a scroll view's bottom edge, shown while there is more below (it isn't
/// scrolled to the end), so the list reads as separate from what sits under it.
private struct MoreBelowRule: ViewModifier {
    @State private var moreBelow = false

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Bool.self) { g in
                g.contentOffset.y + g.containerSize.height < g.contentSize.height + g.contentInsets.bottom - 2
            } action: { _, more in moreBelow = more }
            .overlay(alignment: .bottom) {
                Divider()
                    .opacity(moreBelow ? 1 : 0)
                    .animation(.easeOut(duration: 0.15), value: moreBelow)
                    .allowsHitTesting(false)
            }
    }
}
