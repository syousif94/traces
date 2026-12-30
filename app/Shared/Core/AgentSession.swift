import Foundation
import Observation

/// The agent panel's state. The loop itself runs in the Rust core on a background thread; events
/// stream back here as chips and text.
///
/// Two kinds: a board's own agent (one session per open board), and the manager (`AgentSession.manager`,
/// one for the app): the same chat on the home screen and in every board, acting on whichever board
/// the studio shows.
@Observable @MainActor
final class AgentSession {
    struct Item: Identifiable, Equatable {
        enum Kind: Equatable { case user, text, thinking, tool, error
            /// Something the agent asked with `ask_user`: the turn ended there, and the next message answers it.
            case question
        }
        let id: String
        var kind: Kind
        var text: String
        var name: String = ""
        var args: String = ""
        var chip: String = ""
        var running = false
        var ok = true
        /// Tool calls: the full arguments (pretty JSON), what the tool returned, and a snapshot it rendered
        /// (PNG; live only, not kept in the saved thread). Shown when the row is opened.
        var input: String = ""
        var result: String = ""
        var image: Data? = nil
        /// Thinking that is still streaming in.
        var live = false
        /// The model call that produced this text (or, with no text, this step's first tool call).
        var usage: Usage? = nil
        /// Errors: the HTTP status when Intelligram refused the call (401 signed out, 402 payment, 429 daily
        /// limit), so the row can offer Sign in or Manage account. 0 otherwise.
        var proxyStatus = 0
        /// A delegated chat's step: the id of the manager's `delegate` call it belongs under.
        var task: String? = nil
        /// Questions: answers to pick from.
        var options: [String] = []
    }

    /// What the manager keeps between chats (`Manager.state_json`).
    struct ManagerState: Equatable {
        struct Todo: Identifiable, Equatable {
            let id: Int
            var text: String
            var status: String
            var board: String?
            var chat: String?
        }
        struct Delegated: Identifiable, Equatable {
            var id: String { board + "/" + chat }
            var chat: String
            var board: String
            var title: String
            var model: String
            var status: String
            var summary: String
            var updated: Date
        }
        var todos: [Todo] = []
        var tasks: [Delegated] = []
        var log: [String] = []
        var notes = ""
        var openTodos: Int { todos.filter { $0.status != "done" }.count }
    }

    /// A saved thread, for the history menu.
    struct Chat: Identifiable, Hashable {
        let id: String
        let title: String
        let updated: Date
        var cost: Double?
        /// What was said in it (lowercased), for the chat list's search.
        var words = ""

        func matches(_ query: String) -> Bool {
            let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return q.isEmpty || title.lowercased().contains(q) || words.contains(q)
        }
    }

    /// The manager's session: one chat for the whole app.
    static let manager = AgentSession()
    let isManager: Bool
    private weak var ownDocument: DocumentModel?
    /// The board this session acts on: its own, or for the manager the one the studio shows.
    private var document: DocumentModel? { isManager ? AppRouter.shared.document : ownDocument }
    private var core: Manager?
    private(set) var managerState = ManagerState()
    /// Saved threads of this project, newest first (refreshed when the history menu opens and after each turn).
    private(set) var chats: [Chat] = []
    private var agent: Agent?
    var items: [Item] = []
    var running = false
    /// The chat this session is on (a thread's id in the board's `.traceworks/threads`).
    private(set) var threadID = ""
    /// Messages sent while a turn is running, until the agent takes them (with its next model call) or the
    /// turn ends (then they start the next one).
    private(set) var queued: [String] = []
    /// The turn that just ran finished by itself: not stopped, and without an error.
    private var endedCleanly = false
    private var stopAsked = false
    var draft = ""
    var lastSummary = ""
    var lastRequest = ""
    var provider: String
    /// Tokens and cost of every model call in this thread so far.
    private(set) var total = Usage()
    /// The last model call's usage, until the text or tool call it produced arrives.
    private var pendingUsage: Usage?

    /// The manager. Its chats, todos, log and notes live in Application Support/Traces/manager.
    private init() {
        isManager = true
        provider = AppSettings.shared.managerProvider
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Traces/manager", isDirectory: true)
        let m = Manager(dir: dir.path, config: AppSettings.shared.managerConfig)
        core = m
        restore(from: m.uiEventsJson())
        refreshChats()
        refreshState()
    }

    /// Which chat a board's session starts on.
    enum Start { case latest, new, saved(String) }

    /// A board's agent on one chat. A board can have several at once, each running its own chat
    /// (`DocumentModel.agent` is the one the panel shows).
    init(document: DocumentModel, chat: Start = .latest) {
        isManager = false
        ownDocument = document
        // Projects from before OpenRouter replaced the local OpenAI-compatible provider say "openai".
        let saved = document.project.settings().provider
        provider = saved == "openai" ? "openrouter" : saved
        let config = AppSettings.shared.modelConfig(provider: provider)
        let a: Agent
        switch chat {
        case .latest: a = Agent(project: document.project, config: config)
        case .new: a = Agent.withThread(project: document.project, config: config, id: nil)
        case .saved(let id): a = Agent.withThread(project: document.project, config: config, id: id)
        }
        agent = a
        threadID = a.threadId()
        restore(from: a.uiEventsJson())
        refreshChats()
        // A model call that was running when the app went away: carry on once the board is up.
        Task { @MainActor [weak self] in self?.resumeIfPending() }
    }

    var modelLabel: String { AppSettings.shared.label(provider: provider, model: isManager ? model : nil) }

    /// The model this session runs on.
    var model: String { isManager ? AppSettings.shared.managerModel(provider: provider) : AppSettings.shared.model(provider: provider) }

    func setModel(_ id: String) {
        let settings = AppSettings.shared
        if isManager { settings.setManagerModel(id, provider: provider); return }
        switch provider {
        case "openrouter": settings.openRouterModel = id
        case "aiproxy": settings.pickAIProxyModel(id)
        case "openai-api": settings.openAIModel = id
        default: settings.anthropicModel = id
        }
    }

    func setProvider(_ p: String) {
        provider = p
        if isManager { AppSettings.shared.managerProvider = p; return }
        AppSettings.shared.provider = p
        guard let doc = document else { return }
        var s = doc.project.settings()
        s.provider = p
        s.model = AppSettings.shared.model(provider: p)
        try? doc.project.saveSettings(settings: s)
    }

    private func restore(from json: String) {
        guard let arr = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]] else { return }
        for ev in arr { handle(ev, live: false) }
        if let lastUser = items.last(where: { $0.kind == .user }) { lastRequest = lastUser.text }
        lastSummary = items.last(where: { $0.kind == .text })?.text ?? ""
    }

    /// A new chat in this session. Not while a turn runs: a board starts another session for that
    /// (`DocumentModel.newChat`).
    func newThread() {
        guard !running else { return }
        agent?.startNewThread()
        core?.startNewThread()
        threadID = agent?.threadId() ?? ""
        clear()
        refreshChats()
    }

    private func clear() {
        items = []
        total = Usage()
        pendingUsage = nil
        lastSummary = ""
        lastRequest = ""
    }

    func refreshChats() {
        guard let json = core?.threadsJson() ?? agent?.threadsJson(),
              let arr = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]] else { return }
        chats = arr.compactMap { d in
            guard let id = d["id"] as? String, let title = d["title"] as? String else { return nil }
            let updated = Date(timeIntervalSince1970: (d["updated"] as? NSNumber)?.doubleValue ?? 0)
            return Chat(id: id, title: title, updated: updated, cost: (d["cost"] as? NSNumber)?.doubleValue, words: d["words"] as? String ?? "")
        }
    }

    /// Continue a saved thread.
    func open(_ chat: Chat) {
        guard !running, let json = core?.openThread(id: chat.id) ?? agent?.openThread(id: chat.id) else { return }
        threadID = agent?.threadId() ?? chat.id
        clear()
        restore(from: json)
        resumeIfPending()
    }

    /// Show the saved thread with this id (a notification pointed at it), unless a turn is running.
    func show(thread id: String) {
        guard !running else { return }
        if !chats.contains(where: { $0.id == id }) { refreshChats() }
        if let chat = chats.first(where: { $0.id == id }) { open(chat) }
    }

    // MARK: Messages sent while a turn runs

    /// Take a queued message back before the agent has read it.
    func unqueue(_ index: Int) {
        guard queued.indices.contains(index) else { return }
        let text = queued[index]
        guard let agent else { queued.remove(at: index); return }
        // What the turn hasn't taken yet, less this one.
        var left = agent.takeQueued()
        if let i = left.firstIndex(of: text) { left.remove(at: i) }
        for m in left { agent.queueMessage(text: m) }
        queued = left
    }

    /// The turn is over: what was still queued starts the next one, or goes back to the message box
    /// when the turn was stopped or failed.
    private func flushQueue() {
        let left = agent?.takeQueued() ?? queued
        queued = []
        guard !left.isEmpty else { return }
        let text = left.joined(separator: "\n\n")
        if endedCleanly {
            send(text)
        } else {
            draft = draft.isEmpty ? text : text + "\n" + draft
        }
    }

    /// Whether this chat's last model call (an Intelligram background request) was never finished here.
    var hasPendingStep: Bool { !running && (core?.pendingStep() ?? agent?.pendingStep() ?? false) }

    /// Carry on a turn whose model call was running when the app was closed or lost the server: AI
    /// Proxy finished the call meanwhile, so read its reply, run its tool calls and go on. Called when
    /// a chat is opened, when the app becomes active and from a notification. Does nothing while a
    /// turn is running (a suspended one picks itself up) or when there is nothing to pick up.
    func resumeIfPending() {
        guard provider == "aiproxy", AIProxy.shared.signedIn, hasPendingStep else { return }
        if let core {
            core.setConfig(config: AppSettings.shared.managerConfig)
            run { listener in (try? core.resumeTurn(host: AppManagerHost(), listener: listener)) != nil }
        } else if let agent, let host = document?.host {
            agent.setConfig(config: AppSettings.shared.modelConfig(provider: provider))
            agent.setModeler(config: AppSettings.shared.modelerConfig)
            run { listener in (try? agent.resumeTurn(host: host, listener: listener)) != nil }
        }
    }

    /// Runs a turn of the core off the main thread, with its events coming back here.
    private func run(_ turn: @escaping @Sendable (Listener) -> Bool) {
        running = true
        endedCleanly = false
        stopAsked = false
        let listener = Listener { [weak self] json in
            Task { @MainActor in
                guard let ev = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return }
                self?.handle(ev, live: true)
            }
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            let ok = turn(listener)
            await MainActor.run {
                guard let self else { return }
                self.endedCleanly = ok && !self.stopAsked
                self.endThinking()
                self.running = false
                self.nameThread()
                self.refreshChats()
                self.refreshState()
                self.document?.refreshGit()
                self.document?.refreshFiles()
                self.document?.refreshPending()
                // Another of the board's chats is on screen: its list shows this one has finished.
                if let doc = self.ownDocument, doc.agent !== self { doc.agent.refreshChats() }
                self.flushQueue()
            }
        }
    }

    func cancel() { stopAsked = true; agent?.cancel(); core?.cancel() }

    /// The agent asked something (`ask_user`) and is waiting: the next message is the answer.
    var awaitingAnswer: Bool { !running && items.last?.kind == .question }

    /// Names the chat once it has an answer: a few words from the device's own model (`OnDeviceAI`), kept
    /// with the thread, which the chat list and notifications then go by.
    private func nameThread() {
        guard let json = core?.untitledThread() ?? agent?.untitledThread(),
              let o = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String],
              let id = o["id"], let request = o["request"], let reply = o["reply"] else { return }
        let (core, agent) = (core, agent)
        Task { [weak self] in
            guard let title = await OnDeviceAI.chatTitle(request: request, reply: reply) else { return }
            // Off the main thread: it waits for a turn that has started meanwhile.
            await Task.detached {
                core?.setThreadTitle(id: id, title: title)
                agent?.setThreadTitle(id: id, title: title)
            }.value
            self?.refreshChats()
        }
    }

    func refreshState() {
        guard let json = core?.stateJson(), let o = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return }
        func s(_ d: [String: Any], _ k: String) -> String { d[k] as? String ?? "" }
        var st = ManagerState()
        st.todos = ((o["todos"] as? [[String: Any]]) ?? []).enumerated().map { i, d in
            ManagerState.Todo(id: i, text: s(d, "text"), status: s(d, "status"), board: d["board"] as? String, chat: d["chat"] as? String)
        }
        st.tasks = ((o["tasks"] as? [[String: Any]]) ?? []).map { d in
            ManagerState.Delegated(chat: s(d, "chat"), board: s(d, "board"), title: s(d, "title"), model: s(d, "model"), status: s(d, "status"),
                                   summary: s(d, "summary"), updated: Date(timeIntervalSince1970: (d["updated"] as? NSNumber)?.doubleValue ?? 0))
        }
        st.log = o["log"] as? [String] ?? []
        st.notes = o["notes"] as? String ?? ""
        if st != managerState { managerState = st }
    }

    /// Tell the manager a board's pending change was accepted or discarded (it can't see that itself).
    static func changeResolved(board: String, accepted: Bool) {
        guard AppSettings.shared.managerEnabled else { return }
        manager.core?.changeResolved(board: board, accepted: accepted)
        manager.refreshState()
    }

    /// What the app is showing, for the model: the open board's state, or the home screen.
    var boardContext: String { document.map(buildContext) ?? "home screen: no board is open" }

    func send(_ message: String? = nil) {
        let text = (message ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        let doc = document
        guard !text.isEmpty, isManager || (doc != nil && agent != nil) else { return }
        if running {
            // The agent gets it with its next model call; the turn carries on with it.
            if message == nil { draft = "" }
            queued.append(text)
            agent?.queueMessage(text: text)
            return
        }
        if provider == "aiproxy", !AIProxy.shared.signedIn {
            items.append(Item(id: UUID().uuidString, kind: .error, text: "Sign in to Traces AI to use the agent.", proxyStatus: 401))
            return
        }
        // Intelligram tells the user when a reply is ready and the app is away: ask the first time it is used.
        if provider == "aiproxy" { Push.shared.askOnce() }
        if message == nil || message == draft { draft = "" }
        lastRequest = text
        // The core saves the message with the thread but doesn't send it back as an event.
        items.append(Item(id: UUID().uuidString, kind: .user, text: text))
        doc?.flushTouchCommit()
        let context = boardContext
        if let core {
            core.setConfig(config: AppSettings.shared.managerConfig)
            run { listener in (try? core.runTurn(message: text, context: context, host: AppManagerHost(), listener: listener)) != nil }
        } else if let agent, let doc {
            agent.setConfig(config: AppSettings.shared.modelConfig(provider: provider))
            agent.setModeler(config: AppSettings.shared.modelerConfig)
            let host = doc.host!
            run { listener in (try? agent.runTurn(message: text, context: context, host: host, listener: listener)) != nil }
        }
    }

    private func handle(_ ev: [String: Any], live: Bool) {
        let type = ev["type"] as? String ?? ""
        let task = ev["task"] as? String
        let before = items.count
        defer { if task != nil, items.count > before { for i in before..<items.count { items[i].task = task } } }
        switch type {
        case "usage":
            let u = Self.usage(ev)
            total.add(u)
            // A call of the app's own (the summary of a long chat): its cost goes on its own row.
            if let id = ev["for"] as? String {
                if let i = items.lastIndex(where: { $0.id == id }) { items[i].usage = u }
                break
            }
            pendingUsage = u
            // The model searched the web on the way (OpenRouter ran it): a row with what it found.
            if u.searches > 0 {
                let pages = (ev["sources"] as? [[String: Any]] ?? []).map { "\($0["title"] as? String ?? "")\n\($0["url"] as? String ?? "")" }
                items.append(Item(id: UUID().uuidString, kind: .tool, text: "", name: "web search", chip: u.searchLabel ?? "",
                                  result: pages.joined(separator: "\n\n")))
            }
        case "thinking_delta":
            let piece = ev["text"] as? String ?? ""
            if let i = items.indices.last, items[i].kind == .thinking, items[i].live {
                items[i].text += piece
            } else if !piece.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                items.append(Item(id: UUID().uuidString, kind: .thinking, text: piece, live: true))
            }
        case "thinking":
            // The whole of one call's thinking: settles the live row, or (restoring a thread) adds it.
            let t = ev["text"] as? String ?? ""
            if let i = items.indices.last, items[i].kind == .thinking, items[i].live {
                items[i].text = t
                items[i].live = false
            } else {
                items.append(Item(id: UUID().uuidString, kind: .thinking, text: t))
            }
        case "user":
            // Live: a queued message the agent has just taken.
            let text = ev["text"] as? String ?? ""
            if live {
                endThinking()
                if let i = queued.firstIndex(of: text) { queued.remove(at: i) }
                lastRequest = text
            }
            items.append(Item(id: UUID().uuidString, kind: .user, text: text))
        case "text":
            let t = ev["text"] as? String ?? ""
            items.append(Item(id: UUID().uuidString, kind: .text, text: t, usage: pendingUsage))
            pendingUsage = nil
            if task == nil { lastSummary = t }
        case "question":
            let options = ev["options"] as? [String] ?? []
            let text = ev["text"] as? String ?? ""
            items.append(Item(id: ev["id"] as? String ?? UUID().uuidString, kind: .question, text: text.isEmpty ? "What would you like?" : text,
                              usage: pendingUsage, options: options))
            pendingUsage = nil
        case "tool_start":
            let id = ev["id"] as? String ?? UUID().uuidString
            items.append(Item(id: id, kind: .tool, text: "", name: ev["name"] as? String ?? "", args: ev["args"] as? String ?? "", running: live,
                              input: ev["input"] as? String ?? "", usage: pendingUsage))
            pendingUsage = nil
        case "tool_end":
            let id = ev["id"] as? String ?? ""
            if let i = items.lastIndex(where: { $0.id == id }) {
                items[i].running = false
                items[i].chip = ev["chip"] as? String ?? ""
                items[i].ok = ev["ok"] as? Bool ?? true
                items[i].result = ev["result"] as? String ?? ""
                items[i].image = (ev["image"] as? String).flatMap { Data(base64Encoded: $0) }
            }
            if live, let doc = document {
                doc.refreshPending()
                doc.refreshFiles()
            }
            if live, isManager, ["todo_write", "log_progress", "delegate", "update_agents_md", "create_board"].contains(ev["name"] as? String ?? "") {
                refreshState()
            }
        case "error":
            endThinking()
            let status = (ev["status"] as? NSNumber)?.intValue ?? 0
            if provider == "aiproxy", [401, 402, 429].contains(status) {
                // The server's own words ("Add a card…", "Daily limit reached…").
                let detail = ev["detail"] as? String ?? ""
                let text = status == 401 ? "You're signed out of Traces AI." : detail.isEmpty ? ev["message"] as? String ?? "error" : detail
                items.append(Item(id: UUID().uuidString, kind: .error, text: text, proxyStatus: status))
                // A revoked or invalid key: signed out.
                if live, status == 401 { AIProxy.shared.signOut() }
            } else {
                items.append(Item(id: UUID().uuidString, kind: .error, text: ev["message"] as? String ?? "error"))
            }
        case "done":
            endThinking()
            if let s = ev["summary"] as? String, !s.isEmpty { lastSummary = s }
        default:
            break
        }
    }

    /// A call that failed or was stopped leaves its thinking as it got.
    private func endThinking() {
        if let i = items.indices.last, items[i].kind == .thinking, items[i].live {
            items[i].live = false
            if items[i].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { items.remove(at: i) }
        }
    }

    /// A `usage` event from the core: the server's own cost when it reports one (OpenRouter),
    /// else Claude list prices or OpenRouter's listed price for the model.
    private static func usage(_ ev: [String: Any]) -> Usage {
        func n(_ k: String) -> Int { (ev[k] as? NSNumber)?.intValue ?? 0 }
        var u = Usage(input: n("input"), output: n("output"), cacheRead: n("cache_read"), cacheWrite: n("cache_write"))
        let model = ev["model"] as? String ?? ""
        let price = AppSettings.shared.openRouterInfo(model)?.price ?? Price.claude(model)
        u.cost = (ev["cost"] as? NSNumber)?.doubleValue ?? price?.cost(u)
        u.searches = (ev["searches"] as? NSNumber)?.intValue ?? 0
        u.searchCost = (ev["search_cost"] as? NSNumber)?.doubleValue
        return u
    }

    private func buildContext(_ doc: DocumentModel) -> String {
        var lines: [String] = []
        lines.append("project: \(doc.name) (branch \(doc.branch))")
        lines.append("open file: \(doc.openFile)")
        for s in doc.selected {
            guard let c = doc.circuit.component(named: s) else { continue }
            let lcsc = c.supplierPart.map { ", LCSC \($0)" } ?? ""
            lines.append("selected: \(s) \(c.displayPart)\(lcsc) at (\(fmt(Double(c.center.x))), \(fmt(Double(c.center.y)))) mm, rotation \(fmt(c.rotation))°, \(c.layer.rawValue)")
        }
        lines.append("board: \(fmt(Double(doc.circuit.boardSize.width))) × \(fmt(Double(doc.circuit.boardSize.height))) mm, \(doc.circuit.components.count) components")
        if doc.circuit.boards.count > 1 {
            for b in doc.circuit.boards {
                let on = b.isMounted ? ", mounted \(fmt(b.gap)) mm \(b.faceDown ? "face down " : "")over its carrier" : ""
                lines.append("  board \(b.name): \(fmt(Double(b.size.width))) × \(fmt(Double(b.size.height))) mm at (\(fmt(Double(b.center.x))), \(fmt(Double(b.center.y))))\(on)")
            }
        }
        let rc = doc.routedCounts
        lines.append("routing: \(rc.routed) routed, \(rc.unrouted) unrouted")
        lines.append("DRC: \(doc.drcErrors) errors, \(doc.drcWarnings) warnings")
        for v in doc.violations.filter(\.isError).prefix(5) { lines.append("  - \(v.message)") }
        let errs = doc.compileErrors.filter { $0.type == "compile_error" }
        if errs.isEmpty { lines.append("last compile: ok") }
        for e in errs.prefix(5) { lines.append("compile error: \(e.message)") }
        if doc.pendingChange != nil { lines.append("an earlier agent change is still pending review on this branch; continue on it") }
        return lines.joined(separator: "\n")
    }

    private final class Listener: AgentListener, @unchecked Sendable {
        let f: @Sendable (String) -> Void
        init(_ f: @escaping @Sendable (String) -> Void) { self.f = f }
        func onEvent(eventJson: String) { f(eventJson) }
    }
}
