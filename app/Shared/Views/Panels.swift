import SwiftUI

struct SectionHeader: View {
    let title: String
    var body: some View {
        Text(title.uppercased()).font(.system(size: 12, weight: .semibold)).tracking(0.8).foregroundStyle(Theme.muted)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.top, 14).padding(.bottom, 6)
    }
}

struct RowBackground: View {
    var selected: Bool
    var body: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous).fill(selected ? Color.primary.opacity(0.07) : .clear)
    }
}

struct FilesList: View {
    @Bindable var doc: DocumentModel
    var onOpen: () -> Void = {}
    var body: some View {
        VStack(spacing: 2) {
            ForEach(doc.files, id: \.path) { f in
                Button { doc.open(f.path); onOpen() } label: {
                    HStack {
                        Text(f.path).lineLimit(1)
                        Spacer()
                        if f.agentModified { Text("A").foregroundStyle(Theme.success).accessibilityLabel("changed by agent") }
                        else if doc.uncommitted.contains(f.path) { Text("M").foregroundStyle(Theme.warning).accessibilityLabel("modified") }
                    }
                    .font(.system(size: 15))
                    .padding(.horizontal, 12).frame(minHeight: 36)
                    .background(RowBackground(selected: f.path == doc.openFile && doc.viewMode == .code))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

extension CircuitModel.Component {
    /// The letters a part's name starts with, in capitals: "R" for R12, "LED" for LED1, "#" when it starts with none.
    var prefix: String {
        let letters = (sourceName ?? name).prefix { $0.isLetter }
        return letters.isEmpty ? "#" : letters.uppercased()
    }
}

/// The parts list's prefixes as chips with how many parts each has: tap one to list only those
/// parts, tap it again (or All) for every part. Shown when more than five parts have more than one prefix
/// between them.
struct PrefixChips: View {
    @Environment(\.palette) private var palette
    var components: [CircuitModel.Component]
    @Binding var selection: String?

    private var groups: [(prefix: String, count: Int)] {
        Dictionary(grouping: components, by: \.prefix).map { ($0.key, $0.value.count) }
            .sorted { $0.prefix.localizedStandardCompare($1.prefix) == .orderedAscending }
    }

    var body: some View {
        let groups = groups
        if groups.count > 1, components.count > 5 {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    chip("All", count: components.count, on: selection == nil) { selection = nil }
                    ForEach(groups, id: \.prefix) { g in
                        chip(g.prefix, count: g.count, on: selection == g.prefix) { selection = selection == g.prefix ? nil : g.prefix }
                    }
                }
            }
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
            // A prefix whose parts are all gone (deleted, renamed) stops filtering.
            .onChange(of: groups.map(\.prefix)) { _, now in
                if let s = selection, !now.contains(s) { selection = nil }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Filter parts by prefix")
        }
    }

    private func chip(_ title: String, count: Int, on: Bool, action: @escaping () -> Void) -> some View {
        Button { withAnimation(.snappy(duration: 0.2)) { action() } } label: {
            HStack(spacing: 5) {
                Text(title).font(.subheadline.weight(.semibold))
                Text("\(count)").font(.caption.weight(.medium)).foregroundStyle(on ? palette.accent.opacity(0.8) : Color.secondary.opacity(0.7))
            }
            .padding(.horizontal, 11).frame(height: 32)
            .foregroundStyle(on ? palette.accent : Color.secondary)
            .background(on ? palette.accent.opacity(0.16) : Color.primary.opacity(0.06), in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title == "All" ? "All parts, \(count)" : "\(title), \(count) parts")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct ComponentsList: View {
    @Environment(\.palette) private var palette

    @Bindable var doc: DocumentModel
    var filter = ""
    /// Only parts whose name starts with these letters ("R" for R1, R2…); nil shows all.
    var prefix: String? = nil
    var addPart: () -> Void = {}
    var ask: () -> Void = {}
    @State private var info: String?
    private var models = PackageModels.shared

    var body: some View {
        VStack(spacing: 0) {
            let comps = doc.circuit.components.filter { prefix == nil || $0.prefix == prefix }.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) || $0.displayPart.localizedCaseInsensitiveContains(filter) || (doc.note(for: $0.name)?.purpose ?? "").localizedCaseInsensitiveContains(filter) }
            if doc.circuit.components.isEmpty {
                if doc.compiling || !doc.engineReady { Text("Compiling…").foregroundStyle(Theme.muted).font(.callout).padding(12) }
                else { empty }
            } else if comps.isEmpty {
                Text("No matches").foregroundStyle(Theme.muted).font(.callout).padding(12)
            }
            ForEach(Array(comps.enumerated()), id: \.element.id) { i, c in
                if i > 0 { Divider().padding(.leading, 12 + 34 + 10) }
                row(c)
            }
        }
        .task(id: doc.circuit.elementCount) { models.fetch(doc.circuit.components.compactMap(\.modelURL)) }
        .sheet(item: Binding(get: { info.map(PartRef.init) }, set: { info = $0?.id })) { ref in
            PartInfoSheet(doc: doc, name: ref.id).studioSheet(palette)
        }
    }

    private func row(_ c: CircuitModel.Component) -> some View {
        let selected = doc.selected.contains(c.name)
        let purpose = doc.note(for: c.name)?.purpose
        return HStack(spacing: 10) {
            Button { doc.select(c.name, reveal: true, adding: addingModifier) } label: {
                HStack(spacing: 10) {
                    // Same slot with or without a picture, so names and descriptions line up.
                    Group {
                        if let url = c.modelURL, let img = models.image(for: url) {
                            img.resizable().scaledToFit()
                        } else {
                            Image(systemName: "cpu").font(.system(size: 16, weight: .light)).foregroundStyle(Theme.muted)
                        }
                    }
                    .frame(width: 34, height: 34)
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(c.name).foregroundStyle(selected ? palette.accent : Theme.text)
                            Spacer(minLength: 8)
                            Text(c.displayPart).font(.system(size: 13)).foregroundStyle(selected ? palette.accent : Theme.muted).lineLimit(1)
                        }
                        if let purpose, !purpose.isEmpty {
                            Text(purpose).font(.system(size: 12)).foregroundStyle(Theme.muted).lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { info = c.name } label: {
                Image(systemName: "info.circle").font(.system(size: 15)).foregroundStyle(Theme.muted).frame(width: 28, height: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("About \(c.name)")
        }
        .font(.system(size: 15))
        .padding(.leading, 12).padding(.trailing, 4).padding(.vertical, 6).frame(minHeight: 44)
        .background(RowBackground(selected: selected))
        .contextMenu {
            Button("About \(c.name)", systemImage: "info.circle") { info = c.name }
            Button("Describe with AI", systemImage: "sparkles") { doc.describeWithAgent(c.name) }
        }
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "cpu").font(.system(size: 28, weight: .light)).foregroundStyle(Theme.muted)
            Text("No parts yet").font(.headline)
            Text("Add a part from JLCPCB, or ask the agent to design the board for you.")
                .font(.subheadline).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
            HStack(spacing: 8) {
                Button(action: addPart) { Label("Add a part", systemImage: "plus") }
                Button(action: ask) { Label("Ask the agent", systemImage: "sparkles") }
            }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.bordered).tint(palette.accent)
            .padding(.top, 4)
        }
        .padding(.vertical, 24).padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
    }
}

private struct PartRef: Identifiable { let id: String }

struct HistoryList: View {
    @Environment(\.palette) private var palette

    @Bindable var doc: DocumentModel
    @State private var detail: CommitInfo?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let change = doc.pendingChange {
                row(title: "Agent: \(doc.agent.lastRequest.isEmpty ? change.branch : doc.agent.lastRequest)", sub: "uncommitted · \(change.files.count) file\(change.files.count == 1 ? "" : "s")", dot: palette.accent)
            }
            if !doc.uncommitted.isEmpty {
                row(title: "Local edits", sub: "uncommitted · \(doc.uncommitted.count) file\(doc.uncommitted.count == 1 ? "" : "s")", dot: Theme.warning)
            }
            ForEach(doc.history, id: \.id) { c in
                Button { detail = c } label: {
                    row(title: c.summary, sub: "main · \(relative(c.time))", dot: Theme.muted)
                }
                .buttonStyle(.plain)
            }
        }
        .sheet(item: $detail) { c in CommitDetail(doc: doc, commit: c) }
    }

    private func row(title: String, sub: String, dot: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(dot).frame(width: 8, height: 8).padding(.top, 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14)).foregroundStyle(Theme.text).lineLimit(2)
                Text(sub).font(.system(size: 12)).foregroundStyle(Theme.muted)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    private func relative(_ t: Int64) -> String {
        { let d = Date(timeIntervalSince1970: TimeInterval(t)); return Date().timeIntervalSince(d) < 60 ? "just now" : RelativeDateTimeFormatter().localizedString(for: d, relativeTo: Date()) }()
    }
}

extension CommitInfo: Identifiable {}

struct CommitDetail: View {
    @Bindable var doc: DocumentModel
    let commit: CommitInfo
    @Environment(\.dismiss) private var dismiss
    @State private var diffs: [FileDiff] = []
    @State private var branchName = ""
    @State private var confirmRestoreAll = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(commit.summary).font(.headline)
                    Text("\(commit.short) · \(Date(timeIntervalSince1970: TimeInterval(commit.time)).formatted())").font(Theme.mono(12)).foregroundStyle(Theme.muted)
                    HStack {
                        TextField("new-branch-name", text: $branchName).textFieldStyle(.roundedBorder).font(Theme.mono(13))
                        Button("Create branch") { doc.branch(from: commit, name: branchName) }.disabled(branchName.isEmpty)
                    }
                    ForEach(diffs, id: \.path) { f in
                        VStack(alignment: .leading, spacing: 0) {
                            HStack {
                                Text(f.path).font(Theme.mono(13, .semibold))
                                Spacer()
                                Button("Restore this file") { Task { await doc.restore(commit: commit, path: f.path); dismiss() } }.font(.callout)
                            }
                            .padding(10).background(Theme.surfaceRaised)
                            HunkView(diff: f)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
                .padding(20)
            }
            .background(Theme.canvas)
            .navigationTitle("Commit")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button("Restore board") { confirmRestoreAll = true } }
            }
            .confirmationDialog("Restore the whole board to \(commit.short)? This makes a new commit on main.", isPresented: $confirmRestoreAll) {
                Button("Restore board") { Task { await doc.restore(commit: commit, path: nil); dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 460)
        #endif
        .task { diffs = (try? doc.project.commitDiff(id: commit.id)) ?? [] }
    }
}

struct LayersList: View {
    @Bindable var doc: DocumentModel
    var body: some View {
        VStack(spacing: 2) {
            ForEach(PCBLayer.allCases) { l in
                HStack(spacing: 10) {
                    Circle().fill(l.color).frame(width: 10, height: 10)
                    Text(l.rawValue).font(.system(size: 15)).lineLimit(1).minimumScaleFactor(0.8)
                    Spacer(minLength: 4)
                    Slider(value: Binding(get: { doc.layerOpacity[l] ?? 1 }, set: { doc.layerOpacity[l] = $0 }), in: 0.15...1).frame(width: 52)
                        .accessibilityLabel("\(l.rawValue) opacity")
                    Button { doc.layerVisible[l] = !(doc.layerVisible[l] ?? true) } label: {
                        Image(systemName: doc.layerVisible[l] ?? true ? "eye" : "eye.slash").frame(width: 32, height: 36)
                    }
                    .buttonStyle(.plain).foregroundStyle(doc.layerVisible[l] ?? true ? Theme.text : Theme.muted)
                    .accessibilityLabel("\(doc.layerVisible[l] ?? true ? "Hide" : "Show") \(l.rawValue)")
                }
                .padding(.horizontal, 12).frame(minHeight: 40)
            }
            Picker("Snap", selection: $doc.snapStep) {
                Text("0.1 mm").tag(0.1); Text("0.5 mm").tag(0.5); Text("1 mm").tag(1.0)
            }
            .pickerStyle(.segmented).padding(12)
        }
    }
}

struct VariablesCard: View {
    @Bindable var doc: DocumentModel
    @State private var editing: String?
    @State private var text = ""
    var body: some View {
        if !doc.variables.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Variables").font(.system(size: 15, weight: .semibold))
                ForEach(doc.variables) { v in
                    HStack(spacing: 4) {
                        Text("\(v.name) =").foregroundStyle(Theme.muted)
                        if editing == v.name {
                            TextField("", text: $text).textFieldStyle(.plain).frame(width: 60)
                                .onSubmit { Task { await doc.setVariable(v.name, to: text); editing = nil } }
                        } else {
                            Button(v.value) { editing = v.name; text = v.value }.buttonStyle(.plain)
                        }
                        Text(v.unit).foregroundStyle(Theme.muted)
                    }
                    .font(Theme.mono(14))
                }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.canvas.opacity(0.6), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }
}

/// Every board of the project with its size: the drawer's Board section, and the Selected page while
/// nothing is selected. A panel's sheet is listed after its boards (its size follows from them).
struct BoardsList: View {
    @Bindable var doc: DocumentModel

    var body: some View {
        let boards = doc.circuit.boards
        VStack(alignment: .leading, spacing: 8) {
            if doc.engineReady, doc.compileMs != nil {
                ForEach(Array(boards.enumerated()), id: \.offset) { i, _ in
                    BoardSizeCard(doc: doc, index: i)
                }
                if let sheet = doc.circuit.panel {
                    HStack(spacing: 8) {
                        Label("Panel sheet", systemImage: "square.grid.2x2").font(.subheadline.weight(.semibold))
                        Spacer(minLength: 4)
                        Text("\(fmt(Double(sheet.width), 2)) × \(fmt(Double(sheet.height), 2)) mm")
                            .font(Theme.mono(14)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14).frame(minHeight: 44)
                    .background(.primary.opacity(0.06), in: .rect(cornerRadius: 16, style: .continuous))
                    .accessibilityElement(children: .combine)
                }
            } else {
                Text("Compiling…").foregroundStyle(Theme.muted).font(.callout).padding(12)
            }
        }
    }
}

/// One board's width and height (mm), editable: type a size (or an expression) and press return.
/// With several boards each card carries the board's name and what it holds.
struct BoardSizeCard: View {
    @Environment(\.palette) private var palette
    @Bindable var doc: DocumentModel
    var index = 0
    @State private var w = ""
    @State private var h = ""
    @FocusState private var focus: Field?
    enum Field { case w, h }

    private var board: CircuitModel.Board? { doc.circuit.boards.indices.contains(index) ? doc.circuit.boards[index] : nil }
    private var size: CGSize { board?.size ?? .zero }
    private var several: Bool { doc.circuit.boards.count > 1 }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                if several {
                    Text(board?.name ?? "").font(.subheadline.weight(.semibold)).lineLimit(1)
                } else {
                    Label("Board size", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.subheadline.weight(.semibold)).lineLimit(1).fixedSize()
                }
                if several { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            }
            Spacer(minLength: 4)
            field("Width", $w, .w)
            Text("×").foregroundStyle(.secondary)
            field("Height", $h, .h)
            Text("mm").foregroundStyle(.secondary).font(.subheadline)
        }
        .padding(.leading, 14).padding(.trailing, 12).padding(.vertical, 8)
        .background(.primary.opacity(0.06), in: .rect(cornerRadius: 16, style: .continuous))
        .onAppear(perform: load)
        .onChange(of: size) { _, _ in if focus == nil { load() } }
        // Leaving a field (Done over the keyboard, a tap elsewhere) applies what was typed.
        .onChange(of: focus) { _, f in if f == nil { commit() } }
    }

    /// "12 parts · 8 mm over main".
    private var detail: String {
        guard let board else { return "" }
        let n = doc.circuit.components.filter { $0.board == index }.count
        var out = n == 1 ? "1 part" : "\(n) parts"
        if let cid = board.carrier {
            let carrier = doc.circuit.boards.first { $0.id == cid } ?? doc.circuit.boards.first
            out += " · \(fmt(board.gap, 2)) mm \(board.faceDown ? "over, face down on" : "over") \(carrier?.name ?? "its carrier")"
        }
        return out
    }

    private func field(_ label: String, _ text: Binding<String>, _ f: Field) -> some View {
        TextField(label, text: text)
            .textFieldStyle(.plain).font(Theme.mono(15)).multilineTextAlignment(.center)
            .focused($focus, equals: f)
            .frame(width: 58).frame(minHeight: 36)
            .background(Color.primary.opacity(0.07), in: .rect(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(focus == f ? palette.accent : .clear, lineWidth: 1.5))
            .onSubmit { focus = nil }
            #if os(iOS)
            .keyboardType(.numbersAndPunctuation)
            #endif
            .accessibilityLabel("\(several ? board?.name ?? "Board" : "Board") \(label.lowercased()) in millimetres")
    }

    private func load() { w = fmt(Double(size.width), 3); h = fmt(Double(size.height), 3) }

    private func commit() {
        guard let nw = doc.evaluate(w), let nh = doc.evaluate(h) else {
            doc.show("Couldn't read that size", isError: true); load(); return
        }
        guard abs(nw - Double(size.width)) > 0.0005 || abs(nh - Double(size.height)) > 0.0005 else { load(); return }
        Task { await doc.setBoardSize(board: index, width: nw, height: nh); load() }
    }
}

/// Bottom inspector card (Mac) for the selected part.
struct InspectorCard: View {
    @Bindable var doc: DocumentModel
    var body: some View {
        if let s = doc.selection, let c = doc.circuit.component(named: s) {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(c.name) · \(c.displayPart)").font(.system(size: 16, weight: .semibold))
                Text([c.footprint, c.supplierPart.map { "LCSC \($0)" }, c.value].compactMap { $0 }.joined(separator: " · ")).font(.system(size: 14)).foregroundStyle(Theme.muted)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 22) { coords(c) }
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                        GridRow { Text("X \(fmt(Double(c.center.x), 2)) mm"); Text("Y \(fmt(Double(c.center.y), 2)) mm") }
                        GridRow { Text("Rot \(fmt(c.rotation))°"); Text(c.layer == .top ? "Top" : "Bottom") }
                    }
                }
                .font(Theme.mono(14)).lineLimit(1).fixedSize(horizontal: false, vertical: true)
            }
            .padding(18).glassPanel(radius: 20)
        }
    }

    @ViewBuilder private func coords(_ c: CircuitModel.Component) -> some View {
        Text("X \(fmt(Double(c.center.x), 2)) mm"); Text("Y \(fmt(Double(c.center.y), 2)) mm"); Text("Rot \(fmt(c.rotation))°"); Text(c.layer == .top ? "Top" : "Bottom")
    }
}

/// Exact numeric entry next to the selection: X, Y (mm), rotation (°). Accepts expressions and
/// project variables; Enter commits, Tab moves to the next field.
struct NumberInputBar: View {
    @Environment(\.palette) private var palette

    @Bindable var doc: DocumentModel
    var vertical = false
    /// Inside another panel: no glass of its own, no title row.
    var bare = false
    @State private var x = ""
    @State private var y = ""
    @State private var r = ""
    @FocusState private var focus: Field?
    enum Field { case x, y, r }

    var body: some View {
        if let s = doc.selection, let c = doc.circuit.component(named: s) {
            let layout = vertical ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 10))
            layout {
                if vertical && !bare {
                    HStack {
                        Text(c.name).font(.system(size: 22, weight: .bold)).foregroundStyle(palette.accent)
                        Text(c.displayPart).foregroundStyle(Theme.muted)
                        Spacer()
                        Button { Task { await doc.nudgeRotation(s, by: 90) } } label: { Image(systemName: "rotate.right").frame(width: 44, height: 44) }
                            .buttonStyle(.plain).accessibilityLabel("Rotate 90 degrees")
                    }
                    HStack(spacing: 10) { fields }
                } else if bare {
                    HStack(spacing: 10) { fields }
                    Button { Task { await doc.nudgeRotation(s, by: 90) } } label: { Label("Rotate 90°", systemImage: "rotate.right") }
                        .font(.subheadline.weight(.semibold)).buttonStyle(.plain).foregroundStyle(palette.accent)
                } else {
                    Text(c.name).font(.system(size: 18, weight: .bold)).foregroundStyle(palette.accent)
                    fields
                    Text("mm").foregroundStyle(Theme.muted)
                }
            }
            .padding(bare ? 0 : vertical ? 18 : 12)
            .fixedSize(horizontal: !vertical, vertical: true)
            .glassEffect(bare ? .identity : .regular, in: .rect(cornerRadius: vertical ? 28 : 22))
            .onAppear { load(c) }
            .onChange(of: doc.selection) { _, _ in if let c = doc.circuit.component(named: doc.selection ?? "") { load(c) } }
            // Every compile, not only ones that add or remove something: a move keeps the element count.
            .onChange(of: doc.circuit.revision) { _, _ in if focus == nil, let c = doc.circuit.component(named: s) { load(c) } }
        }
    }

    @ViewBuilder private var fields: some View {
        field(vertical ? "X" : "X", $x, .x)
        field("Y", $y, .y)
        field("∠", $r, .r)
    }

    private func field(_ label: String, _ text: Binding<String>, _ f: Field) -> some View {
        HStack(spacing: 6) {
            Text(label).foregroundStyle(Theme.muted)
            TextField(label, text: text)
                .textFieldStyle(.plain).font(Theme.mono(17))
                .focused($focus, equals: f)
                .frame(minWidth: 52, maxWidth: vertical ? .infinity : 80)
                .padding(.horizontal, 12).frame(minHeight: 44)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(focus == f ? palette.accent : .clear, lineWidth: 1.5))
                .onSubmit { commit() }
                #if os(iOS)
                .keyboardType(.numbersAndPunctuation)
                #endif
                .accessibilityLabel(label == "∠" ? "Rotation in degrees" : "\(label) in millimetres")
        }
    }

    private func load(_ c: CircuitModel.Component) {
        x = String(format: "%.2f", c.center.x); y = String(format: "%.2f", c.center.y); r = fmt(c.rotation)
    }

    private func commit() {
        guard let s = doc.selection, let c = doc.circuit.component(named: s) else { return }
        guard let nx = doc.evaluate(x), let ny = doc.evaluate(y), let nr = doc.evaluate(r) else {
            doc.show("Couldn't read that number", isError: true); return
        }
        let rot: Double? = abs(nr - c.rotation) > 0.001 ? nr : nil
        focus = nil
        Task { await doc.move(s, to: CGPoint(x: nx, y: ny), rotation: rot) }
    }
}

struct DRCSheet: View {
    @Bindable var doc: DocumentModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                if doc.violations.isEmpty { Label("No DRC issues", systemImage: "checkmark.shield").foregroundStyle(Theme.success) }
                ForEach(doc.violations) { v in
                    Button {
                        if let id = v.elementIds.first, let c = doc.circuit.component(pcbId: id) { doc.select(c.name) }
                        dismiss()
                    } label: {
                        HStack(alignment: .top) {
                            Image(systemName: v.isError ? "xmark.octagon" : "exclamationmark.triangle").foregroundStyle(v.isError ? Theme.danger : Theme.warning)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(v.message).font(.callout)
                                Text(v.type).font(Theme.mono(11)).foregroundStyle(Theme.muted)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle("DRC · \(doc.drcErrors) errors, \(doc.drcWarnings) warnings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button("Ask agent to fix") { doc.agent.send("Fix the DRC errors."); dismiss() }.disabled(doc.drcErrors == 0) }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
    }
}

struct BannerView: View {
    let banner: DocumentModel.Banner
    var body: some View {
        Label(banner.text, systemImage: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
            .font(.callout).foregroundStyle(Theme.text)
            .padding(.horizontal, 16).padding(.vertical, 12)
            .glassPanel(radius: 16)
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(banner.isError ? Theme.warning : Theme.success, lineWidth: 1))
            .transition(.move(edge: .top).combined(with: .opacity))
    }
}
