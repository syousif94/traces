import SwiftUI

/// The board studio, laid out like Nurby's part studio on every device: the live view full-bleed,
/// one bar floating at the bottom (back, the Schematic / PCB / 3D / Code switcher, the view's
/// tools, PCB layers, DRC and the panels button; drag it up or down to resize or hide the
/// panels), and one sidebar on the right: the drawer (parts, layers, files, history) above the agent; the
/// parts library opens as a sheet. Drag the gap between them to share the height; drag the gap or the
/// sidebar's left edge sideways to put it away, and pull it back from the right edge. When the
/// window is taller than wide the two panels sit side by side along the bottom instead (drag their
/// top edge to resize or put them away); on a narrow screen they page sideways, with a Selected
/// page first, so the board always stays in sight.
struct StudioWorkspace: View {
    @Bindable var doc: DocumentModel
    var onClose: () -> Void
    @State private var drawerTab: DrawerTab = .parts
    @State private var library = false
    @State private var showSettings = false
    /// The drawer's share of the sidebar's height (the agent gets the rest).
    @AppStorage("sidebarSplit") private var split = 0.5
    @State private var splitStart: Double?
    /// Live sideways drag of the sidebar (points, + = towards the right edge).
    @State private var slide: CGFloat = 0
    @State private var gapAxis: Axis?
    @State private var screen: CGSize = .zero
    /// The size that decides side or bottom panels (ignores the keyboard shortening the screen).
    @State private var layoutSize: CGSize = .zero
    @AppStorage("dockSplit") private var dockShare = 0.42
    @State private var dockStart: Double?
    @State private var dockDrag: CGFloat = 0
    @State private var insets = EdgeInsets()
    /// Which bottom panel is in view when they page sideways (0 selected, 1 drawer, 2 agent).
    @State private var dockPage: Int? = 1
    @State private var keyboardUp = false
    /// A drag on the bar is resizing the panels (vertical) rather than scrolling it.
    @State private var barAxis: Axis?
    /// A finger is held on the bar reading names: its drag doesn't move the panels.
    @State private var barScrubbing = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var hSize
    private var compact: Bool { hSize == .compact }
    #else
    private let compact = false
    #endif

    private var showSidebar: Bool {
        get { doc.showAgentPanel }
        nonmutating set { doc.showAgentPanel = newValue }
    }

    private let sidebarWidth: CGFloat = 380
    private let margin: CGFloat = 12
    private let gap: CGFloat = 12
    /// The bar and the space under it.
    private let barBand: CGFloat = 56 + 14
    private let dockPanelMax: CGFloat = 440
    private let dockPanelMin: CGFloat = 300
    #if os(macOS)
    /// Room for the window's traffic lights above the back button.
    private let topInset: CGFloat = 30
    #else
    private let topInset: CGFloat = 0
    #endif

    private var narrow: Bool { compact || (screen.width > 0 && screen.width < 700) }
    private var docked: Bool { layoutSize.height > layoutSize.width }
    private var typingDocked: Bool { docked && keyboardUp }
    private var dockPaged: Bool { screen.width - margin * 2 < dockPanelMin * 2 + gap }
    /// The whole width, including a side safe area (the Duo's outer screen keeps its camera down the
    /// right edge, but the bottom of that strip is free for the bar and the panels).
    private var fullWidth: CGFloat { screen.width + insets.leading + insets.trailing }
    /// Paged panels take 80% of the width, so the ones beside peek in equally on both sides.
    private var dockPanelWidth: CGFloat { max(min((fullWidth * 0.8).rounded(), dockPanelMax), 200) }
    /// On a narrow docked screen the button that brings the panels back sits beside the bar.
    private var buttonBesideBar: Bool { docked && narrow }
    private var dockHeight: CGFloat { (screen.height * dockShare).rounded() }
    private var dockOff: CGFloat { dockHeight + margin * 2 + insets.bottom + 16 }
    private var dockOffset: CGFloat { min(max((showSidebar ? 0 : dockOff) + dockDrag, 0), dockOff) }
    private var dockVisible: CGFloat { docked ? max(dockHeight + margin - dockOffset, 0) : 0 }
    private var sidebarOff: CGFloat { sidebarWidth + margin * 2 + insets.trailing + 16 }
    private var sidebarOffset: CGFloat { min(max((showSidebar ? 0 : sidebarOff) + slide, 0), sidebarOff) }
    private var sidebarAway: Bool { docked ? dockOffset > 0 : sidebarOffset > 0 }
    /// Width the side sidebar covers (0 when docked or put away).
    private var sideCover: CGFloat { docked ? 0 : max(sidebarWidth + margin * 2 - sidebarOffset, 0) }

    private var palette: Palette { .for(doc.viewMode) }

    var body: some View {
        ZStack {
            palette.canvas.ignoresSafeArea()
            LiveView(doc: doc, compact: narrow, fitInsets: fitInsets)
                .ignoresSafeArea()

            selectionOverlay
            bar

            if docked { dock } else { side }
        }
        .environment(\.palette, palette)
        .environment(\.colorScheme, palette.scheme)
        .tint(palette.accent)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            screen = size
            if size.width != layoutSize.width || size.height >= layoutSize.height {
                layoutSize = size
            } else {
                // Only shorter: the keyboard, unless it is still down a moment later.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    if !keyboardUp && screen.height < layoutSize.height { layoutSize = screen }
                }
            }
        }
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { insets = $0 }
        #if os(iOS)
        // Up only when an on-screen keyboard really covers the screen: with a hardware keyboard
        // iPadOS still "shows" one (the shortcuts bar or nothing at all), and the bar must stay.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { keyboardChanged($0) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
        .statusBarHidden(true)
        #endif
        .workspaceChrome(doc)
        .sheet(isPresented: $showSettings) { SettingsView(doc: doc) }
        // The parts picker is its own sheet, over the board and panels.
        .sheet(isPresented: $library) {
            PartsLibraryPanel(doc: doc, close: closeLibrary, openSettings: { library = false; showSettings = true })
                .studioSheet(palette)
                #if os(macOS)
                .frame(minWidth: 560, idealWidth: 620, minHeight: 620, idealHeight: 720)
                #else
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                #endif
        }
        #if os(macOS)
        .onAppear { MCPServer.shared.document = doc }
        #endif
    }

    /// What the bar and panels cover: the views fit, centre and zoom the board in the rest. The views
    /// ignore the safe area but the bar keeps above it, so its bottom inset counts.
    private var fitInsets: EdgeInsets {
        EdgeInsets(top: margin + topInset, leading: 0,
                   bottom: (typingDocked ? 0 : barBand + insets.bottom) + dockVisible + margin,
                   trailing: sideCover)
    }

    // MARK: Selection

    private var showsSelectionCard: Bool {
        doc.viewMode == .pcb && doc.selection != nil && !(docked && dockPaged && dockOffset == 0)
    }

    /// The selected part's exact position, top left of the open area.
    private var selectionOverlay: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading) {
                if showsSelectionCard {
                    NumberInputBar(doc: doc, vertical: true)
                        .frame(width: 350, alignment: .leading)
                        .transition(.scale(scale: 0.92, anchor: .topLeading).combined(with: .opacity))
                }
                Spacer(minLength: 0)
            }
            .padding(margin)
            .padding(.top, topInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !docked { Color.clear.frame(width: sideCover).allowsHitTesting(false) }
        }
        .animation(.snappy(duration: 0.25), value: doc.selection)
    }

    // MARK: Bar

    /// Brings the panels back once they're put away (while they show, their own header hides them).
    private var panelsButton: some View {
        PanelsButton(shown: false,
                     symbol: docked ? "rectangle.bottomhalf.inset.filled" : "sidebar.right",
                     blocked: barAxis == .vertical,
                     action: reveal)
    }

    /// The bar, centred in the part of the screen the panels leave open, above the dock. While the
    /// panels are away, the button that brings them back sits above the bar's right end.
    private var bar: some View {
        HStack(spacing: 0) {
            VStack(alignment: .trailing, spacing: 10) {
                Spacer()
                if sidebarAway && !buttonBesideBar {
                    panelsButton.transition(.scale(scale: 0.6).combined(with: .opacity))
                }
                if doc.tool == .place && doc.viewMode == .pcb { PlacingChip(doc: doc).frame(maxWidth: .infinity) }
                HStack(spacing: gap) {
                    StudioBar(doc: doc, short: narrow, blocked: barAxis == .vertical,
                              back: onClose, addPart: openLibrary, ask: ask,
                              scrubbing: { barScrubbing = $0 })
                        .fixedSize(horizontal: false, vertical: true)
                    if sidebarAway && buttonBesideBar {
                        panelsButton.transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
            }
            .simultaneousGesture(barDrag)
            .animation(.snappy(duration: 0.3), value: sidebarAway)
            .padding(.horizontal, margin)
            .padding(.bottom, 14 + dockVisible)
            // While typing to the agent the keyboard takes the room the bar had.
            .opacity(typingDocked ? 0 : 1)
            .allowsHitTesting(!typingDocked)
            .animation(.easeOut(duration: 0.2), value: typingDocked)
            .frame(maxWidth: .infinity)
            if !docked { Color.clear.frame(width: sideCover).allowsHitTesting(false) }
        }
        // Docked (portrait), the side insets are only a camera strip up top: use the bottom of it.
        .ignoresSafeArea(.container, edges: docked ? .horizontal : [])
    }

    /// Up or down on the bar does what the panels' top edge does: resize them, or drag them away
    /// and back. In the side layout, down puts the sidebar away and up brings it back. Sideways
    /// drags are left to the bar's own scrolling, and taps to its buttons.
    private var barDrag: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .onChanged { v in
                if barAxis == nil && barScrubbing { barAxis = .horizontal }
                if barAxis == nil { barAxis = abs(v.translation.height) > abs(v.translation.width) ? .vertical : .horizontal }
                if barAxis == .vertical && docked { dockResize(v) }
            }
            .onEnded { v in
                if barAxis == .vertical {
                    if docked { dockSettle(v) }
                    else if v.predictedEndTranslation.height > 60 { hide() }
                    else if v.predictedEndTranslation.height < -60 { reveal() }
                }
                // Let go after the button under the finger has seen the lift (and stayed blocked).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { barAxis = nil }
            }
    }

    // MARK: Panels

    private var editor: some View {
        DrawerPanel(doc: doc, tab: $drawerTab, hide: hide,
                    hideSymbol: docked ? "rectangle.bottomhalf.inset.filled" : "sidebar.right",
                    addPart: openLibrary, ask: { ask("") }, openSettings: { showSettings = true })
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .clipShape(.rect(cornerRadius: Theme.panelRadius, style: .continuous))
            .glassEffect(in: .rect(cornerRadius: Theme.panelRadius))
    }

    private var agentPanel: some View {
        AgentPanel(doc: doc, compact: narrow, openSettings: { showSettings = true })
            .clipShape(.rect(cornerRadius: Theme.panelRadius, style: .continuous))
            .glassEffect(in: .rect(cornerRadius: Theme.panelRadius))
    }

    /// Drawer above, agent below, with the gap between them as the (invisible) divider.
    private var side: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            GeometryReader { geo in
                let total = max(geo.size.height - gap, 1)
                let top = min(max(total * split, 140), max(total - 180, 140))
                VStack(spacing: 0) {
                    editor.frame(height: top)
                    Color.clear
                        .frame(height: gap)
                        .contentShape(.rect.inset(by: -6))
                        .gesture(gapDrag(total: total))
                        .accessibilityLabel("Resize")
                    agentPanel.frame(maxHeight: .infinity)
                }
            }
            .frame(width: sidebarWidth)
            .overlay(alignment: .leading) { slideHandle.offset(x: -margin - 6) }
            .padding(margin)
            .padding(.top, topInset)
            .offset(x: sidebarOffset)
        }
        .overlay(alignment: .trailing) {
            if sidebarOffset > 0 { slideHandle }   // pull it back from the right edge
        }
    }

    /// Drawer and agent side by side along the bottom, under the tools.
    private var dock: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            Group {
                if dockPaged {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: gap) {
                            selectedCard.frame(width: dockPanelWidth, height: dockHeight).id(0)
                            editor.frame(width: dockPanelWidth, height: dockHeight).id(1)
                            agentPanel.frame(width: dockPanelWidth, height: dockHeight).id(2)
                        }
                        .scrollTargetLayout()
                    }
                    .scrollTargetBehavior(.viewAligned)
                    .scrollPosition(id: $dockPage)
                    .defaultScrollAnchor(.center)
                    .contentMargins(.horizontal, (fullWidth - dockPanelWidth) / 2, for: .scrollContent)
                    .scrollClipDisabled()
                    .padding(.horizontal, -margin)
                } else {
                    HStack(spacing: gap) {
                        editor.frame(maxWidth: .infinity).frame(height: dockHeight)
                        agentPanel.frame(maxWidth: .infinity).frame(height: dockHeight)
                    }
                }
            }
            .frame(height: dockHeight)
            .overlay(alignment: .top) { dockHandle.offset(y: -13) }
            .padding(margin)
            .offset(y: dockOffset)
        }
        .ignoresSafeArea(.container, edges: .horizontal)
        .overlay(alignment: .bottom) {
            if dockOffset > 0 { dockHandle }   // pull them back up from the bottom edge
        }
    }

    /// On a narrow screen, the first page: the selected part with its exact position.
    private var selectedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Selected").font(.headline)
                Spacer(minLength: 8)
                if doc.selection != nil {
                    Button("Clear") { doc.select(nil) }.font(.subheadline.weight(.medium)).foregroundStyle(palette.accent).buttonStyle(.plain)
                }
            }
            .frame(minHeight: 36)
            if let s = doc.selection, let c = doc.circuit.component(named: s) {
                Text(c.displayPart).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                if let sp = c.supplierPart { Text("LCSC \(sp)").font(.caption.monospaced()).foregroundStyle(.secondary) }
                NumberInputBar(doc: doc, vertical: true, bare: true)
                Spacer(minLength: 0)
            } else {
                Spacer(minLength: 0)
                Label("Tap a part on the board to select it.", systemImage: "hand.tap")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).multilineTextAlignment(.center)
                Spacer(minLength: 0)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glassEffect(in: .rect(cornerRadius: Theme.panelRadius))
    }

    // MARK: Gestures

    private var dockHandle: some View {
        Color.clear
            .frame(maxWidth: .infinity).frame(height: 14)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global).onChanged(dockResize).onEnded(dockSettle))
    }

    private func dockResize(_ v: DragGesture.Value) {
        guard showSidebar, screen.height > 0 else { dockDrag = v.translation.height; return }
        let start = dockStart ?? dockShare
        dockStart = start
        let want = start - v.translation.height / screen.height
        let lo = 0.22, hi = 0.75
        if want < lo { dockShare = lo; dockDrag = (lo - want) * screen.height }
        else { dockShare = min(want, hi); dockDrag = 0 }
    }

    private func dockSettle(_ v: DragGesture.Value) {
        let off = dockOff
        withAnimation(.spring(duration: 0.35)) {
            if showSidebar {
                if dockDrag > 80 || (dockDrag > 0 && v.predictedEndTranslation.height - v.translation.height > 150) { showSidebar = false }
            } else {
                showSidebar = off + v.predictedEndTranslation.height < off * 0.6
            }
            dockDrag = 0
        }
        dockStart = nil
    }

    /// Up/down shares the height between drawer and agent; sideways slides the sidebar.
    private func gapDrag(total: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { v in
                if gapAxis == nil { gapAxis = abs(v.translation.width) > abs(v.translation.height) ? .horizontal : .vertical }
                if gapAxis == .vertical {
                    let start = splitStart ?? split
                    splitStart = start
                    split = min(max(start + v.translation.height / total, 0.12), 0.88)
                } else {
                    slide = v.translation.width
                }
            }
            .onEnded { v in
                if gapAxis == .horizontal { settleSlide(v) }
                gapAxis = nil
                splitStart = nil
            }
    }

    private var slideHandle: some View {
        Color.clear
            .frame(width: 22).frame(maxHeight: .infinity)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .global)
                .onChanged { slide = $0.translation.width }
                .onEnded(settleSlide))
    }

    private func settleSlide(_ v: DragGesture.Value) {
        let off = sidebarOff
        let end = (showSidebar ? 0 : off) + v.predictedEndTranslation.width
        withAnimation(.spring(duration: 0.35)) {
            showSidebar = end < off / 2
            slide = 0
        }
    }

    // MARK: Actions

    #if os(iOS)
    private func keyboardChanged(_ n: Notification) {
        guard let end = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first
        else { return }
        let frame = window.convert(end, from: window.screen.coordinateSpace)
        keyboardUp = frame.intersection(window.bounds).height > 150
    }
    #endif

    private func hide() { withAnimation(.spring) { showSidebar = false } }
    private func reveal() { withAnimation(.spring) { showSidebar = true } }

    private func openLibrary() { library = true }

    private func closeLibrary() { library = false }

    /// A tool that asks the agent: send it, or (empty) bring the composer up.
    private func ask(_ prompt: String) {
        reveal()
        withAnimation { dockPage = 2 }
        if prompt.isEmpty { return }
        doc.agent.send(prompt)
    }
}
