import SwiftUI

struct TracesApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #endif

    var body: some Scene {
        WindowGroup {
            RootView()
                #if os(macOS)
                .frame(minWidth: 1100, minHeight: 680)
                #endif
        }
        #if os(macOS)
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1600, height: 1000)
        .commands { TracesCommands() }
        #endif
        #if os(macOS)
        // Settings is a window of its own on the Mac (⌘,).
        Settings { SettingsWindow() }
            .windowResizability(.contentSize)
        #endif
    }
}

struct RootView: View {
    @State private var store = ProjectStore()
    @State private var doc: DocumentModel?
    @State private var error: String?

    /// The studio is showing. Closing turns this off first and lets the slide out finish
    /// before the document itself is closed (`finishClose`).
    @State private var presented = false
    @Environment(\.scenePhase) private var scenePhase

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
            if let i = CommandLine.arguments.firstIndex(of: "-open"), i + 1 < CommandLine.arguments.count {
                openProject(URL(fileURLWithPath: CommandLine.arguments[i + 1]), scoped: false)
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
    private func workspace(_ doc: DocumentModel) -> some View {
        StudioWorkspace(doc: doc, onClose: close)
    }

    @discardableResult
    private func openProject(_ url: URL, scoped: Bool, prompt: String? = nil, new: Bool = false) -> DocumentModel? {
        do {
            let d = try DocumentModel(url: url, securityScoped: scoped)
            // New boards start on the schematic.
            if new { d.viewMode = .schematic }
            if let doc, doc !== d { doc.close() }
            doc = d
            AppRouter.shared.document = d
            AppRouter.shared.lastBoard = d.name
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
        AppRouter.shared.document = nil
        AppRouter.shared.lastBoard = nil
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
