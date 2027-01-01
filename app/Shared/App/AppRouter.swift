import Foundation
#if os(macOS)
import SwiftUI
#endif

/// What the manager needs of the app outside any one board: the library, the open boards and a
/// way to open or switch to one. `RootView` fills it in.
@MainActor
final class AppRouter {
    static let shared = AppRouter()
    var store: ProjectStore?
    /// Every open board: one on iOS; on the Mac one per window showing one (and any `parked`).
    private(set) var documents: [DocumentModel] = []
    /// The board in front: on the Mac the one whose window was active last.
    weak var document: DocumentModel?
    /// Open a board folder in the studio (security-scoped? new?), or bring it to the front when it
    /// is open already. Nothing back: it couldn't be opened.
    var open: ((URL, Bool, Bool) -> DocumentModel?)?

    #if os(macOS)
    /// Opens windows from outside any view; every window hands over its own as it
    /// appears or opens a board, so it doesn't depend on a window that has since closed.
    var openWindow: OpenWindowAction?
    private var launched = false

    /// The one library every window's start page shows.
    var library: ProjectStore {
        if let store { return store }
        let s = ProjectStore()
        store = s
        return s
    }

    /// Windows on their start page, the one used last at the end, each with a way to show a board in it.
    private var startPages: [(id: UUID, show: (DocumentModel) -> Void)] = []
    /// Brings forward the window showing a board. (Asking SwiftUI for the window by its value misses
    /// one that has only just taken the board, and makes a second.)
    private var raise: [ObjectIdentifier: () -> Void] = [:]
    /// Boards whose window went back to the start page in the middle of an agent turn: they stay
    /// open, in no window, until the turn is done.
    private var parked: Set<ObjectIdentifier> = []

    func offer(_ id: UUID, show: @escaping (DocumentModel) -> Void) {
        withdraw(id)
        startPages.append((id, show))
    }

    func withdraw(_ id: UUID) { startPages.removeAll { $0.id == id } }

    /// A window shows `doc` now; `raise` brings that window forward.
    func shown(_ doc: DocumentModel, raise: @escaping () -> Void) { self.raise[ObjectIdentifier(doc)] = raise }

    /// Whether a window shows the board at `url`.
    func isShown(_ url: URL) -> Bool {
        document(at: url).map { !parked.contains(ObjectIdentifier($0)) } ?? false
    }

    /// Once per run, from the first window up: the library, the agent API, updates and the command line's boards.
    func launch(openWindow: OpenWindowAction) {
        self.openWindow = openWindow
        guard !launched else { return }
        launched = true
        let store = library
        open = { [unowned self] url, scoped, new in try? openBoard(url, scoped: scoped, new: new) }
        if AppSettings.shared.agentAPIEnabled { AgentAPI.shared.start() }
        Updater.shared.start()
        // Traces AI: today's status, and the key's device for the account page when the server has another.
        Task { await AIProxy.shared.refreshStatus() }
        // UI-test / demo hook: open project folders given on the command line (`-open` can be given
        // more than once: the first takes the start page, the others get a window each).
        let args = CommandLine.arguments
        let folders = args.indices.filter { args[$0] == "-open" && $0 + 1 < args.count }.map { args[$0 + 1] }
        if !folders.isEmpty {
            for f in folders { _ = try? openBoard(URL(fileURLWithPath: f), scoped: false) }
        } else if args.contains("-openFirst"), let first = store.items.first {
            _ = try? openBoard(first.url, scoped: false)
        } else if args.contains("-newFromTemplate"), let t = store.demoTemplate {
            if let u = try? store.create(from: t, name: "esp32-s3-devboard") { _ = try? openBoard(u, scoped: false, new: true) }
        }
        ready()
    }

    /// Opens the board at `url`, or brings the window that shows it forward. It goes in the window
    /// that asked (`show`), else in one that is on its start page, else (or with `newWindow`) in a new one.
    @discardableResult
    func openBoard(_ url: URL, scoped: Bool, prompt: String? = nil, new: Bool = false, newWindow: Bool = false,
                   in show: ((DocumentModel) -> Void)? = nil) throws -> DocumentModel {
        let shown = isShown(url)
        let d: DocumentModel
        if let open = document(at: url) {
            if scoped { url.stopAccessingSecurityScopedResource() }
            d = open
        } else {
            d = try DocumentModel(url: url, securityScoped: scoped)
            // New boards start on the schematic, with the chat open.
            if new { d.viewMode = .schematic; d.opensOnChat = true }
        }
        add(d)
        if !shown, let show = show ?? (newWindow ? nil : startPages.last?.show) { show(d) }
        else if shown, let raise = raise[ObjectIdentifier(d)] { raise() }
        else { openWindow?(id: ProjectWindow.id, value: d.url.standardizedFileURL) }
        if let prompt, !prompt.isEmpty { d.agent.send(prompt) }
        return d
    }

    /// `doc`'s window went back to the start page: it closes, once its agent has finished any turn
    /// it is in (opening it meanwhile shows it again, the turn still running).
    func leave(_ doc: DocumentModel) {
        raise[ObjectIdentifier(doc)] = nil
        guard doc.agentBusy else { close(doc); return }
        let id = ObjectIdentifier(doc)
        parked.insert(id)
        Task {
            while parked.contains(id), doc.agentBusy { try? await Task.sleep(for: .seconds(1)) }
            if parked.contains(id) { close(doc) }
        }
    }

    func close(_ doc: DocumentModel) {
        raise[ObjectIdentifier(doc)] = nil
        parked.remove(ObjectIdentifier(doc))
        doc.close()
        remove(doc)
        store?.reload()
    }
    #endif

    func document(at url: URL) -> DocumentModel? {
        let path = url.standardizedFileURL.path
        return documents.first { $0.url.standardizedFileURL.path == path }
    }

    /// `doc` was opened; it is now the one in front.
    func add(_ doc: DocumentModel) {
        if !documents.contains(where: { $0 === doc }) { documents.append(doc) }
        #if os(macOS)
        parked.remove(ObjectIdentifier(doc))
        #endif
        front(doc)
    }

    func front(_ doc: DocumentModel) {
        document = doc
        lastBoard = doc.name
    }

    /// `doc` was closed: the board opened before it, if any, is in front again.
    func remove(_ doc: DocumentModel) {
        documents.removeAll { $0 === doc }
        guard document == nil || document === doc else { return }
        document = documents.last
        lastBoard = document?.name
    }

    // MARK: Intelligram background requests

    /// The board that was open last (its name), to carry on its chat after a relaunch.
    var lastBoard: String? {
        get { UserDefaults.standard.string(forKey: "lastOpenBoard") }
        set { UserDefaults.standard.set(newValue, forKey: "lastOpenBoard") }
    }
    /// A notification tapped before the app's first screen was up.
    private var launchReference: String?

    private func show(board name: String) -> DocumentModel? {
        store?.reload()
        // Not one whose files are still in iCloud: opening it would wait for them.
        guard let item = store?.items.first(where: { $0.name == name }), CloudSync.isHere(item.url) else { return nil }
        let scoped = item.external && item.url.startAccessingSecurityScopedResource()
        return open?(item.url, scoped, false)
    }

    /// The first screen is up: open what a tapped notification pointed to, else carry on unfinished work.
    func ready() {
        if let r = launchReference {
            launchReference = nil
            open(reference: r)
        } else {
            resumePending()
        }
    }

    /// At launch and whenever the app becomes active: a chat whose model call was still running
    /// when the app went away carries on from the reply Intelligram kept. With no board open, the one
    /// that was open last comes back first, since the reply's tool calls act on it.
    func resumePending() {
        guard open != nil, AIProxy.shared.signedIn else { return }
        if AppSettings.shared.managerEnabled {
            let manager = AgentSession.manager
            guard manager.hasPendingStep else { return }
            if document == nil, let last = lastBoard { _ = show(board: last) }
            manager.resumeIfPending()
        } else if !documents.isEmpty {
            for d in documents { d.agent.resumeIfPending() }
        } else if let last = lastBoard, let item = store?.items.first(where: { $0.name == last }), aiproxyPendingIn(projectPath: item.url.path) {
            // Its own chat picks the step up as it opens.
            _ = show(board: last)
        }
    }

    /// A notification's `aiproxy.ref` was tapped: show that board and chat, and carry on.
    func open(reference: String) {
        guard open != nil else { launchReference = reference; return }
        guard let r = aiproxyParseRef(reference: reference) else { return }
        let managed = AppSettings.shared.managerEnabled
        if r.manager {
            guard managed else { return }
            AgentSession.manager.show(thread: r.thread)
            resumePending()
            document?.showAgentPanel = true
        } else if let doc = show(board: r.board) {
            doc.showAgentPanel = true
            if managed { resumePending() } else {
                doc.openChat(id: r.thread)
                doc.agent.resumeIfPending()
            }
        }
    }

    /// Whether the chat a notification points to is on screen and working (so it needn't be shown).
    /// A chat that was waiting for exactly this is started first.
    func attached(reference: String) -> Bool {
        guard let r = aiproxyParseRef(reference: reference) else { return false }
        let managed = AppSettings.shared.managerEnabled
        let session: AgentSession? = r.manager ? (managed ? .manager : nil) : (managed ? nil : documents.first { $0.name == r.board }?.agent)
        guard let session else { return false }
        if r.manager { resumePending() } else { session.resumeIfPending() }
        return session.running
    }
}

/// The Swift side of `ManagerHost`: called by the Rust core on its own thread during a manager turn.
/// Each call hops to the main actor and blocks the calling thread until it is done.
final class AppManagerHost: ManagerHost, @unchecked Sendable {
    private func blocking<T: Sendable>(_ fallback: T, _ work: @escaping @MainActor () async -> T) -> T {
        precondition(!Thread.isMainThread, "ManagerHost must not be called on the main thread")
        let box = Box(fallback)
        let sem = DispatchSemaphore(value: 0)
        Task { @MainActor in
            box.value = await work()
            sem.signal()
        }
        sem.wait()
        return box.value
    }

    func boardsJson() -> String {
        blocking("[]") {
            let router = AppRouter.shared
            router.store?.reload()
            let open = Set(router.documents.map { $0.url.standardizedFileURL.path })
            let list: [[String: Any]] = (router.store?.items ?? []).map {
                ["name": $0.name, "path": $0.url.path, "modified": Int($0.modified.timeIntervalSince1970), "open": open.contains($0.url.standardizedFileURL.path)]
            }
            return (try? JSONSerialization.data(withJSONObject: list)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        }
    }

    func openBoard(name: String) -> String? {
        blocking("the app isn't ready") {
            let router = AppRouter.shared
            router.store?.reload()
            guard let item = router.store?.items.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                return "no board called \(name); list_boards names them"
            }
            return await Self.show(item.url, scoped: item.external, new: false)
        }
    }

    func createBoard(name: String) -> String {
        func json(_ o: [String: String]) -> String { (try? JSONSerialization.data(withJSONObject: o)).map { String(decoding: $0, as: UTF8.self) } ?? "{}" }
        return blocking(json(["error": "the app isn't ready"])) {
            guard let store = AppRouter.shared.store, let template = store.blankTemplate else { return json(["error": "no board template in the app"]) }
            do {
                let url = try store.create(from: template, name: name)
                if let why = await Self.show(url, scoped: false, new: true) { return json(["error": why]) }
                return json(["name": url.lastPathComponent])
            } catch { return json(["error": error.localizedDescription]) }
        }
    }

    /// Open the board at `url` (or bring its window forward) and wait until its engine has compiled it (a few
    /// seconds at most), so the tools that follow see the board.
    @MainActor private static func show(_ url: URL, scoped: Bool, new: Bool) async -> String? {
        let scoped = scoped && url.startAccessingSecurityScopedResource()
        guard let doc = AppRouter.shared.open?(url, scoped, new) else { return "couldn't open \(url.lastPathComponent)" }
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline, !doc.engineReady || doc.compiling || (doc.compileMs == nil && doc.compileErrors.isEmpty) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    func project() -> Project? { blocking(nil) { AppRouter.shared.document?.project } }

    func engine() -> EngineHost? { blocking(nil) { AppRouter.shared.document?.host } }

    func boardContext() -> String { blocking("") { AgentSession.manager.boardContext } }

    func modelsJson() -> String {
        blocking("[]") {
            let list: [[String: Any]] = AppSettings.shared.workerModels.map { m in
                var o: [String: Any] = ["id": m.id, "name": m.name, "vision": m.vision]
                if let p = m.price { o["input"] = p.input; o["output"] = p.output }
                return o
            }
            return (try? JSONSerialization.data(withJSONObject: list)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        }
    }

    func modelConfig(id: String) -> ModelConfig? {
        blocking(nil) {
            let settings = AppSettings.shared
            if !id.isEmpty { return settings.modelConfig(worker: id) }
            // The open board's own model, as its agent would use it with the manager off.
            guard let doc = AppRouter.shared.document else { return nil }
            let saved = doc.project.settings().provider
            let provider = saved == "openai" ? "openrouter" : saved
            return settings.hasKey(provider) ? settings.modelConfig(provider: provider) : nil
        }
    }
}

private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ v: T) { value = v }
}
