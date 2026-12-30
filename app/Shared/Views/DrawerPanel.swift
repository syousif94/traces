import SwiftUI

enum DrawerTab: String, CaseIterable { case parts = "Parts", board = "Board", layers = "Layers", files = "Files", history = "History" }

/// The editor half of the sidebar (Nurby's drawer): project menu with branch and save state,
/// undo / redo, hide, then the parts on the board, layers, files and history. It draws no glass of
/// its own: the studio holds it (or the parts library) in one panel.
struct DrawerPanel: View {
    @Environment(\.palette) private var palette

    @Bindable var doc: DocumentModel
    @Binding var tab: DrawerTab
    var hide: () -> Void
    var hideSymbol = "sidebar.right"
    /// Back to all projects: in the header when the panels are along the bottom (as in Nurby) and in
    /// the Mac's sidebar; the iPad's side layout has its own button at the top left.
    var goHome: (() -> Void)? = nil
    var addPart: () -> Void
    var ask: () -> Void = {}
    var openSettings: () -> Void
    @State private var filter = ""
    @State private var prefix: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                // Docked along the bottom, the header (and the panel's margin above it) drags to resize the panels.
                header.padding(.top, 12).dockGrip().padding(.top, -12)
                GlassTabs(tabs: tabs, selection: $tab) { $0 == .board && doc.circuit.boards.count > 1 ? "Boards" : $0.rawValue }
            }
            .padding([.horizontal, .top], 12)

            ScrollView {
                Group {
                    switch tab {
                    case .parts: parts
                    case .board: BoardsList(doc: doc)
                    case .layers: LayersList(doc: doc)
                    case .files: FilesList(doc: doc) { doc.viewMode = .code }
                    case .history: HistoryList(doc: doc)
                    }
                }
                .padding(12)
                // Room under the last part for the add button. Inside the content: as a content margin it
                // is a height the list can't go under, and a short panel grew over the bar.
                .padding(.bottom, tab == .parts && !doc.circuit.components.isEmpty ? 72 : 0)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .overlay(alignment: .bottomTrailing) {
            if tab == .parts && !doc.circuit.components.isEmpty {
                Button(action: addPart) {
                    Image(systemName: "plus").font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 52, height: 52)
                        .background(palette.accent, in: .circle)
                        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .padding(14)
                .accessibilityLabel("Add a part")
                .transition(.scale.combined(with: .opacity))
            }
        }
        .onChange(of: doc.viewMode, initial: true) { _, mode in
            // Layers belong to the PCB and files to the code view: open them there, leave them elsewhere.
            if mode == .code { tab = .files }
            else if !tabs.contains(tab) { tab = .parts }
        }
    }

    /// Parts, the board's size and history always; layers on the PCB, files in the code view.
    private var tabs: [DrawerTab] {
        DrawerTab.allCases.filter {
            switch $0 {
            case .layers: doc.viewMode == .pcb
            case .files: doc.viewMode == .code
            default: true
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let goHome {
                Button(action: goHome) { HeaderIcon(symbol: Theme.homeSymbol) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("All projects")
            }
            Menu {
                Button("Export fab ZIP…", systemImage: "square.and.arrow.up") { doc.exportRequested += 1 }
                Button("Run DRC", systemImage: "checkmark.shield") { Task { await doc.runDRC(); doc.showDRC = true } }
                Divider()
                #if os(macOS)
                Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([doc.url]) }
                #endif
                Button("Settings", systemImage: "gearshape") { openSettings() }
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(doc.name).font(.headline).lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    .foregroundStyle(Color.primary)
                    HStack(spacing: 6) {
                        Label(doc.branch, systemImage: "arrow.triangle.branch")
                            .labelStyle(.titleAndIcon).font(.caption2.weight(.semibold)).lineLimit(1)
                            .padding(.horizontal, 6).frame(height: 18)
                            .background(palette.accent.opacity(0.14), in: .rect(cornerRadius: 7, style: .continuous))
                            .foregroundStyle(palette.accent)
                        Circle().fill(statusColor).frame(width: 6, height: 6)
                        Text(statusText)
                    }
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                // Clear of the panel's rounded corner (no back button before it).
                .padding(.leading, goHome == nil ? 12 : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .menuStyle(.button).buttonStyle(.plain)
            .accessibilityLabel("Project menu")

            HStack(spacing: 0) {
                Button { Task { await doc.undo() } } label: { Image(systemName: "arrow.uturn.backward").frame(width: 36, height: 34) }
                    .disabled(doc.undoStack.isEmpty).accessibilityLabel("Undo")
                Divider().frame(height: 16)
                Button { Task { await doc.redo() } } label: { Image(systemName: "arrow.uturn.forward").frame(width: 36, height: 34) }
                    .disabled(doc.redoStack.isEmpty).accessibilityLabel("Redo")
            }
            .buttonStyle(.plain)
            .font(.system(size: 15, weight: .medium))
            .background(.primary.opacity(0.07), in: .capsule)
            Button(action: hide) { HeaderIcon(symbol: hideSymbol) }
                .buttonStyle(.plain)
                .accessibilityLabel("Hide panels")
        }
    }

    private var statusColor: Color {
        if doc.compiling { return .yellow }
        if doc.compileErrors.contains(where: { $0.type == "compile_error" }) { return .red }
        return doc.uncommitted.isEmpty ? .green : .orange
    }

    private var statusText: String {
        if doc.compiling { return "Compiling…" }
        if doc.compileErrors.contains(where: { $0.type == "compile_error" }) { return "Doesn't compile" }
        if doc.pendingChange != nil { return "Agent change to review" }
        return doc.uncommitted.isEmpty ? "Committed" : "Not committed"
    }

    @ViewBuilder private var parts: some View {
        VStack(alignment: .leading, spacing: 12) {
            if doc.circuit.components.count > 8 {
                TextField("Filter", text: $filter)
                    .textFieldStyle(.plain).padding(.horizontal, 12).frame(height: 36)
                    .background(.primary.opacity(0.06), in: .capsule)
            }
            PrefixChips(components: doc.circuit.components, selection: $prefix)
            ComponentsList(doc: doc, filter: filter, prefix: doc.circuit.components.count > 5 ? prefix : nil, addPart: addPart, ask: ask)
            VariablesCard(doc: doc)
        }
    }
}
