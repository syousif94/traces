import SwiftUI

struct TracesApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    var body: some Scene {
        #if os(macOS)
        // Every window is the same: it opens on the start page and becomes the project picked there.
        // Asking for a project a window already shows brings that window forward.
        WindowGroup(id: ProjectWindow.id, for: URL.self) { $target in
            ProjectWindow(target: $target).frame(minWidth: 1100, minHeight: 680)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1600, height: 1000)
        .commands { TracesCommands() }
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
/// One window on the Mac: the start page, or the studio for the project picked there. The studio's
/// back button returns the window to the start page; closing the window closes its project.
struct ProjectWindow: View {
    static let id = "main"
    /// The folder of the project the window shows (nil: the start page), kept up to date as projects
    /// open and close, so macOS brings the window back on it after a relaunch.
    @Binding var target: URL?
    @State private var windowID = UUID()
    @State private var doc: DocumentModel?
    @State private var window = WindowRef()
    @State private var error: String?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.appearsActive) private var active
    @Environment(\.scenePhase) private var scenePhase

    private final class WindowRef { weak var window: NSWindow? }

    var body: some View {
        ZStack {
            EngineHostView()
            if let doc {
                StudioWorkspace(doc: doc, onClose: goHome).id(doc.url)
            } else {
                StartView(store: AppRouter.shared.library, open: open, openInNewWindow: openInNewWindow)
            }
        }
        .background(TallTitleBar { [window] in window.window = $0 })
        .navigationTitle(doc?.name ?? "Traces")
        .alert("Couldn't open project", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {} message: { Text(error ?? "") }
        .onAppear(perform: load)
        .onDisappear(perform: close)
        // "Open Traces" in the sign-in email (traces://signin?code=…): the code goes on the clipboard for the
        // sign-in page. A window that is open takes the link, so it doesn't open another.
        .handlesExternalEvents(preferring: ["traces://"], allowing: ["traces://"])
        .onOpenURL { AIProxy.receiveSignInCode($0) }
        .onChange(of: active) { _, on in
            guard on else { return }
            if let doc { AppRouter.shared.front(doc) } else { offer() }
        }
        // Back from the background: a model call Intelligram finished meanwhile is picked up.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { AppRouter.shared.resumePending() }
        }
    }

    private func load() {
        guard doc == nil else { return }
        let router = AppRouter.shared
        // Opened on a project, or brought back from the last run; one that is gone leaves the start page.
        // (Not one iCloud has taken off this Mac since: opening it would wait for its files.)
        if let target, let d = router.document(at: target) ?? (CloudSync.isHere(target) ? try? DocumentModel(url: target) : nil) {
            router.add(d)
            show(d)
        } else {
            target = nil
            offer()
        }
        router.launch(openWindow: openWindow)
    }

    /// The window is on its start page: a project opened from outside it (the agent API, a launch
    /// argument) may take it.
    private func offer() {
        AppRouter.shared.offer(windowID) { [window] d in
            show(d)
            window.window?.makeKeyAndOrderFront(nil)
        }
    }

    private func show(_ d: DocumentModel) {
        AppRouter.shared.withdraw(windowID)
        AppRouter.shared.shown(d) { [window] in window.window?.makeKeyAndOrderFront(nil) }
        doc = d
        target = d.url.standardizedFileURL
    }

    private func open(_ url: URL, scoped: Bool, prompt: String?, new: Bool) {
        let router = AppRouter.shared
        router.openWindow = openWindow
        // Another window has it: that one comes forward and this start page goes.
        let elsewhere = router.isShown(url)
        do {
            try router.openBoard(url, scoped: scoped, prompt: prompt, new: new, in: show)
            if elsewhere { dismissWindow() }
        } catch { self.error = error.localizedDescription }
    }

    private func openInNewWindow(_ url: URL, scoped: Bool) {
        let router = AppRouter.shared
        router.openWindow = openWindow
        do { try router.openBoard(url, scoped: scoped, newWindow: true) } catch { self.error = error.localizedDescription }
    }

    private func goHome() {
        guard let leaving = doc else { return }
        doc = nil
        target = nil
        AppRouter.shared.leave(leaving)
        offer()
    }

    private func close() {
        AppRouter.shared.withdraw(windowID)
        guard let closing = doc else { return }
        doc = nil
        AppRouter.shared.close(closing)
    }
}
#else
/// The iPhone and iPad app: the start page, with the studio sliding in over it.
struct RootView: View {
    @State private var store = ProjectStore()
    @State private var doc: DocumentModel?
    @State private var error: String?

    /// The studio is showing. Closing turns this off first and lets the slide out finish
    /// before the document itself is closed (`finishClose`).
    @State private var presented = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        // The studio slides in over the start page like a navigation push (and back out),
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
            // UI-test / demo hook: open a project folder given on the command line.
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
        // Back from the background: a model call Intelligram finished meanwhile is picked up.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { AppRouter.shared.resumePending() }
        }
        // "Open Traces" in the sign-in email (traces://signin?code=…): the code goes on the clipboard for the
        // sign-in sheet.
        .onOpenURL { AIProxy.receiveSignInCode($0) }
    }

    private var start: some View {
        StartView(store: store) { url, scoped, prompt, new in openProject(url, scoped: scoped, prompt: prompt, new: new) }
    }

    /// The same Nurby-style studio on Mac, iPad and iPhone; it adapts to the window's shape.
    private func workspace(_ doc: DocumentModel) -> some View {
        StudioWorkspace(doc: doc, onClose: close)
    }

    @discardableResult
    private func openProject(_ url: URL, scoped: Bool, prompt: String? = nil, new: Bool = false) -> DocumentModel? {
        let router = AppRouter.shared
        // Open already: show it again.
        if let d = router.document(at: url) {
            if scoped { url.stopAccessingSecurityScopedResource() }
            router.front(d)
            withAnimation(.push) { presented = true }
            if let prompt, !prompt.isEmpty { d.agent.send(prompt) }
            return d
        }
        do {
            let d = try DocumentModel(url: url, securityScoped: scoped)
            // New boards start on the schematic.
            if new { d.viewMode = .schematic }
            if let doc { doc.close(); router.remove(doc) }
            doc = d
            router.add(d)
            withAnimation(.push) { presented = true }
            if let prompt, !prompt.isEmpty { d.agent.send(prompt) }
            return d
        } catch {
            self.error = error.localizedDescription
            return nil
        }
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
    /// The timing of a navigation push.
    static let push = Animation.spring(duration: 0.4, bounce: 0)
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

#endif

#if os(macOS)
struct TracesCommands: Commands {
    @FocusedValue(\.document) private var doc
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { Task { await Updater.shared.checkFromMenu() } }
        }
        // ⌘N: another window, on the start page.
        CommandGroup(replacing: .newItem) {
            Button("New Window") { openWindow(id: ProjectWindow.id) }.keyboardShortcut("n")
        }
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
