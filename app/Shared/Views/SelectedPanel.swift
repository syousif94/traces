import SwiftUI

/// The Selected panel, first of the docked panels: each selected part with a picture of its 3D
/// package, what it is and its ⓘ sheet. One part shows large with its exact position; several show
/// as a list (tap one to edit its position). "Select multiple" makes taps on the board and in the
/// parts list add parts instead of replacing the selection; on the Mac, shift- or ⌘-click does that.
struct SelectedPanel: View {
    @Environment(\.palette) private var palette
    @Bindable var doc: DocumentModel
    @State private var info: String?
    private var models = PackageModels.shared

    init(doc: DocumentModel) { self.doc = doc }

    private var parts: [CircuitModel.Component] { doc.selected.compactMap { doc.circuit.component(named: $0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header.padding(.top, 16).dockGrip().padding(.top, -16)
            let parts = parts
            if parts.isEmpty {
                // Scrolls when the panel is too short for it.
                ViewThatFits(in: .vertical) {
                    VStack(spacing: 10) {
                        Spacer(minLength: 0)
                        hint
                        Spacer(minLength: 0)
                        boardSize
                    }
                    ScrollView(.vertical) { VStack(spacing: 10) { hint; boardSize } }
                        .scrollIndicators(.hidden)
                }
            } else if parts.count == 1, let c = parts.first {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 14) {
                        single(c)
                        if doc.viewMode == .pcb || doc.viewMode == .schematic {
                            NumberInputBar(doc: doc, vertical: true, bare: true)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
            } else {
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        // Newest first; the primary (the last picked) is on top.
                        ForEach(Array(parts.reversed().enumerated()), id: \.element.id) { i, c in
                            if i > 0 { Divider().padding(.leading, 56) }
                            row(c, primary: c.name == doc.selection)
                        }
                        if doc.selection != nil {
                            NumberInputBar(doc: doc, vertical: true, bare: true).padding(.top, 12)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: doc.selected) { models.fetch(parts.compactMap(\.modelURL)) }
        .sheet(item: Binding(get: { info.map(SelectedRef.init) }, set: { info = $0?.id })) { ref in
            PartInfoSheet(doc: doc, name: ref.id).studioSheet(palette)
        }
        .animation(.snappy(duration: 0.25), value: doc.selected)
    }

    private var hint: some View {
        VStack(spacing: 8) {
            Label(doc.multiSelect ? "Tap parts on the board to add them." : "Tap a part on the board to select it.",
                  systemImage: "hand.tap")
                .font(.subheadline).foregroundStyle(.secondary)
            if !doc.multiSelect {
                Text("Turn on Select multiple to pick several.").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity).multilineTextAlignment(.center)
    }

    @ViewBuilder private var boardSize: some View {
        if doc.engineReady, doc.compileMs != nil { BoardSizeCard(doc: doc) }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(doc.selected.count > 1 ? "Selected (\(doc.selected.count))" : "Selected").font(.headline)
            Spacer(minLength: 8)
            Button { doc.multiSelect.toggle() } label: {
                Label("Select multiple", systemImage: doc.multiSelect ? "checkmark.circle.fill" : "checkmark.circle")
                    .labelStyle(.iconOnly)
                    .font(.system(size: 17))
                    .foregroundStyle(doc.multiSelect ? palette.accent : .secondary)
                    .frame(width: 34, height: 34).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(doc.multiSelect ? "Stop selecting multiple" : "Select multiple")
            if !doc.selected.isEmpty {
                Button("Clear") { doc.selected = [] }
                    .font(.subheadline.weight(.medium)).foregroundStyle(palette.accent).buttonStyle(.plain)
            }
        }
        .frame(minHeight: 36)
    }

    private func picture(_ c: CircuitModel.Component, size: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.18, style: .continuous).fill(.primary.opacity(0.05))
            if let url = c.modelURL, let img = models.image(for: url) {
                img.resizable().scaledToFit().padding(size * 0.06)
            } else {
                Image(systemName: "cpu").font(.system(size: size * 0.34, weight: .light)).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private func infoButton(_ c: CircuitModel.Component) -> some View {
        Button { info = c.name } label: {
            Image(systemName: "info.circle").font(.system(size: 17)).foregroundStyle(.secondary)
                .frame(width: 34, height: 34).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("About \(c.name)")
    }

    private func details(_ c: CircuitModel.Component) -> String {
        [c.value, c.footprint, c.supplierPart.map { "LCSC \($0)" }].compactMap { $0 }.joined(separator: " · ")
    }

    /// One part: a large picture, what it is and what it's for.
    private func single(_ c: CircuitModel.Component) -> some View {
        let purpose = doc.note(for: c.name)?.purpose
        return HStack(alignment: .top, spacing: 14) {
            picture(c, size: 88)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(c.name).font(.title3.weight(.semibold)).foregroundStyle(palette.accent)
                    Spacer(minLength: 4)
                }
                Text(c.displayPart).font(.subheadline.weight(.medium)).lineLimit(2)
                let d = details(c)
                if !d.isEmpty { Text(d).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                if let purpose, !purpose.isEmpty {
                    Text(purpose).font(.caption).foregroundStyle(.secondary).lineLimit(3).padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            infoButton(c).padding(.top, -6)
        }
        .contextMenu { menu(c) }
    }

    private func row(_ c: CircuitModel.Component, primary: Bool) -> some View {
        let purpose = doc.note(for: c.name)?.purpose
        return HStack(spacing: 10) {
            Button { doc.focusSelected(c.name) } label: {
                HStack(spacing: 10) {
                    picture(c, size: 46)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(c.name).foregroundStyle(primary ? palette.accent : Theme.text)
                            Spacer(minLength: 8)
                            Text(c.displayPart).font(.system(size: 13)).foregroundStyle(primary ? palette.accent : Theme.muted).lineLimit(1)
                        }
                        Text(purpose?.isEmpty == false ? purpose! : details(c))
                            .font(.system(size: 12)).foregroundStyle(Theme.muted).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            infoButton(c)
            Button { doc.selected.removeAll { $0 == c.name } } label: {
                Image(systemName: "xmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 28, height: 34).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Deselect \(c.name)")
        }
        .font(.system(size: 15))
        .padding(.vertical, 6).padding(.horizontal, 6)
        .background(RowBackground(selected: primary))
        .contextMenu { menu(c) }
    }

    @ViewBuilder private func menu(_ c: CircuitModel.Component) -> some View {
        Button("About \(c.name)", systemImage: "info.circle") { info = c.name }
        Button("Show in source", systemImage: "chevron.left.forwardslash.chevron.right") { doc.revealInSource(c.name) }
        Button("Describe with AI", systemImage: "sparkles") { doc.describeWithAgent(c.name) }
    }
}

private struct SelectedRef: Identifiable { let id: String }
