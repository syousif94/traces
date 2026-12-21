import SwiftUI

struct TracesApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    var body: some Scene {
        #if os(macOS)
        // The projects window, then a window for each open board.
        Window("Projects", id: SceneID.library) {
            RootView().frame(minWidth: 1100, minHeight: 680)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1600, height: 1000)
        .commands { TracesCommands() }

        WindowGroup(id: SceneID.board, for: URL.self) { $url in
            BoardWindow(url: url).frame(minWidth: 1100, minHeight: 680)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1600, height: 1000)
        #else
        WindowGroup { RootView() }
        #endif
        #if os(macOS)
        // Settings is a window of its own on the Mac (⌘,).
        Settings { SettingsWindow() }
            .windowResizability(.contentSize)
        #endif
    }
}

#if os(macOS)
enum SceneID {
    static let library = "library"
    static let board = "board"
}

/// One board's window on the Mac. The board is opened by `RootView.openProject`, which keeps it in
/// `AppRouter.documents` and opens this window for its folder; closing the window closes the board.
struct BoardWindow: View {
    let url: URL?
    @State private var doc: DocumentModel?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.appearsActive) private var active

    var body: some View {
        ZStack {
            EngineHostView()
            if let doc {
                StudioWorkspace(doc: doc, onClose: { openWindow(id: SceneID.library) })
            }
        }
        .navigationTitle(doc?.name ?? "Traces")
        .onAppear(perform: load)
        .onDisappear(perform: close)
        .onChange(of: active) { _, on in
            if on, let doc { AppRouter.shared.front(doc) }
        }
    }

    private func load() {
        guard doc == nil else { return }
        let router = AppRouter.shared
        // Not in the router: a window macOS brought back from the last run. Open its board again.
        guard let url, let d = router.document(at: url) ?? (try? DocumentModel(url: url)) else {
            dismissWindow()
            return
        }
        router.add(d)
        doc = d
    }

    private func close() {
        guard let closing = doc else { return }
        doc = nil
        closing.close()
        AppRouter.shared.remove(closing)
        AppRouter.shared.store?.reload()
    }
}
#endif

struct RootView: View {
    @State private var store = ProjectStore()
    @State private var doc: DocumentModel?
    @State private var error: String?

    /// The studio is showing. Closing turns this off first and lets the slide out finish
    /// before the document itself is closed (`finishClose`).
    @State private var presented = false
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        // On iOS the studio slides in over the start page like a navigation push (and back out),
        // without a navigation stack: a pushed screen keeps the hidden status bar's safe area
        // (a strip down the side on the iPhone Duo), so the studio would stop short of the edge.
        ZStack {
            EngineHostView()
            if presented, let doc {
                workspace(doc).id(doc.url)
                    // Slide as one piece: without it the dock's panels land in place a few frames
                    // ahead of the rest as the studio slides in.
                    .geometryGroup()
                    .transition(.move(edge: .trailing))
                    .zIndex(1)
            } else {
                start
                    .transition(.pushedAside)
            }
        }
        .alert("Couldn't open project", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {} message: { Text(error ?? "") }
        .task {
            AppRouter.shared.store = store
            AppRouter.shared.open = { url, scoped, new in openProject(url, scoped: scoped, new: new) }
            #if os(macOS)
            if AppSettings.shared.agentAPIEnabled { AgentAPI.shared.start() }
            Updater.shared.start()
            #endif
            // UI-test / demo hook: open a project folder given on the command line.
            // (On the Mac `-open` can be given more than once: each board gets its window.)
            let args = CommandLine.arguments
            let folders = args.indices.filter { args[$0] == "-open" && $0 + 1 < args.count }.map { args[$0 + 1] }
            if !folders.isEmpty {
                for f in folders { openProject(URL(fileURLWithPath: f), scoped: false) }
            } else if CommandLine.arguments.contains("-openFirst"), let first = store.items.first {
                openProject(first.url, scoped: false)
            } else if CommandLine.arguments.contains("-newFromTemplate"), let t = store.demoTemplate {
                if let u = try? store.create(from: t, name: "esp32-s3-devboard") { openProject(u, scoped: false, new: true) }
            }
            AppRouter.shared.ready()
        }
        // Back from the background: a model call AI Proxy finished meanwhile is picked up.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { AppRouter.shared.resumePending() }
        }
    }

    private var start: some View {
        StartView(store: store) { url, scoped, prompt, new in openProject(url, scoped: scoped, prompt: prompt, new: new) }
    }

    /// The same Nurby-style studio on Mac, iPad and iPhone; it adapts to the window's shape.
    /// (On the Mac it is in the board's own window, `BoardWindow`; this one keeps the start page.)
    private func workspace(_ doc: DocumentModel) -> some View {
        StudioWorkspace(doc: doc, onClose: close)
    }

    @discardableResult
    private func openProject(_ url: URL, scoped: Bool, prompt: String? = nil, new: Bool = false) -> DocumentModel? {
        let router = AppRouter.shared
        // Open already: show it again (the Mac brings its window forward).
        if let d = router.document(at: url) {
            if scoped { url.stopAccessingSecurityScopedResource() }
            router.front(d)
            show(d)
            if let prompt, !prompt.isEmpty { d.agent.send(prompt) }
            return d
        }
        do {
            let d = try DocumentModel(url: url, securityScoped: scoped)
            // New boards start on the schematic.
            if new { d.viewMode = .schematic }
            #if os(iOS)
            if let doc { doc.close(); router.remove(doc) }
            doc = d
            #endif
            router.add(d)
            show(d)
            if let prompt, !prompt.isEmpty { d.agent.send(prompt) }
            return d
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    /// iOS: slide the studio in. Mac: the board's own window (the one it has, if it has one).
    private func show(_ d: DocumentModel) {
        #if os(macOS)
        openWindow(id: SceneID.board, value: d.url.standardizedFileURL)
        #else
        withAnimation(.push) { presented = true }
        #endif
    }

    private func close() {
        guard let closing = doc else { return }
        withAnimation(.push) { presented = false } completion: { finishClose(closing) }
    }

    /// Closes `closing` once its studio is off screen, unless another project has replaced it
    /// or it was opened again meanwhile.
    private func finishClose(_ closing: DocumentModel) {
        guard doc === closing, !presented else { return }
        closing.close()
        doc = nil
        AppRouter.shared.remove(closing)
        store.reload()
    }
}

extension Animation {
    /// The timing of a navigation push on iOS; the Mac switches at once, as before.
    static var push: Animation? {
        #if os(iOS)
        .spring(duration: 0.4, bounce: 0)
        #else
        nil
        #endif
    }
}

extension AnyTransition {
    /// The page underneath a push: it slides a third of its width the other way.
    static var pushedAside: AnyTransition { .modifier(active: PushedAside(fraction: -0.3), identity: PushedAside(fraction: 0)) }
}

private struct PushedAside: ViewModifier {
    let fraction: CGFloat
    func body(content: Content) -> some View {
        content.visualEffect { effect, proxy in effect.offset(x: proxy.size.width * fraction) }
    }
}

#if os(macOS)
struct TracesCommands: Commands {
    @FocusedValue(\.document) private var doc
    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { Task { await Updater.shared.checkFromMenu() } }
        }
        // No "New Window": boards open from the projects window, each in its own.
        CommandGroup(replacing: .newItem) {}
        CommandGroup(replacing: .undoRedo) {
            // Text fields keep their own undo; elsewhere ⌘Z undoes board edits.
            Button("Undo") {
                if NSApp.keyWindow?.firstResponder is NSTextView { NSApp.sendAction(Selector(("undo:")), to: nil, from: nil) }
                else { Task { await doc?.undo() } }
            }.keyboardShortcut("z")
            Button("Redo") {
                if NSApp.keyWindow?.firstResponder is NSTextView { NSApp.sendAction(Selector(("redo:")), to: nil, from: nil) }
                else { Task { await doc?.redo() } }
            }.keyboardShortcut("z", modifiers: [.command, .shift])
        }
        CommandMenu("Board") {
            Button("Toggle Agent") { doc?.showAgentPanel.toggle() }.keyboardShortcut("a", modifiers: [.command, .shift])
            Button("Run DRC") { Task { await doc?.runDRC(); doc?.showDRC = true } }.keyboardShortcut("d", modifiers: [.command, .shift])
            Button("Export Fab ZIP…") { doc?.exportRequested += 1 }
            Divider()
            Button("Schematic") { doc?.viewMode = .schematic }.keyboardShortcut("1")
            Button("PCB") { doc?.viewMode = .pcb }.keyboardShortcut("2")
            Button("3D") { doc?.viewMode = .threeD }.keyboardShortcut("3")
        }
    }
}
#endif
