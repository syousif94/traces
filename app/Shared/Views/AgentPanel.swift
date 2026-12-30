import SwiftUI

struct AgentPanel: View {
    @Environment(\.palette) private var palette

    @Bindable var doc: DocumentModel
    var compact = false
    /// A short panel: the message box is one row (no model menu), so the panel still fits its height.
    var tight = false
    var onClose: (() -> Void)?
    var closeSymbol = "xmark"
    var openSettings: (() -> Void)?
    /// Room kept on the right for a camera that the panel runs past (`StudioWorkspace.cameraStrip`),
    /// so the input stays out from under it.
    var cameraClearance: CGFloat = 0
    @State private var speech = SpeechInput()
    @State private var pendingSend: Task<Void, Never>?
    /// The mic button is down: when, and whether it was already listening.
    @State private var micPress: (began: Date, wasActive: Bool)?
    @State private var showDiff = false
    @State private var showManage = false
    @State private var showManagerState = false
    /// Tool and thinking rows that are open.
    @State private var expanded: Set<String> = []
    private var session: AgentSession { doc.agent }

    var body: some View {
        // The list of chats and a chat are two pages: opening one pushes it in from the right, back
        // slides the list in again from the left. Both fill the panel: the header's buttons and the
        // message box float over them on glass, and what is said scrolls under both to the panel's edges.
        ZStack {
            if session.items.isEmpty && doc.pendingChange == nil {
                ScrollView { emptyState.padding(.horizontal, 16).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading) }
                    .transition(.move(edge: .leading).combined(with: .opacity))
            } else {
                transcript.transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.snappy(duration: 0.3), value: session.items.isEmpty)
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .safeAreaInset(edge: .bottom, spacing: 0) { input }
        .sheet(isPresented: $showDiff) { ReviewDiffSheet(doc: doc) }
        .sheet(isPresented: $showManage) { AIProxyAccountSheet() }
        .sheet(isPresented: $showManagerState) { ManagerStateSheet(session: session) }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: compact ? 8 : 10) {
                    ForEach(visibleItems) { row($0) }
                    if session.running, session.items.last?.live != true {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Working…").foregroundStyle(Theme.muted) }
                            .font(.callout).id("running")
                    }
                    if let change = doc.pendingChange, !session.running { diffCard(change).id("diff") }
                    ForEach(Array(session.queued.enumerated()), id: \.offset) { i, text in queuedRow(i, text) }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
            #if os(iOS)
            // A tap on the messages puts the keyboard away (taps on rows still work).
            .simultaneousGesture(TapGesture().onEnded {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            })
            #endif
            .onChange(of: session.items.count) { _, _ in withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
            .onChange(of: session.queued.count) { _, _ in withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
            // Streaming thinking grows the last row: keep it in view.
            .onChange(of: session.items.last?.live == true ? session.items.last?.text.count : nil) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: doc.pendingChange?.added) { _, _ in withAnimation { proxy.scrollTo("bottom", anchor: .bottom) } }
        }
    }

    /// As in Nurby: "Chat", with a back chevron to the project's list of chats while one is open;
    /// the cost, new chat and settings on the right. An empty chat is the list, so it has neither
    /// button. The model is chosen in the message box.
    private var header: some View {
        let inChat = !session.items.isEmpty
        // One bar across the top, floating over the chat.
        return HStack(spacing: 6) {
            if inChat {
                Button { doc.newChat() } label: { HeaderIcon(symbol: "chevron.left") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("All chats")
            }
            Text("Chat").font(.headline).padding(.leading, inChat ? 4 : 12)
            Spacer(minLength: 4)
            Group {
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
                    Button { doc.newChat() } label: { HeaderIcon(symbol: "square.and.pencil") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("New chat")
                }
                if let openSettings {
                    Button(action: openSettings) { HeaderIcon(symbol: "gearshape") }.buttonStyle(.plain).accessibilityLabel("Settings")
                }
                if let onClose {
                    Button(action: onClose) { HeaderIcon(symbol: closeSymbol) }.buttonStyle(.plain).accessibilityLabel("Hide chat")
                }
            }
        }
        .frame(minHeight: 34)
        .padding(4)
        .glassEffect(in: .capsule)
        .tint(.primary)
        .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 4)
        // Docked along the bottom, the header and the margin around it drag up and down to resize the panels.
        .dockGrip()
        .onAppear { session.refreshChats() }
    }

    private func subtitle(_ c: AgentSession.Chat) -> String {
        let when = c.updated.formatted(.relative(presentation: .named))
        return when + (c.cost.map { " · " + Usage.dollars($0) } ?? "")
    }

    /// The model the agent runs on, in the message box; a tap opens Settings, where the provider and model
    /// are chosen.
    @ViewBuilder private var modelMenu: some View {
        let label = HStack(spacing: 4) {
            if session.provider == "aiproxy", AIProxy.shared.isTest { AIProxyTestBadge() }
            Text(session.modelLabel).lineLimit(1)
            if openSettings != nil { Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)) }
        }
        .font(.footnote.weight(.medium)).foregroundStyle(.primary)
        .padding(.horizontal, 12).frame(height: 32)
        .background(.primary.opacity(0.08), in: .capsule)
        .contentShape(.capsule)
        if let openSettings {
            Button(action: openSettings) { label }
                .buttonStyle(.plain).fixedSize()
                .accessibilityLabel("Model").accessibilityValue(session.modelLabel).accessibilityHint("Opens Settings")
        } else {
            label.fixedSize().accessibilityLabel("Model").accessibilityValue(session.modelLabel)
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
                    Button { doc.openChat(c) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "bubble.left").font(.system(size: 14)).foregroundStyle(.secondary).frame(width: 20)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(c.title).font(.subheadline).lineLimit(1)
                                Text(subtitle(c)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            // A chat whose turn is still running behind this list.
                            if doc.runningChats.contains(c.id) { ProgressView().controlSize(.small).accessibilityLabel("Working") }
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

    /// Intelligram refusals: signed out → Sign in (in Settings); payment or the daily limit → Manage account.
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
            toolRow(i)
        case .question:
            questionRow(i)
        }
    }

    /// A message sent while the agent works: it waits here, faint, until the agent takes it with its next
    /// step. The cross takes it back.
    private func queuedRow(_ index: Int, _ text: String) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Spacer(minLength: 40)
            Button { session.unqueue(index) } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 16)).foregroundStyle(.secondary)
                    .frame(width: 28, height: 28).contentShape(.rect)
            }
            .buttonStyle(.plain).accessibilityLabel("Don't send")
            VStack(alignment: .trailing, spacing: 3) {
                Text(text).padding(.horizontal, 16).padding(.vertical, 12)
                    .background(Theme.userBubble.opacity(0.45), in: RoundedRectangle(cornerRadius: 18, style: .continuous)).foregroundStyle(.white)
                Text("Queued").font(.caption2).foregroundStyle(.secondary).padding(.trailing, 6)
            }
        }
    }

    /// Something the agent asked: the question on a card, with its answers as buttons while it is the one being
    /// waited on (typing in the message box answers it too). As in Nurby.
    private func questionRow(_ i: AgentSession.Item) -> some View {
        let current = session.awaitingAnswer && session.items.last?.id == i.id
        return VStack(alignment: .leading, spacing: 8) {
            Label("Question", systemImage: "questionmark.bubble.fill")
                .font(.caption.weight(.semibold)).foregroundStyle(palette.accent)
            Text(.init(i.text)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
            if current {
                ForEach(i.options, id: \.self) { option in
                    Button { session.send(option) } label: {
                        Text(option).font(.subheadline.weight(.medium)).multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12).padding(.vertical, 9)
                            .background(palette.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
                Text(i.options.isEmpty ? "Type your answer below." : "Or type your own answer below.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let u = i.usage { usageLine(u) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contextMenu { copyButton(i.text) }
    }

    /// A tool call, as in Nurby: one quiet line (the call, then how it went and what the step cost)
    /// that taps open to its arguments, its result and any picture it made.
    private func toolRow(_ i: AgentSession.Item) -> some View {
        let open = expanded.contains(i.id)
        let hasDetail = !i.input.isEmpty || !i.result.isEmpty || i.image != nil
        let call = "\(i.name)\(i.args.isEmpty ? "" : " " + i.args)"
        return VStack(alignment: .leading, spacing: 6) {
            Button { toggle(i.id) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Label(call, systemImage: i.ok ? "gearshape" : "exclamationmark.triangle")
                        .font(.caption.monospaced())
                        .foregroundStyle(i.ok ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.danger))
                        .lineLimit(open ? nil : 3)
                        .multilineTextAlignment(.leading)
                    if hasDetail {
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                    Spacer(minLength: 4)
                    if i.running {
                        ProgressView().controlSize(.mini)
                    } else if !i.chip.isEmpty {
                        Text(i.chip).font(.caption2.monospacedDigit()).foregroundStyle(chipColor(i)).lineLimit(1)
                    }
                    if let u = i.usage { usageLine(u) }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!hasDetail)
            .contextMenu {
                copyButton(call, "Copy Call")
                if !i.input.isEmpty, i.input != "{}" { copyButton(i.input, "Copy Arguments") }
                if !i.result.isEmpty { copyButton(i.result, i.ok ? "Copy Result" : "Copy Error") }
            }
            if open {
                Group {
                    if let data = i.image, let img = Self.image(data) {
                        img.resizable().scaledToFit().frame(maxHeight: 260)
                            .clipShape(.rect(cornerRadius: 12, style: .continuous))
                    }
                    if !i.input.isEmpty, i.input != "{}" { detailBlock("Arguments", i.input) }
                    if !i.result.isEmpty { detailBlock(i.ok ? "Result" : "Error", i.result) }
                }
                .padding(.leading, 20)
            }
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
        // One layout that changes, so the field keeps its focus when the keyboard makes the panel short.
        let layout = tight ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
        return layout {
            TextField(speech.listening ? "Listening…" : session.awaitingAnswer ? "Answer the question…" : (doc.pendingChange != nil ? "Ask for a follow-up…" : "Ask, or tap the mic to talk…"), text: Binding(get: { session.draft }, set: { session.draft = $0 }), axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1...(tight ? 2 : 5))
                .padding(.horizontal, 10).padding(.top, tight ? 0 : 6)
                .onSubmit { session.send() }
            HStack(spacing: 8) {
                if !tight {
                    modelMenu
                    Spacer(minLength: 0)
                }
                if pendingSend != nil {
                    Button("Cancel") { pendingSend?.cancel(); pendingSend = nil }.font(.callout).buttonStyle(.plain).foregroundStyle(palette.accent)
                }
                micButton
                if session.running {
                    Button { session.cancel() } label: { Image(systemName: "stop.fill").frame(width: 40, height: 40) }
                        .buttonStyle(.plain).background(Color.primary.opacity(0.07), in: .circle)
                        .accessibilityLabel("Stop the agent")
                }
                // While the agent works, a message is queued for its next step.
                if !session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button { session.send() } label: { Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold)).frame(width: 40, height: 40) }
                        .buttonStyle(.plain).foregroundStyle(Theme.onAccent)
                        .background(palette.accent, in: .circle)
                        .accessibilityLabel(session.running ? "Send when the agent is ready" : "Send")
                }
            }
        }
        .padding(8)
        // Floats over the chat on its own glass.
        .glassEffect(in: .rect(cornerRadius: Theme.composerRadius))
        .padding(.horizontal, 12).padding(.bottom, 12).padding(.top, 4)
        .padding(.trailing, cameraClearance)
        .alert("Speech", isPresented: Binding(get: { speech.error != nil }, set: { if !$0 { speech.error = nil } })) {} message: { Text(speech.error ?? "") }
    }

    /// Talk to the agent: a tap starts listening and another tap ends it; holding the button listens
    /// until it is let go. The transcript shows in the input for a second before sending.
    private var micButton: some View {
        Image(systemName: speech.active ? "waveform" : "mic")
            .font(.system(size: 17, weight: .semibold))
            .frame(width: 40, height: 40)
            .foregroundStyle(speech.active ? Theme.onAccent : Color.primary)
            .background(speech.active ? palette.accent : Color.primary.opacity(0.07), in: .circle)
            .contentShape(.circle)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard micPress == nil else { return }
                    micPress = (Date(), speech.active)
                    if !speech.active { speech.start() }
                }
                .onEnded { _ in
                    guard let press = micPress else { return }
                    micPress = nil
                    // A tap that started it leaves it listening; a second tap, or letting go after a hold, ends it.
                    guard press.wasActive || Date().timeIntervalSince(press.began) > 0.5 else { return }
                    endSpeech()
                })
            .onChange(of: speech.transcript) { _, t in if speech.listening { session.draft = t } }
            .accessibilityLabel(speech.active ? "Stop listening" : "Talk")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if speech.active { endSpeech() } else { speech.start() } }
    }

    private func endSpeech() {
        let text = speech.finish().trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        session.draft = text
        pendingSend = Task {
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            session.send()
            pendingSend = nil
        }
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
