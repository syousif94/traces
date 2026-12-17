import SwiftUI

/// The full-bleed views under the floating bar and panels. All four stay loaded, so switching is
/// instant and cross-fades, and each keeps its own zoom. `fitInsets` is the room the bar and panels
/// cover: the 2D views fit and centre the board in what is left, the 3D view is stretched past the
/// screen edges so its centre is the middle of the open area, and the code editor is padded clear.
struct LiveView: View {
    @Bindable var doc: DocumentModel
    var compact = false
    var fitInsets = EdgeInsets()
    /// How far the board views slide up for the keyboard; the code editor gives up the room instead.
    var lift: CGFloat = 0
    var body: some View {
        ZStack {
            layer(.schematic) { SchematicView(doc: doc, fitInsets: fitInsets).offset(y: -lift) }
            layer(.pcb) { PCBView(doc: doc, compact: compact, fitInsets: fitInsets).offset(y: -lift) }
            layer(.threeD) {
                Board3DView(doc: doc)
                    .padding(.leading, -max(fitInsets.trailing - fitInsets.leading, 0))
                    .padding(.trailing, -max(fitInsets.leading - fitInsets.trailing, 0))
                    .padding(.top, -max(fitInsets.bottom - fitInsets.top, 0))
                    .padding(.bottom, -max(fitInsets.top - fitInsets.bottom, 0))
                    .offset(y: -lift)
            }
            layer(.code) {
                CodePane(doc: doc)
                    .clipShape(.rect(cornerRadius: 24, style: .continuous))
                    .padding(.top, max(fitInsets.top, 12)).padding(.leading, max(fitInsets.leading, 12))
                    .padding(.trailing, max(fitInsets.trailing, 12)).padding(.bottom, max(fitInsets.bottom + lift * 2, 12))
                    .background(Palette.code.canvas)
            }
        }
        .animation(.easeOut(duration: 0.25), value: lift)
    }

    private func layer(_ mode: ViewMode, @ViewBuilder _ content: () -> some View) -> some View {
        let on = doc.viewMode == mode
        return content()
            .opacity(on ? 1 : 0)
            .scaleEffect(on ? 1 : 0.985)
            .allowsHitTesting(on)
            .accessibilityHidden(!on)
            .zIndex(on ? 1 : 0)
    }
}

/// The one bar of the studio, at the bottom: the view switcher, the view's tools, the PCB
/// layers and design-rule status, in groups with dividers. It scrolls sideways when it doesn't fit,
/// and reports the width it wants so the studio can move the panels button (`PanelsButton`) above it.
/// Dragging it up or down resizes or hides the panels (the studio does that); `blocked` is set while
/// it does, so the tool under the finger doesn't run on release. Each tool is an icon over its name
/// (`BarLabel`, as in Nurby).
struct StudioBar: View {
    @Environment(\.palette) private var palette
    @Bindable var doc: DocumentModel
    var short = false
    var blocked = false
    var ask: (String) -> Void
    /// The width the bar's contents want, unscrolled.
    var contentWidth: (CGFloat) -> Void = { _ in }

    private let barLayers: [PCBLayer] = [.topCopper, .bottomCopper, .silk, .ratsnest]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                switcher
                if !tools.isEmpty {
                    divider
                    ForEach(tools, id: \.name) { item($0) }
                }
                if doc.viewMode == .pcb {
                    divider
                    ForEach(barLayers) { l in layerToggle(l) }
                }
                divider
                drc
            }
            .padding(.horizontal, 6)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth($0) }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(height: 56)
        .clipShape(.capsule)
        .glassEffect(in: .capsule)
    }

    // MARK: Groups

    private var switcher: some View {
        HStack(spacing: 2) {
            ForEach(ViewMode.allCases) { m in
                Button { if !blocked { withAnimation(.snappy(duration: 0.3)) { doc.viewMode = m } } } label: {
                    Text(short ? m.short : m.rawValue)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1).fixedSize()
                        .padding(.horizontal, short ? 10 : 13).frame(height: 40)
                        .background(doc.viewMode == m ? palette.accent.opacity(0.16) : .clear, in: .capsule)
                        .foregroundStyle(doc.viewMode == m ? palette.accent : Color.secondary)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(m.rawValue)
                .accessibilityAddTraits(doc.viewMode == m ? .isSelected : [])
            }
        }
        .padding(.horizontal, 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("View")
    }

    /// `hint` is what VoiceOver says when that is more than the name.
    private struct Tool { let name: String; let symbol: String; var active = false; var hint: String?; let run: () -> Void }

    private var tools: [Tool] {
        let pick = { (t: CanvasTool) in Tool(name: t.label, symbol: t.icon, active: doc.tool == t) { select(t) } }
        let fit = Tool(name: "Fit", symbol: "arrow.up.left.and.arrow.down.right") { doc.fitRequested += 1 }
        switch doc.viewMode {
        case .schematic:
            return [pick(.select), Tool(name: "Ask", symbol: "sparkles", hint: "Ask about the schematic") { ask("") }, fit]
        case .pcb:
            return [pick(.select), pick(.route), pick(.via), pick(.measure),
                    Tool(name: "Autoroute", symbol: "point.3.filled.connected.trianglepath.dotted") { ask("Route every unrouted connection, then run DRC.") },
                    Tool(name: "Fix DRC", symbol: "checkmark.shield") { ask("Fix the DRC errors.") },
                    fit]
        case .threeD:
            return [Tool(name: "Ask", symbol: "sparkles", hint: "Ask about the board") { ask("") }]
        case .code:
            return [Tool(name: "Ask", symbol: "sparkles", hint: "Ask about the code") { ask("") }]
        }
    }

    private func layerToggle(_ l: PCBLayer) -> some View {
        let on = doc.layerVisible[l] ?? true
        return Button { if !blocked { doc.layerVisible[l] = !on } } label: {
            BarLabel(name: l.rawValue) {
                ZStack {
                    Circle().fill(l.color.opacity(on ? 1 : 0.18))
                    Circle().strokeBorder(l.color, lineWidth: 1.5)
                }
                .frame(width: 14, height: 14)
            }
            .foregroundStyle(on ? Color.primary : Color.secondary)
        }
        .buttonStyle(OpButtonStyle())
        .accessibilityLabel("\(l.rawValue): \(on ? "shown" : "hidden")")
    }

    private var drc: some View {
        Button { if !blocked { doc.showDRC = true } } label: {
            BarLabel(name: "Design rules") {
                if doc.drcRunning || doc.compiling { ProgressView().controlSize(.small) }
                else {
                    HStack(spacing: 5) {
                        Circle().fill(drcColor).frame(width: 8, height: 8)
                        Text(drcLabel).font(.subheadline.weight(.semibold))
                    }
                }
            }
        }
        .buttonStyle(OpButtonStyle())
        .accessibilityLabel("Design rule check: \(doc.drcErrors) errors, \(doc.drcWarnings) warnings")
    }

    private var drcColor: Color {
        !doc.compileErrors.filter { $0.type == "compile_error" }.isEmpty || doc.drcErrors > 0 ? Theme.danger : doc.drcWarnings > 0 ? Theme.warning : Theme.success
    }

    private var drcLabel: String {
        if doc.compileErrors.contains(where: { $0.type == "compile_error" }) { return "Error" }
        let n = doc.drcErrors > 0 ? doc.drcErrors : doc.drcWarnings
        return n > 0 ? "\(n)" : "OK"
    }

    // MARK: Pieces

    private var divider: some View {
        Rectangle().fill(.primary.opacity(0.14)).frame(width: 1, height: 24).padding(.horizontal, 5)
    }

    private func item(_ t: Tool) -> some View {
        Button { if !blocked { t.run() } } label: {
            BarLabel(name: t.name, on: t.active) { Image(systemName: t.symbol).font(.system(size: 17)) }
                .foregroundStyle(t.active ? palette.accent : Color.primary)
        }
        .buttonStyle(OpButtonStyle())
        .accessibilityLabel(t.hint ?? t.name)
        .accessibilityAddTraits(t.active ? .isSelected : [])
    }

    private func select(_ t: CanvasTool) {
        doc.tool = t; doc.measureA = nil; doc.measureB = nil; doc.routeFrom = nil
    }
}

/// Show or hide the panels, in its own glass circle beside the bar (above it when space is tight).
struct PanelsButton: View {
    @Environment(\.palette) private var palette
    var shown: Bool
    var symbol: String
    var blocked = false
    var action: () -> Void
    var body: some View {
        let name = shown ? "Hide panels" : "Show panels"
        Button { if !blocked { action() } } label: {
            Image(systemName: symbol).font(.system(size: 19))
                .foregroundStyle(shown ? palette.accent : Color.primary)
                .frame(width: 56, height: 56).contentShape(.circle)
        }
        .buttonStyle(OpButtonStyle())
        .glassEffect(in: .circle)
        .accessibilityLabel(name)
        .accessibilityAddTraits(shown ? .isSelected : [])
    }
}

/// While the Place tool holds a part: what it is, place it in the middle, or stop.
struct PlacingChip: View {
    @Environment(\.palette) private var palette

    @Bindable var doc: DocumentModel
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "hand.tap").foregroundStyle(palette.accent)
            VStack(alignment: .leading, spacing: 0) {
                Text(doc.placePart.label).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text("Tap the board to place").font(.caption).foregroundStyle(.secondary)
            }
            Button("Centre") { Task { await doc.placeAtCentre() } }
                .font(.subheadline.weight(.semibold)).buttonStyle(.plain).foregroundStyle(palette.accent)
            Button { doc.tool = .select } label: { HeaderIcon(symbol: "xmark") }
                .buttonStyle(.plain).accessibilityLabel("Stop placing")
        }
        .padding(.leading, 16).padding(.trailing, 8).frame(height: 52)
        .glassEffect(in: .capsule)
    }
}

/// A control in the bar: its icon (or other mark) over its name. `on` tints it and puts a circle
/// behind the icon (the tool in use); pressing it shows the circle too. Same as Nurby's.
struct BarLabel<Icon: View>: View {
    let name: String
    var on = false
    @ViewBuilder var icon: Icon
    @Environment(\.palette) private var palette
    @Environment(\.barPressed) private var pressed
    var body: some View {
        VStack(spacing: 0) {
            icon.frame(minWidth: 33).frame(height: 33)
                .background {
                    Circle().fill(palette.accent.opacity(on || pressed ? 0.18 : 0)).frame(width: 33, height: 33)
                }
            Text(name).font(.system(size: 10, weight: .medium)).lineLimit(1)
        }
        .fixedSize()
        .padding(.horizontal, 6)
        .frame(minWidth: 44).frame(height: 48)
        .contentShape(.rect)
    }
}

extension EnvironmentValues {
    /// The bar button this label is in is pressed (`OpButtonStyle`).
    @Entry var barPressed = false
}

/// A tool button in a bar: circled while pressed, dimmed while disabled.
struct OpButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { OpButtonBody(configuration: configuration) }

    private struct OpButtonBody: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .opacity(!enabled ? 0.35 : configuration.isPressed ? 0.7 : 1)
                .environment(\.barPressed, configuration.isPressed)
        }
    }
}

/// Banner + DRC sheet + export flow, shared by all layouts.
struct WorkspaceChrome: ViewModifier {
    @Bindable var doc: DocumentModel
    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let b = doc.banner { BannerView(banner: b).padding(.top, 20).onTapGesture { doc.banner = nil } }
            }
            .animation(.snappy, value: doc.banner)
            .sheet(isPresented: $doc.showDRC) { DRCSheet(doc: doc) }
            .exportFlow(doc)
            .focusedSceneValue(\.document, doc)
    }
}

extension FocusedValues {
    @Entry var document: DocumentModel?
}

extension View {
    func workspaceChrome(_ doc: DocumentModel) -> some View { modifier(WorkspaceChrome(doc: doc)) }
}
