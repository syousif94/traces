import SwiftUI
import UniformTypeIdentifiers

/// Traces' home, laid out like Nurby's: describe a board to start one with the agent, start
/// from a template, open a folder, or pick up a recent project (each with a 3D picture of its board).
struct StartView: View {
    @Environment(\.palette) private var palette

    @Bindable var store: ProjectStore
    /// Open a project folder (security-scoped?), optionally sending the agent a first request;
    /// the last flag says it's a new board (it opens to the schematic).
    var open: (URL, Bool, String?, Bool) -> Void
    /// Mac: open a project folder (security-scoped?) in a window of its own, keeping this start page.
    var openInNewWindow: ((URL, Bool) -> Void)? = nil
    @State private var importing = false
    @State private var newName = ""
    @State private var naming: URL?
    @State private var showSettings = false
    @State private var error: String?
    /// A board started from a description is being named (`OnDeviceAI`, a second or two).
    @State private var starting = false
    @State private var prompt = ""
    @State private var forgetting: ProjectStore.Item?
    @State private var deleting: ProjectStore.Item?
    @State private var renaming: ProjectStore.Item?
    @State private var renamed = ""
    /// The board being zipped to share, and how far along.
    @State private var zipping: (name: String, progress: Double)?
    /// A board still in iCloud was tapped: it opens when its files are here.
    @State private var fetching: Task<Void, Never>?
    @FocusState private var promptFocused: Bool

    private let columns = [GridItem(.adaptive(minimum: 190, maximum: 280), spacing: 16)]

    var body: some View {
        ZStack {
            Theme.canvas.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    header
                    promptCard
                    actions
                    recents
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
                #if os(macOS)
                .padding(.top, 20)
                #endif
                .frame(maxWidth: 1100)
                .frame(maxWidth: .infinity)
            }
            if let z = zipping { ZipToast(name: z.name, progress: z.progress) }
        }
        .animation(.snappy, value: zipping == nil)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.folder]) { r in
            switch r {
            case .success(let url):
                let scoped = url.startAccessingSecurityScopedResource()
                store.remember(url)
                open(url, scoped, nil, false)
            case .failure(let e): error = e.localizedDescription
            }
        }
        .alert("New project", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("Name", text: $newName)
            Button("Create") {
                guard let t = naming else { return }
                do { open(try store.create(from: t, name: newName), false, nil, true) } catch { self.error = error.localizedDescription }
                naming = nil
            }
            Button("Cancel", role: .cancel) { naming = nil }
        }
        .confirmationDialog("Remove \(forgetting?.name ?? "") from the list?", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), titleVisibility: .visible) {
            Button("Remove from list") { if let f = forgetting { store.forget(f) }; forgetting = nil }
        } message: { Text("The folder itself stays where it is.") }
        .confirmationDialog("Delete \(deleting?.name ?? "")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Delete board", role: .destructive) {
                if let d = deleting { do { try store.delete(d) } catch { self.error = error.localizedDescription } }
                deleting = nil
            }
        } message: { Text(Self.deleteNote) }
        .alert("Rename board", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renamed)
            Button("Rename") {
                if let r = renaming { do { try store.rename(r, to: renamed) } catch { self.error = error.localizedDescription } }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .alert("Couldn't do that", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {} message: { Text(error ?? "") }
        .settings(isPresented: $showSettings, doc: nil)
        .onAppear {
            store.reload()
            // Demo hook: Settings at launch (its own window on the Mac).
            if CommandLine.arguments.contains("-settings") { showSettings = true }
        }
        // Draw pictures for boards that have none or changed since (also outside the app).
        // (Not for a board whose files are still in iCloud: it is drawn once they are here.)
        .task(id: store.items.map { "\($0.id)|\($0.modified.timeIntervalSince1970)|\(CloudSync.shared.isLocal($0.url))" }) {
            await Thumbnails.refresh(store.items.map(\.url).filter(CloudSync.shared.isLocal))
        }
        // Which boards iCloud is still bringing down or sending up; a board another device made shows up.
        .task { await CloudSync.shared.watch { ProjectStore.folders } }
        .onChange(of: CloudSync.shared.states) { store.reload() }
        .onDisappear { fetching?.cancel() }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Traces").font(.largeTitle.weight(.bold))
                Text("Let AI design your circuits").font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Button { showSettings = true } label: {
                Image(systemName: "gearshape").font(.title3).frame(width: 44, height: 44).contentShape(.circle)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel("Settings")
        }
    }

    /// The manager answers here when it is on; otherwise the box starts a new board with its own agent.
    private var managed: Bool { AppSettings.shared.managerEnabled }
    private var hasKey: Bool { AppSettings.shared.hasKey(managed ? AppSettings.shared.managerProvider : AppSettings.shared.provider) }

    private var promptCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(managed ? "Ask the manager" : "Start with the agent", systemImage: "sparkles").font(.headline).foregroundStyle(palette.accent)
            TextField(managed ? "Describe a board to start, or ask about the ones you have — “what's left on the sensor board?”"
                              : "Describe a board — “an ESP32-S3 dev board with USB-C, a 3.3 V regulator and two status LEDs”", text: $prompt, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(2...5)
                .focused($promptFocused)
                .onSubmit(startWithPrompt)
            HStack {
                if managed {
                    Text("Manager · \(AgentSession.manager.modelLabel)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else {
                    providerMenu
                }
                if !hasKey {
                    Button((managed ? AppSettings.shared.managerProvider : AppSettings.shared.provider) == "aiproxy" ? "Sign in" : "Add a key") { showSettings = true }.font(.footnote).buttonStyle(.plain).foregroundStyle(palette.accent)
                }
                Spacer()
                Button(action: startWithPrompt) {
                    Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 34, height: 34).background(prompt.isEmpty ? Color.gray : palette.accent, in: .circle)
                }
                .buttonStyle(.plain)
                .disabled(prompt.isEmpty || starting || (managed && AgentSession.manager.running))
                .accessibilityLabel(managed ? "Send to the manager" : "Start board")
            }
            if managed, !AgentSession.manager.items.isEmpty || AgentSession.manager.managerState.openTodos > 0 {
                Divider()
                ManagerHomeStatus(session: .manager)
            }
        }
        .padding(16)
        .glassEffect(in: .rect(cornerRadius: 26))
    }


    /// The provider and model new boards start on; a tap opens Settings, where they are chosen.
    private var providerMenu: some View {
        let settings = AppSettings.shared
        return Button { showSettings = true } label: {
            HStack(spacing: 4) {
                if settings.provider == "aiproxy", AIProxy.shared.isTest { AIProxyTestBadge() }
                Text(settings.label(provider: settings.provider)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain).fixedSize()
        .accessibilityLabel("Model").accessibilityHint("Opens Settings")
    }

    /// Scrolls sideways when the buttons don't fit, running to the screen edges.
    private var actions: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                if let t = store.blankTemplate {
                    actionButton("New board", "plus") { newName = "board"; naming = t }
                }
                actionButton("Open folder", "square.and.arrow.down") { importing = true }
                if store.demoTemplate != nil {
                    actionButton("ESP32-S3 demo", "cpu") {
                        do { open(try store.createDemo(), false, nil, true) } catch { self.error = error.localizedDescription }
                    }
                }
                if let last = store.items.first {
                    actionButton("Continue \(last.name)", "arrow.uturn.right") { openBoard(last) }
                }
            }
            .padding(.vertical, 8)
        }
        .contentMargins(.horizontal, 24, for: .scrollContent)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .padding(.horizontal, -24)
        .padding(.vertical, -8)
    }

    private func actionLabel(_ title: String, _ symbol: String) -> some View {
        Label(title, systemImage: symbol).font(.subheadline.weight(.semibold)).lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 16).frame(height: 44)
            .contentShape(.capsule)
    }

    private func actionButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { actionLabel(title, symbol) }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
    }

    private var recents: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recent boards").font(.title3.weight(.semibold))
            if store.items.isEmpty {
                Text("Your boards appear here. Each is a plain tscircuit folder with its own git history, in the Files app under Traces (on the Mac, Documents › Traces).")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                ForEach(store.items) { p in
                    Button { openBoard(p) } label: { ProjectCard(item: p) }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Open", systemImage: "arrow.up.forward.app") { openBoard(p) }
                            if let openInNewWindow {
                                Button("Open in New Window", systemImage: "macwindow.badge.plus") { openBoard(p, with: openInNewWindow) }
                            }
                            #if os(macOS)
                            Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([p.url]) }
                            #endif
                            Button("Share…", systemImage: "square.and.arrow.up") { share(p) }
                            if !p.external { Button("Rename…", systemImage: "pencil") { renamed = p.name; renaming = p } }
                            Divider()
                            if p.external { Button("Remove from list", systemImage: "minus.circle") { forgetting = p } }
                            else { Button("Delete", systemImage: "trash", role: .destructive) { deleting = p } }
                        }
                }
            }
        }
    }

    /// Open a board, in a window of its own with `window`. One whose files are still in iCloud opens
    /// when they have come down (its card shows how far that is).
    private func openBoard(_ p: ProjectStore.Item, with window: ((URL, Bool) -> Void)? = nil) {
        fetching?.cancel()
        // (The files are looked at too: right after launch the first look at iCloud may not be in yet.)
        guard !(CloudSync.shared.isLocal(p.url) && CloudSync.isHere(p.url)) else {
            if let window { window(p.url, p.external) } else { open(p.url, p.external, nil, false) }
            return
        }
        fetching = Task {
            guard await CloudSync.shared.bringDown(p.url, in: ProjectStore.folders) else { return }
            if let window { window(p.url, p.external) } else { open(p.url, p.external, nil, false) }
        }
    }

    /// Zip the board's folder (a toast shows how far it is), then offer the share sheet.
    private func share(_ p: ProjectStore.Item) {
        guard zipping == nil else { return }
        zipping = (p.name, 0)
        let folder = p.url
        let start = ContinuousClock.now
        Task {
            do {
                let zip = try await Task.detached(priority: .userInitiated) {
                    let scoped = folder.startAccessingSecurityScopedResource()
                    defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
                    var last = 0.0
                    return try FolderZip.zip(folder) { f in
                        guard f - last >= 0.02 || f == 1 else { return }
                        last = f
                        Task { @MainActor in if zipping != nil { zipping?.progress = f } }
                    }
                }.value
                // Long enough to read the toast, even for a small board that zips at once.
                try? await Task.sleep(until: max(start + .milliseconds(900), .now + .milliseconds(250)))
                zipping = nil
                FileSharer.present(zip)
            } catch {
                zipping = nil
                self.error = "Couldn't zip \(p.name): \(error.localizedDescription)"
            }
        }
    }

    private static var deleteNote: String {
        #if os(macOS)
        "The board's folder, with its history and chats, moves to the Trash."
        #else
        "The board's folder, with its history and chats, is deleted. This can't be undone."
        #endif
    }

    /// A new, empty board with the description as the agent's first request.
    private func startWithPrompt() {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard hasKey else { showSettings = true; return }
        if managed {
            // The manager decides: it answers here, or opens or creates a board and works there.
            AgentSession.manager.send(text)
            prompt = ""
            return
        }
        guard let t = store.blankTemplate else { error = "No project template in the app bundle."; return }
        guard !starting else { return }
        starting = true
        Task {
            defer { starting = false }
            // The device's own model names the board from the request; without it, the request's first words do.
            let words = await OnDeviceAI.projectName(for: text, what: "a circuit board") ?? text.split(separator: " ").prefix(4).joined(separator: " ")
            let name = words.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).joined(separator: "-")
            do {
                let url = try store.create(from: t, name: name.isEmpty ? "board" : name)
                prompt = ""
                open(url, false, text, true)
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// A recent board: its 3D picture, name and when it last changed.
private struct ProjectCard: View {
    let item: ProjectStore.Item
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.background.opacity(scheme == .dark ? 0.25 : 0.6))
                let cloud = CloudSync.shared.state(of: item.url)
                Group {
                    if let img = Thumbnails.image(for: item.url) {
                        img.resizable().scaledToFit().padding(8)
                    } else {
                        Image(systemName: "cpu").font(.system(size: 36, weight: .light)).foregroundStyle(.tertiary)
                    }
                }
                .opacity(cloud?.isLocal == false ? 0.45 : 1)
                if let cloud { CloudBadge(state: cloud).padding(8).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing) }
            }
            .aspectRatio(4 / 3, contentMode: .fit)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Group {
                    if item.external { Text(item.url.deletingLastPathComponent().path).truncationMode(.middle) }
                    else { Text(item.modified, format: .relative(presentation: .named)) }
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 4)
        }
        .padding(8)
        .glassEffect(in: .rect(cornerRadius: 24))
        .contentShape(.rect)
    }
}

/// "Zipping <board>…" with a progress bar, at the bottom of the home screen while a share is prepared.
private struct ZipToast: View {
    let name: String
    let progress: Double

    var body: some View {
        VStack {
            Spacer()
            HStack(spacing: 12) {
                Image(systemName: "doc.zipper").font(.title3).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Zipping \(name)…").font(.subheadline.weight(.semibold)).lineLimit(1)
                        Spacer(minLength: 8)
                        Text(progress, format: .percent.precision(.fractionLength(0)))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    ProgressView(value: progress).progressViewStyle(.linear)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .frame(maxWidth: 340)
            .glassEffect(in: .rect(cornerRadius: 20))
            .padding(.bottom, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
        .padding(.horizontal, 24)
    }
}

/// The system share sheet for a file, from wherever the app is.
@MainActor enum FileSharer {
    static func present(_ url: URL) {
        #if os(macOS)
        guard let window = NSApp.keyWindow ?? NSApp.windows.first, let view = window.contentView else { return }
        let at = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        NSSharingServicePicker(items: [url]).show(relativeTo: NSRect(origin: at, size: .init(width: 1, height: 1)), of: view, preferredEdge: .minY)
        #else
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let window = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.keyWindow,
              var top = window.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = window
            pop.sourceRect = CGRect(x: window.bounds.midX, y: window.bounds.maxY - 80, width: 1, height: 1)
            pop.permittedArrowDirections = .down
        }
        top.present(sheet, animated: true)
        #endif
    }
}
