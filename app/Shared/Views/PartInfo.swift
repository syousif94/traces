import SwiftUI

/// Everything about one part on the board: its package, what it's for (editable), its datasheet,
/// and each pin with what it connects to and what it does. Notes live in `part-notes.json`;
/// "Describe with AI" asks the agent to fill them in.
struct PartInfoSheet: View {
    @Environment(\.palette) private var palette
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @Bindable var doc: DocumentModel
    let name: String
    @State private var purpose = ""
    @State private var editingPin: String?
    @State private var pinText = ""
    @FocusState private var purposeFocused: Bool
    private var models = PackageModels.shared

    init(doc: DocumentModel, name: String) {
        self.doc = doc
        self.name = name
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(name).font(.title3.weight(.semibold))
                Spacer()
                Button { savePurpose(); dismiss() } label: { HeaderIcon(symbol: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel("Close")
                    .keyboardShortcut(.cancelAction)
            }
            .padding([.horizontal, .top], 16).padding(.bottom, 4)
            if let c = doc.circuit.component(named: name) {
                content(c)
            } else {
                ContentUnavailableView("\(name) isn't on the board", systemImage: "questionmark.circle")
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 580, minHeight: 560, idealHeight: 680)
        #else
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
        .onAppear { purpose = doc.note(for: name)?.purpose ?? "" }
        .onChange(of: doc.partNotes) { _, _ in if !purposeFocused { purpose = doc.note(for: name)?.purpose ?? "" } }
        .onDisappear(perform: savePurpose)
    }

    private func content(_ c: CircuitModel.Component) -> some View {
        let note = doc.note(for: name)
        return List {
            Section {
                HStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.primary.opacity(0.05))
                        if let url = c.modelURL, let img = models.image(for: url) {
                            img.resizable().scaledToFit().padding(4)
                        } else {
                            Image(systemName: symbol(c)).font(.system(size: 26, weight: .light)).foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 76, height: 76)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(c.displayPart).font(.headline).lineLimit(2)
                        Text([c.value, c.footprint, c.supplierPart.map { "LCSC \($0)" }].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        if let url = PartNotes.datasheetURL(note: note, supplierPart: c.supplierPart) {
                            Button { openURL(url) } label: {
                                Label(note?.datasheet?.isEmpty == false ? "Datasheet" : "Datasheet (LCSC)", systemImage: "doc.text")
                            }
                            .font(.subheadline.weight(.semibold)).buttonStyle(.plain).foregroundStyle(palette.accent)
                            .padding(.top, 2)
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            Section("What it's for") {
                TextField("What does \(name) do on this board?", text: $purpose, axis: .vertical)
                    .lineLimit(2...6)
                    .focused($purposeFocused)
                    .onSubmit(savePurpose)
                Button { savePurpose(); doc.describeWithAgent(name); dismiss() } label: {
                    Label(note?.isEmpty == false ? "Update notes with AI" : "Describe with AI", systemImage: "sparkles")
                }
                .foregroundStyle(palette.accent)
                .disabled(doc.agent.running || doc.showsAgentView)
            }

            Section("Pins") {
                if c.pins.isEmpty { Text("No pins").foregroundStyle(.secondary) }
                ForEach(c.pins) { p in pinRow(p, note: note?.pins?[p.name]) }
            }
        }
        #if os(macOS)
        .listStyle(.inset)
        #else
        .listStyle(.insetGrouped)
        #endif
        .scrollContentBackground(.hidden)
    }

    private func pinRow(_ p: CircuitModel.Pin, note: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let n = p.number {
                    Text("\(n)").font(Theme.mono(12)).foregroundStyle(.secondary).frame(minWidth: 22, alignment: .trailing)
                }
                Text(p.name).font(Theme.mono(14, .semibold))
                Spacer(minLength: 8)
                Text(p.connection ?? "not connected").font(Theme.mono(12))
                    .foregroundStyle(p.connection == nil ? Color.secondary.opacity(0.6) : palette.accent).lineLimit(1)
            }
            if editingPin == p.name {
                TextField("What this pin does", text: $pinText, axis: .vertical)
                    .font(.subheadline).lineLimit(1...4)
                    .onSubmit { savePin(p.name) }
                HStack {
                    Button("Save") { savePin(p.name) }
                    Button("Cancel") { editingPin = nil }.foregroundStyle(.secondary)
                }
                .font(.caption.weight(.semibold)).buttonStyle(.plain).foregroundStyle(palette.accent)
            } else if let note, !note.isEmpty {
                Text(note).font(.subheadline).foregroundStyle(.secondary).padding(.leading, p.number == nil ? 0 : 30)
            }
        }
        .padding(.vertical, 2)
        .contentShape(.rect)
        .onTapGesture(count: 2) { editingPin = p.name; pinText = note ?? "" }
        .contextMenu {
            Button("Edit note", systemImage: "pencil") { editingPin = p.name; pinText = note ?? "" }
        }
    }

    private func symbol(_ c: CircuitModel.Component) -> String {
        switch c.ftype {
        case "simple_resistor": "rectangle.portrait"
        case "simple_capacitor": "pause"
        case "simple_led": "lightbulb"
        default: "cpu"
        }
    }

    private func savePurpose() {
        let t = purpose.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t != (doc.note(for: name)?.purpose ?? ""), !doc.showsAgentView else { return }
        doc.updateNote(name) { $0.purpose = t.isEmpty ? nil : t }
    }

    private func savePin(_ pin: String) {
        let t = pinText.trimmingCharacters(in: .whitespacesAndNewlines)
        editingPin = nil
        doc.updateNote(name) { n in
            var pins = n.pins ?? [:]
            pins[pin] = t.isEmpty ? nil : t
            n.pins = pins.isEmpty ? nil : pins
        }
    }
}
