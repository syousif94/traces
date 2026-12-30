import SwiftUI

/// The board studio, laid out like Nurby's part studio on every device: the live view full-bleed,
/// a back button (top left; in the drawer's header when the panels are along the bottom, as in Nurby,
/// and on the Mac, where the sidebar runs up to the top of the window),
/// one bar floating at the bottom (the Schematic / PCB / 3D / Code switcher, the view's
/// tools, PCB layers, DRC and the panels button; drag it up or down to resize or hide the
/// panels), and one sidebar on the right: the drawer (parts, layers, files, history) above the agent; the
/// parts library opens as a sheet. Each panel is a fixed 80% of the height
/// (not resizable; together they scroll); drag the sidebar's left edge sideways to put it away, and pull it
/// back from the right edge. When the
/// window is taller than wide the panels sit along the bottom instead (drag their top edge to resize
/// or put them away) and page sideways: Selected first, the drawer in the middle (where they open)
/// and the agent last, so the board always stays in sight.
/// On the Mac (window wider than tall, `split`) the drawer is on the left, from the top of the window down to the
/// bar, which sits centred along the bottom; it hides, and its inner edge drags to set its width. The agent is a
/// Chat button in the bottom right corner that grows into the chat (`HoverChat`).
struct StudioWorkspace: View {
    @Bindable var doc: DocumentModel
    var onClose: () -> Void
    @State private var drawerTab: DrawerTab = .parts
    @State private var library = false
    @State private var showSettings = false
    /// The Mac's chat (`HoverChat`): open, and held open after the pointer leaves.
    @State private var chatOpen = false
    @State private var chatPinned = false
    /// The Mac's panel widths, set by dragging their edges.
    @AppStorage("macDrawerWidth") private var drawerWidth = 300.0
    @AppStorage("macChatWidth") private var chatWidth = 480.0
    @State private var widthStart: Double?
    /// Each stacked side panel is a fixed 80% of the sidebar's height (not resizable); together
    /// they are taller than it, so the sidebar scrolls.
    private let sidePanelShare: CGFloat = 0.8
    /// Live sideways drag of the sidebar (points, + = towards the right edge).
    @State private var slide: CGFloat = 0
    @State private var screen: CGSize = .zero
    /// The size that decides side or bottom panels (ignores the keyboard shortening the screen).
    @State private var layoutSize: CGSize = .zero
    @AppStorage("dockSplit") private var dockShare = 0.42
    @State private var dockStart: Double?
    @State private var dockDrag: CGFloat = 0
    @State private var insets = EdgeInsets()
    /// The bottom safe area without the keyboard.
    @State private var restBottom: CGFloat = 0
    /// Which bottom panel is in view when they page sideways (0 selected, 1 drawer, 2 agent).
    @State private var dockPage: Int? = 1
    @State private var keyboardUp = false
    #if os(iOS)
    /// Where the keyboard last said it would be (screen coordinates).
    @State private var keyboardFrame: CGRect = .zero
    #endif
    /// A drag on the bar is resizing the panels (vertical) rather than scrolling it.
    @State private var barAxis: Axis?
    /// A drag on the bar is under way; resets by itself if the system takes the touch away.
    @GestureState private var barDragging = false
    /// The bottom panels are paging sideways: a pill above the bar shows it drags up and down.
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

    #if os(macOS)
    private let mac = true
    #else
    private let mac = false
    #endif
    /// The Mac's layout: drawer left (above the bar), the chat growing out of a button bottom right.
    private var split: Bool { mac && !docked && layoutSize.width >= 760 }
    /// The drawer's width on the Mac as shown: what was dragged, held to what the window has room for.
    private var drawerW: CGFloat { min(max(drawerWidth, Self.panelWidths.lowerBound), max(screen.width * 0.36, Self.panelWidths.lowerBound)) }
    private static var panelWidths: ClosedRange<Double> { 240...560 }
    /// The width the drawer covers in the Mac's layout (0 when put away).
    private var drawerCover: CGFloat { split && showSidebar ? drawerW + margin * 2 : 0 }
    /// The Mac's chat: half the window's height, held to what is above the bar.
    private var chatHeight: CGFloat { min(max((screen.height * 0.5).rounded(), 320), max(screen.height - 14 - 56 - gap - margin, 200)) }
    /// The room right of the drawer.
    private var chatRoom: CGFloat { screen.width - max(drawerCover, margin) - margin }
    /// How far what shows just above the middle of the bar moves up: over the open chat, when it reaches that far in.
    private var chatLift: CGFloat {
        let left = screen.width - margin - HoverChat<EmptyView>.shown(chatWidth, max: chatRoom)
        return split && chatOpen && left < screen.width / 2 + 220 ? chatHeight + gap : 0
    }
    /// The window's buttons (close, minimise, zoom) sit over the drawer's top left corner on the Mac.
    private let windowButtons: CGFloat = 26

    private let sidebarWidth: CGFloat = 380
    private let margin: CGFloat = 12
    private let gap: CGFloat = 12
    /// The bar and the space under it.
    private let barBand: CGFloat = 56 + 14
    /// The bottom safe area under the bar: none beside the sidebar, where the bar sits right at the
    /// bottom of the screen, in the home indicator's strip.
    private var barInset: CGFloat { docked ? restBottom : 0 }
    private let dockPanelMax: CGFloat = 640
    /// How much of the panels beside the one in view peeks in on each side.
    private let dockPeek: CGFloat = 10
    #if os(macOS)
    /// Room for the window's traffic lights above the selection card (the sidebar, on the right,
    /// runs up to the top margin).
    private let topInset: CGFloat = 30
    /// The back button sits in the drawer's header on the Mac in both layouts.
    private let backInDrawer = true
    #else
    private let topInset: CGFloat = 0
    private let backInDrawer = false
    #endif
    /// The drawer's header has the back button (panels along the bottom, or the Mac's sidebar).
    private var backInHeader: Bool { docked || backInDrawer }

    private var narrow: Bool { compact || (screen.width > 0 && screen.width < 700) }
    private var docked: Bool { layoutSize.height > layoutSize.width }
    /// How far the canvas slides up while typing, so its middle is the middle of what the keyboard
    /// (and the panels along the bottom) leave open. It moves rather than refits. As in Nurby.
    private var keyboardLift: CGFloat { keyboardUp ? max((insets.bottom - barBand - barInset) / 2, 0) : 0 }
    /// The whole width, including a side safe area (the Duo's outer screen keeps its camera down the
    /// right edge, but the bottom of that strip is free for the bar and the panels).
    private var fullWidth: CGFloat { screen.width + insets.leading + insets.trailing }
    /// Paged panels take nearly the whole width, leaving the ones beside peeking in equally on both sides.
    private var dockPanelWidth: CGFloat { max(min((fullWidth - (dockPeek + gap) * 2).rounded(), dockPanelMax), 200) }
    /// On a narrow docked screen the button that brings the panels back sits beside the bar.
    private var buttonBesideBar: Bool { docked && narrow }
    private var dockHeight: CGFloat { (screen.height * dockShare).rounded() }
    private var dockOff: CGFloat { dockHeight + margin * 2 + insets.bottom + 16 }
    private var dockOffset: CGFloat { min(max((showSidebar ? 0 : dockOff) + dockDrag, 0), dockOff) }
    private var dockVisible: CGFloat { docked ? max(dockHeight + margin - dockOffset, 0) : 0 }
    private var sidebarOff: CGFloat { sidebarWidth + margin * 2 + 16 }   // it runs under the right safe area
    /// The camera's strip down the right side (the closed iPhone Duo held with the camera on the
    /// right; it stays with the status bar hidden). The side sidebar runs under it to the screen
    /// edge; only its bottom, the agent's input, keeps clear of the camera there.
    private var cameraStrip: CGFloat { docked ? 0 : insets.trailing }
    private var sidebarOffset: CGFloat { min(max((showSidebar ? 0 : sidebarOff) + slide, 0), sidebarOff) }
    private var sidebarAway: Bool { docked ? dockOffset > 0 : split ? !showSidebar : sidebarOffset > 0 }
    /// Width the side sidebar covers (0 when docked or put away).
    private var sideCover: CGFloat { docked ? 0 : max(sidebarWidth + margin * 2 - sidebarOffset, 0) }

    private var palette: Palette { .for(doc.viewMode) }

    var body: some View {
        ZStack {
            palette.canvas.ignoresSafeArea()
                .onAppear(perform: openOnChat)
                .onChange(of: doc.opensOnChat) { _, _ in openOnChat() }
            // An overlay, so the views never size the studio: their padding follows its insets, and
            // growing it past the screen would change those again (a layout loop with the keyboard up).
            Color.clear
                .overlay { LiveView(doc: doc, compact: narrow, fitInsets: fitInsets, lift: keyboardLift) }
                .ignoresSafeArea()

            selectionOverlay
            bar
            if docked { barGrip }

            if docked { dock } else if split { splitPanels; hoverChat } else { side }
        }
        // The Mac window's (empty) toolbar is not room to keep clear of: `topInset` is, where the window's buttons are.
        .ignoresSafeArea(.container, edges: mac ? .top : [])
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
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: {
            insets = $0
            if !keyboardUp && $0.bottom < 100 { restBottom = $0.bottom }   // more is a keyboard on its way out
        }
        #if os(iOS)
        // Up only while an on-screen keyboard really covers part of the screen: with a hardware keyboard
        // iPadOS still "shows" one (the shortcuts bar or nothing at all), and a keyboard left over from
        // before a rotation doesn't count, so the bar never stays hidden.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { keyboardMoved($0) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { keyboardMoved($0) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in keyboardUp = false }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            // After a rotation the keyboard announces itself again if it is still up.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { checkKeyboard() }
        }
        // Over the keyboard: Done puts it away.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if keyboardUp { keyboardDone.transition(.opacity.combined(with: .move(edge: .bottom))) }
        }
        .animation(.easeOut(duration: 0.2), value: keyboardUp)
        .statusBarHidden(true)
        #endif
        .workspaceChrome(doc)
        .settings(isPresented: $showSettings, doc: doc)
        // The parts picker is its own sheet, over the board and panels.
        .sheet(isPresented: $library) {
            PartsLibraryPanel(doc: doc, close: closeLibrary)
                .studioSheet(palette)
                #if os(macOS)
                .frame(minWidth: 560, idealWidth: 620, minHeight: 620, idealHeight: 720)
                #else
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                #endif
        }
    }

    /// What the bar and panels cover: the views fit, centre and zoom the board in the rest. The views
    /// ignore the safe area but the bar keeps above it, so its bottom inset counts. The keyboard doesn't:
    /// the views slide up for it (`keyboardLift`).
    private var fitInsets: EdgeInsets {
        if split { return EdgeInsets(top: margin, leading: drawerCover, bottom: barBand + margin, trailing: 0) }
        return EdgeInsets(top: margin + topInset, leading: 0,
                          bottom: barBand + barInset + dockVisible + margin,
                          trailing: sideCover)
    }

    // MARK: Selection

    private var showsSelectionCard: Bool {
        // Docked, the Selected page has it (and on a narrow screen the card would cover the board).
        doc.viewMode == .pcb && doc.selection != nil && !(docked && dockOffset == 0 && (narrow || dockPage == 0))
    }

    /// Back to all projects, then the selected part's exact position, top left of the open area.
    private var selectionOverlay: some View {
        HStack(spacing: 0) {
            if split { Color.clear.frame(width: drawerCover).allowsHitTesting(false) }
            VStack(alignment: .leading) {
                HStack(alignment: .top, spacing: 10) {
                    // Its own button only when the header that has it is away.
                    if !docked && (!backInHeader || sidebarAway) {
                        backButton.transition(.scale(scale: 0.6, anchor: .topLeading).combined(with: .opacity))
                    }
                    if split && sidebarAway {
                        PanelsButton(shown: false, symbol: "sidebar.left", name: "Show drawer", action: reveal)
                            .transition(.scale(scale: 0.6, anchor: .topLeading).combined(with: .opacity))
                    }
                    if showsSelectionCard {
                        NumberInputBar(doc: doc, vertical: true)
                            .frame(width: 350, alignment: .leading)
                            .transition(.scale(scale: 0.92, anchor: .topLeading).combined(with: .opacity))
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(margin)
            .padding(.top, split && !sidebarAway ? 0 : topInset)   // beside the Mac's drawer nothing is under the window's buttons
            .frame(maxWidth: .infinity, alignment: .leading)
            if !docked && !split { Color.clear.frame(width: max(sideCover - insets.trailing, 0)).allowsHitTesting(false) }
        }
        .animation(.snappy(duration: 0.25), value: doc.selection)
        .animation(.snappy(duration: 0.3), value: sidebarAway)
    }

    /// Back to all projects: its own glass button at the top left (side layout on iPad, or on the
    /// Mac while the sidebar is away; otherwise it sits in the drawer's header). As in Nurby.
    private var backButton: some View {
        Button(action: onClose) {
            Image(systemName: Theme.homeSymbol).font(.system(size: 18, weight: .semibold))
                .frame(width: 52, height: 52)
        }
        .tint(.primary)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("All projects")
    }

    // MARK: Bar

    /// Brings the panels back once they're put away (while they show, their own header hides them).
    private var panelsButton: some View {
        PanelsButton(shown: false,
                     symbol: docked ? "rectangle.bottomhalf.inset.filled" : "sidebar.right",
                     blocked: barAxis == .vertical,
                     action: reveal)
    }

    /// The bar, centred in the part of the screen the panels leave open (on the Mac, in the middle
    /// of the window: both panels end above it), above the dock. While the panels are away, the button that brings them back sits above the
    /// bar's right end.
    private var bar: some View {
        HStack(spacing: 0) {
            VStack(alignment: .trailing, spacing: 10) {
                Spacer()
                if sidebarAway && !buttonBesideBar && !split {
                    panelsButton.transition(.scale(scale: 0.6).combined(with: .opacity))
                }
                if doc.tool == .place && doc.viewMode == .pcb {
                    PlacingChip(doc: doc).frame(maxWidth: .infinity)
                        .padding(.bottom, chatLift)   // above the Mac's chat
                        .animation(.spring(duration: 0.4, bounce: 0.12), value: chatOpen)
                }
                HStack(spacing: gap) {
                    StudioBar(doc: doc, short: narrow, blocked: barAxis == .vertical,
                              ask: ask)
                        .fixedSize(horizontal: false, vertical: true)
                    if sidebarAway && buttonBesideBar {
                        panelsButton.transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                }
            }
            .simultaneousGesture(barDrag)
            .onChange(of: barDragging) { _, on in if !on { releaseBar() } }
            .animation(.snappy(duration: 0.3), value: sidebarAway)
            .padding(.horizontal, margin)
            .padding(.bottom, 14 + dockVisible)
            // While typing to the agent the bar steps aside.
            .opacity(keyboardUp ? 0 : 1)
            .allowsHitTesting(!keyboardUp)
            .animation(.easeOut(duration: 0.2), value: keyboardUp)
            .frame(maxWidth: .infinity)
            if !docked && !split { Color.clear.frame(width: sideCover).allowsHitTesting(false) }
        }
        // The side insets are only a camera strip up top (the Duo, either way up): the bar runs along
        // the bottom under it, to the screen's edges. Beside the sidebar it also drops to the bottom edge (`barInset`).
        .ignoresSafeArea(.container, edges: docked ? .horizontal : [.horizontal, .bottom])
    }

    /// A thin pill just above the bar (and moving with it) says the bar drags up and down to
    /// resize the panels. It inverts what is behind it, so it
    /// reads over any view; its own layer, so the blend reaches the live view. As in Nurby.
    private var barGrip: some View {
        VStack {
            Spacer()
            Capsule()
                .fill(.white.opacity(!keyboardUp && dockVisible > 0 ? 0.55 : 0))
                .frame(width: 36, height: 3)
                .animation(.easeOut(duration: 0.2), value: keyboardUp)
                .blendMode(.difference)
                .padding(.bottom, barBand + dockVisible + 8)   // the bar is 56 tall, 14 up
        }
        .frame(maxWidth: .infinity)
        // Centred on the screen like the bar it sits on, past the side insets (the Duo's camera strip).
        .ignoresSafeArea(.container, edges: .horizontal)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Up or down on the bar does what the panels' top edge does: resize them, or drag them away
    /// and back. In the side layout, down puts the sidebar away and up brings it back. Sideways
    /// drags are left to the bar's own scrolling, and taps to its buttons.
    private var barDrag: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .updating($barDragging) { _, on, _ in on = true }
            .onChanged { v in
                if barAxis == nil { barAxis = abs(v.translation.height) > abs(v.translation.width) ? .vertical : .horizontal }
                if barAxis == .vertical && docked { dockResize(v) }
            }
            .onEnded { v in
                if barAxis == .vertical {
                    if docked { dockSettle(v) }
                    else if split {}   // the Mac's panels have their own buttons
                    else if v.predictedEndTranslation.height > 60 { hide() }
                    else if v.predictedEndTranslation.height < -60 { reveal() }
                }
            }
    }

    /// The drag on the bar ended, or the system took it away without `onEnded`: let go after the
    /// button under the finger has seen the lift (and stayed blocked).
    private func releaseBar() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            guard !barDragging else { return }
            barAxis = nil
            dockStart = nil
            if dockDrag != 0 { withAnimation(.spring(duration: 0.35)) { dockDrag = 0 } }
        }
    }

    // MARK: Panels

    private var editor: some View {
        DrawerPanel(doc: doc, tab: $drawerTab, hide: hide,
                    hideSymbol: docked ? "rectangle.bottomhalf.inset.filled" : split ? "sidebar.left" : "sidebar.right",
                    goHome: backInHeader ? onClose : nil,
                    addPart: openLibrary, ask: { ask("") }, openSettings: { showSettings = true })
            .padding(.top, split ? windowButtons : 0)   // the window's buttons sit over the panel's top left corner
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .clipShape(.rect(cornerRadius: Theme.panelRadius, style: .continuous))
            .glassEffect(in: .rect(cornerRadius: Theme.panelRadius))
    }

    private var agentPanel: some View {
        AgentPanel(doc: doc, compact: narrow, tight: docked && dockHeight < 180, onClose: split ? { hideAgent() } : nil, closeSymbol: "chevron.down",
                   openSettings: { showSettings = true },
                   cameraClearance: max(cameraStrip - margin, 0))
            .clipShape(.rect(cornerRadius: Theme.panelRadius, style: .continuous))
            .glassEffect(split ? .identity : .regular, in: .rect(cornerRadius: Theme.panelRadius))   // `HoverChat` has its own
    }

    /// Drawer above, agent below, each a fixed 80% of the sidebar's height; together they are
    /// taller than it, so the sidebar scrolls.
    private var side: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            GeometryReader { geo in
                let h = max(geo.size.height, 1)
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        editor.frame(height: (h * sidePanelShare).rounded())
                        Color.clear.frame(height: gap)
                        agentPanel.frame(height: (h * sidePanelShare).rounded())
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.hidden)
                .scrollClipDisabled()   // keep the glass shadows
            }
            .frame(width: sidebarWidth)
            .overlay(alignment: .leading) { slideHandle().offset(x: -margin - 6) }
            .padding(margin)
            .offset(x: sidebarOffset)
        }
        .ignoresSafeArea(.container, edges: .trailing)   // to the screen edge, past `cameraStrip`
        .overlay(alignment: .trailing) {
            if sidebarOffset > 0 { slideHandle() }   // pull it back from the right edge
        }
    }

    /// The Mac: the drawer down the left side, from the top of the window to the bar. Its inner edge
    /// drags to set its width (far enough in, to put it away).
    private var splitPanels: some View {
        HStack(spacing: 0) {
            editor
                .frame(width: drawerW)
                .overlay(alignment: .trailing) { widthHandle.offset(x: margin + 4) }
                .padding(EdgeInsets(top: margin, leading: margin, bottom: 14 + 56 + gap, trailing: margin))
                .offset(x: showSidebar ? 0 : -(drawerW + margin * 2 + 16))
            Spacer(minLength: 0)
        }
        .ignoresSafeArea(.container, edges: [.horizontal, .top])
    }

    /// The Mac's chat, in the bottom right corner, level with the bottom of the panel on the left.
    private var hoverChat: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            HoverChat(open: $chatOpen, pinned: $chatPinned, width: $chatWidth, maxWidth: chatRoom, height: chatHeight,
                      busy: doc.agent.running, drafting: !doc.agent.draft.isEmpty) { agentPanel }
        }
        .padding(.bottom, 14 + 56 + gap)
        .padding(.trailing, margin)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .ignoresSafeArea(.container, edges: [.horizontal, .top])
    }

    /// A strip over a panel's inner edge that drags to set its width, or far past its narrowest
    /// to put it away.
    private var widthHandle: some View {
        let lo = Self.panelWidths.lowerBound, hi = Self.panelWidths.upperBound
        func want(_ v: DragGesture.Value) -> Double {
            let start = widthStart ?? Double(drawerW)
            widthStart = start
            return start + v.translation.width
        }
        return Color.clear
            .frame(width: 14).frame(maxHeight: .infinity)
            .contentShape(.rect)
            #if os(macOS)
            .pointerStyle(.columnResize)
            #endif
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { v in
                    drawerWidth = min(max(want(v), lo), hi)
                }
                .onEnded { v in
                    if want(v) < lo - 90 { hide() }
                    widthStart = nil
                })
    }

    /// Selected, drawer and agent along the bottom, under the tools, paging sideways.
    private var dock: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: gap) {
                    selectedCard.frame(width: dockPanelWidth, height: dockHeight).id(0)
                    editor.frame(width: dockPanelWidth, height: dockHeight).id(1)
                    agentPanel.frame(width: dockPanelWidth, height: dockHeight, alignment: .bottom).id(2)   // never under the keyboard
                }
                .scrollTargetLayout()
                .padding(.horizontal, margin)
                .background(FastDeceleration())   // settle on a panel quickly
            }
            // Each panel settles in the middle, except the first and last, which go to the row's ends.
            .scrollTargetBehavior(DockPaging(frames: (0..<3).map { i in
                CGRect(x: margin + CGFloat(i) * (dockPanelWidth + gap), y: 0, width: dockPanelWidth, height: 1)
            }))
            .scrollPosition(id: $dockPage, anchor: .center)
            .defaultScrollAnchor(.center)
            .scrollClipDisabled()   // keep the glass shadows
            // …but only above and below: panels scrolled off the sides stay clipped. Glass
            // drawn past a scroll view's sides doesn't follow the studio's slide in and out
            // (it stays put over the start page until the slide ends).
            .clipShape(SidesClip())
            .padding(.horizontal, -margin)
            .frame(height: dockHeight)
            // The panels' headers drag up and down like the top edge and the bar (`dockGrip()`).
            .environment(\.dockGrip, DockGrip(changed: { dockResize($0) }, ended: { dockSettle($0, predicted: $1) }, cancelled: {
                dockStart = nil
                if dockDrag != 0 { withAnimation(.spring(duration: 0.35)) { dockDrag = 0 } }
            }))
            .overlay(alignment: .top) { dockHandle.offset(y: -13) }
            .padding(margin)
            .offset(y: dockOffset)
        }
        .ignoresSafeArea(.container, edges: .horizontal)
        .overlay(alignment: .bottom) {
            if dockOffset > 0 { dockHandle }   // pull them back up from the bottom edge
        }
    }

    /// The first docked page: the selected parts (pictures, ⓘ, exact position).
    private var selectedCard: some View {
        SelectedPanel(doc: doc)
            .clipShape(.rect(cornerRadius: Theme.panelRadius, style: .continuous))
            .glassEffect(in: .rect(cornerRadius: Theme.panelRadius))
    }

    // MARK: Gestures

    private var dockHandle: some View {
        Color.clear
            .frame(maxWidth: .infinity).frame(height: 14)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .global).onChanged(dockResize).onEnded(dockSettle))
    }

    private func dockResize(_ v: DragGesture.Value) { dockResize(v.translation.height) }
    private func dockSettle(_ v: DragGesture.Value) { dockSettle(v.translation.height, predicted: v.predictedEndTranslation.height) }

    /// `moved`: how far down the drag has gone.
    private func dockResize(_ moved: CGFloat) {
        guard showSidebar, screen.height > 0 else { dockDrag = moved; return }
        let start = dockStart ?? dockShare
        dockStart = start
        let want = start - moved / screen.height
        let lo = 0.22, hi = 0.75
        if want < lo { dockShare = lo; dockDrag = (lo - want) * screen.height }
        else { dockShare = min(want, hi); dockDrag = 0 }
    }

    private func dockSettle(_ moved: CGFloat, predicted: CGFloat) {
        let off = dockOff
        withAnimation(.spring(duration: 0.35)) {
            if showSidebar {
                if dockDrag > 80 || (dockDrag > 0 && predicted - moved > 150) { showSidebar = false }
            } else {
                showSidebar = off + predicted < off * 0.6
            }
            dockDrag = 0
        }
        dockStart = nil
    }

    /// `towards` is the way the panel goes away: 1 to the right, -1 (the Mac's drawer) to the left.
    private func slideHandle(_ towards: CGFloat = 1) -> some View {
        Color.clear
            .frame(width: 22).frame(maxHeight: .infinity)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .global)
                .onChanged { slide = $0.translation.width * towards }
                .onEnded { settleSlide($0, towards) })
    }

    private func settleSlide(_ v: DragGesture.Value, _ towards: CGFloat) {
        let off = sidebarOff
        let end = (showSidebar ? 0 : off) + v.predictedEndTranslation.width * towards
        withAnimation(.spring(duration: 0.35)) {
            showSidebar = end < off / 2
            slide = 0
        }
    }

    // MARK: Actions

    #if os(iOS)
    /// The strip over the keyboard: a Done button on a light blur of what is behind it.
    private var keyboardDone: some View {
        HStack {
            Button(action: dismissKeyboard) {
                Label("Done", systemImage: "keyboard.chevron.compact.down")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16).frame(height: 40)
            }
            .tint(.primary)
            .glassEffect(.regular.interactive(), in: .capsule)
            .accessibilityLabel("Hide keyboard")
            Spacer()   // on the left, clear of the agent's send button
        }
        .padding(.horizontal, margin + cameraStrip)
        .padding(.vertical, 6)
        .background {
            Rectangle().fill(.ultraThinMaterial)
                .mask(LinearGradient(colors: [.clear, .black.opacity(0.8), .black], startPoint: .top, endPoint: .bottom))
                .opacity(0.7)
                .allowsHitTesting(false)
        }
    }

    private func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        keyboardUp = false
    }

    private func keyboardMoved(_ n: Notification) {
        guard let end = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        keyboardFrame = end
        checkKeyboard()
    }

    /// Whether the last keyboard frame covers a real part of the screen as it is now.
    private func checkKeyboard() {
        let bounds = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen.bounds ?? .zero
        let covered = keyboardFrame.intersection(bounds)
        keyboardUp = !covered.isNull && covered.height > 120 && covered.width > bounds.width * 0.4
    }
    #endif

    private func hide() { withAnimation(.spring) { showSidebar = false } }
    private func reveal() { withAnimation(.spring) { showSidebar = true } }
    /// The Mac's chat opens and closes on its own; elsewhere it is part of the sidebar.
    private func hideAgent() { chatPinned = false; chatOpen = false }
    private func revealAgent() { if split { chatPinned = true; chatOpen = true } else { reveal() } }

    private func openLibrary() { library = true }

    private func closeLibrary() { library = false }

    /// A new board opens on the chat (`DocumentModel.opensOnChat`, set when it is made).
    private func openOnChat() {
        guard doc.opensOnChat else { return }
        doc.opensOnChat = false
        ask("")
    }

    /// A tool that asks the agent: send it, or (empty) bring the composer up.
    private func ask(_ prompt: String) {
        revealAgent()
        withAnimation { dockPage = 2 }
        if prompt.isEmpty { return }
        doc.agent.send(prompt)
    }
}

/// The Mac's chat: a button in the bottom right corner that grows up and left into the chat (half the window's
/// height) while the pointer is over it, and shrinks back when it leaves. Sending a message (or
/// opening it on purpose) pins it open until its hide button is used. The chat stays loaded inside the
/// button, so its scroll position, sheets and draft survive. (Same in Nurby and Traces.)
struct HoverChat<Panel: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var open: Bool
    @Binding var pinned: Bool
    /// The panel's width, set by dragging its left side.
    @Binding var width: Double
    /// The most the window has room for.
    var maxWidth: CGFloat
    var height: CGFloat
    /// A turn is running: opens and pins the chat when it starts, and shows on the button if it is hidden.
    var busy: Bool
    /// Something is typed: the chat doesn't close under it.
    var drafting: Bool
    @ViewBuilder var panel: Panel
    @State private var hovering = false
    @State private var inMenu = false
    @State private var dragStart: Double?
    @State private var closing: Task<Void, Never>?

    static var buttonSize: CGSize { CGSize(width: 116, height: 44) }
    static var widths: ClosedRange<Double> { 360...760 }
    static func shown(_ width: Double, max limit: CGFloat) -> CGFloat {
        min(min(Swift.max(width, widths.lowerBound), widths.upperBound), Swift.max(limit, 280))
    }

    private var shape: some Shape { .rect(cornerRadius: open ? Theme.panelRadius : Self.buttonSize.height / 2, style: .continuous) }

    var body: some View {
        let w = Self.shown(width, max: maxWidth)
        panel
            .frame(width: w, height: height)
            .opacity(open ? 1 : 0)
            .allowsHitTesting(open)
            .accessibilityHidden(!open)
            .frame(width: open ? w : Self.buttonSize.width, height: open ? height : Self.buttonSize.height, alignment: .bottomTrailing)
            .overlay(alignment: .bottomTrailing) {
                // Gone before the panel has grown past it, back once it has nearly shrunk.
                button.opacity(open ? 0 : 1)
                    .animation(open ? .easeOut(duration: 0.08) : .easeIn(duration: 0.15).delay(0.15), value: open)
                    .allowsHitTesting(!open).accessibilityHidden(open)
            }
            .overlay(alignment: .leading) { if open { edge } }
            .clipShape(shape)
            .glassEffect(in: shape)
            .contentShape(shape)
            .onHover { hovering = $0; if $0 { open = true }; settle() }
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.4, bounce: 0.12), value: open)
            .onChange(of: busy, initial: true) { _, on in if on { pinned = true; open = true } }
            // Typing reaches the message box even while it is hidden: show it.
            .onChange(of: drafting) { _, on in if on { open = true }; settle() }
            .onChange(of: pinned) { settle() }
            // The chat's own menus reach outside it: the pointer going into one isn't leaving.
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("NSMenuDidBeginTrackingNotification"))) { _ in inMenu = true }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("NSMenuDidEndTrackingNotification"))) { _ in inMenu = false; settle() }
    }

    private var button: some View {
        Button { pinned = true; open = true } label: {
            HStack(spacing: 8) {
                if busy { ProgressView().controlSize(.small) } else { Image(systemName: "bubble.left.and.text.bubble.right") }
                Text(busy ? "Working…" : "Chat").lineLimit(1)
            }
            .font(.subheadline.weight(.semibold))
            .frame(width: Self.buttonSize.width, height: Self.buttonSize.height)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(busy ? "Show chat, working" : "Show chat")
    }

    /// Closes the chat shortly after the pointer has left, unless something keeps it open.
    private func settle() {
        closing?.cancel()
        guard open, !kept else { return }
        closing = Task {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled, !kept { open = false }
        }
    }
    private var kept: Bool { hovering || pinned || drafting || inMenu || dragStart != nil }

    /// A strip along the left side that drags to set the width.
    private var edge: some View {
        Color.clear
            .frame(width: 7).frame(maxHeight: .infinity)
            .contentShape(.rect)
            #if os(macOS)
            .pointerStyle(.columnResize)
            #endif
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { v in
                    let start = dragStart ?? Double(Self.shown(width, max: maxWidth))
                    dragStart = start
                    width = min(max(start - v.translation.width, Self.widths.lowerBound), Self.widths.upperBound)
                }
                .onEnded { _ in dragStart = nil; settle() })
    }
}

/// The bottom panels' resize, handed down to the panels so their headers drag like the dock's top edge.
struct DockGrip {
    /// How far the drag has gone down (points; up is negative).
    var changed: (CGFloat) -> Void
    /// Where it ended, and where it was heading.
    var ended: (_ moved: CGFloat, _ predicted: CGFloat) -> Void
    /// The system took the drag away without ending it.
    var cancelled: () -> Void
}

extension EnvironmentValues {
    /// Set on the bottom dock's panels only: nil anywhere else, where headers don't drag.
    @Entry var dockGrip: DockGrip? = nil
}

/// A panel header in the bottom dock: a drag up or down on it resizes the panels (down far enough puts them
/// away), as the bar above does. Sideways drags are left to the row's paging and taps to the header's buttons;
/// a drag that started on a button doesn't run it. (Same modifier in Nurby's StudioView.)
#if os(iOS)
private struct DockGripModifier: ViewModifier {
    @Environment(\.dockGrip) private var grip
    @State private var dragging = false

    func body(content: Content) -> some View {
        content
            .disabled(dragging)
            .contentShape(.rect)
            .gesture(VerticalPan(grip: grip, dragging: $dragging))
    }
}

/// A pan that only begins when it moves up or down, so a sideways swipe on a header still pages the dock's row
/// (a SwiftUI drag there would take the touch from the scroll view).
private struct VerticalPan: UIGestureRecognizerRepresentable {
    let grip: DockGrip?
    @Binding var dragging: Bool

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let pan = g as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: pan.view)
            return abs(v.y) > abs(v.x)
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        pan.isEnabled = grip != nil
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        // The window's space, as the dock's own handle measures: the header moves with the drag.
        let dy = pan.translation(in: nil).y
        switch pan.state {
        case .began, .changed:
            dragging = true
            grip?.changed(dy)
        case .ended:
            dragging = false
            grip?.ended(dy, dy + pan.velocity(in: nil).y * 0.25)
        case .cancelled, .failed:
            if dragging { dragging = false; grip?.cancelled() }
        default: break
        }
    }
}
#else
private struct DockGripModifier: ViewModifier {
    @Environment(\.dockGrip) private var grip
    @State private var axis: Axis?
    @GestureState private var dragging = false

    func body(content: Content) -> some View {
        content
            .disabled(axis == .vertical)
            .contentShape(.rect)
            .simultaneousGesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .global)
                    .updating($dragging) { _, on, _ in on = true }
                    .onChanged { v in
                        if axis == nil { axis = abs(v.translation.height) > abs(v.translation.width) ? .vertical : .horizontal }
                        if axis == .vertical { grip?.changed(v.translation.height) }
                    }
                    .onEnded { v in
                        if axis == .vertical { grip?.ended(v.translation.height, v.predictedEndTranslation.height) }
                        axis = nil
                    },
                isEnabled: grip != nil)
            .onChange(of: dragging) { _, on in
                guard !on else { return }
                // Ended without `onEnded` (the system took the touch): let go.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    if !dragging, axis != nil { axis = nil; grip?.cancelled() }
                }
            }
    }
}
#endif

extension View {
    /// Makes a panel's header a handle for the bottom dock's height (no effect outside the dock).
    func dockGrip() -> some View { modifier(DockGripModifier()) }
}

/// The grabbers' haptics: a firm tap when one is picked up, a tick when it reaches either end.
@MainActor enum Haptics {
    #if os(iOS)
    private static let grabber = UIImpactFeedbackGenerator(style: .medium)
    private static let stop = UIImpactFeedbackGenerator(style: .rigid)
    static func grab() { grabber.impactOccurred() }
    #else
    static func grab() {}
    #endif

    /// `value` held between `lo` and `hi`; ticks once as it reaches either end.
    static func clamp(_ value: Double, _ lo: Double, _ hi: Double, was: Double) -> Double {
        let out = min(max(value, lo), hi)
        #if os(iOS)
        if out != value && was != out { stop.impactOccurred(intensity: 0.7) }
        #endif
        return out
    }
}

/// Put in a scroll view's content: gives the scroll view UIKit's fast deceleration, so a flick
/// settles on its target (a panel, with `.viewAligned`) in a short glide instead of a long one.
private struct FastDeceleration: View {
    var body: some View {
        #if os(iOS)
        Finder().allowsHitTesting(false)
        #else
        Color.clear
        #endif
    }

    #if os(iOS)
    private struct Finder: UIViewRepresentable {
        func makeUIView(context: Context) -> UIView { Probe() }
        func updateUIView(_ view: UIView, context: Context) {}

        final class Probe: UIView {
            override func didMoveToWindow() {
                super.didMoveToWindow()
                var view = superview
                while let v = view {
                    if let scroll = v as? UIScrollView { scroll.decelerationRate = .fast; return }
                    view = v.superview
                }
            }
        }
    }
    #endif
}

/// Clips the sides only, leaving room above and below for shadows.
private struct SidesClip: Shape {
    func path(in rect: CGRect) -> Path { Path(rect.insetBy(dx: 0, dy: -60)) }
}

/// Paging for the bottom panels: each settles in the middle of the screen (`centred`; else with its
/// left edge `inset` in), but the row never scrolls past its ends, so the first panel rests against
/// the left edge of the screen and the last against the right. (Same in Nurby and Traces.)
struct DockPaging: ScrollTargetBehavior {
    /// Each panel's left edge and width in the row.
    var frames: [CGRect]
    var centred = true
    var inset: CGFloat = 0

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        let width = context.containerSize.width
        let limit = max(context.contentSize.width - width, 0)
        let stops = frames.map { f in min(max(centred ? f.midX - width / 2 : f.minX - inset, 0), limit) }
        guard !stops.isEmpty else { return }
        // One panel a swipe: from the one it started on, a push of 40 pt or more goes to the next.
        let from = context.originalTarget.rect.minX, aim = target.rect.minX
        var i = stops.indices.min(by: { abs(stops[$0] - from) < abs(stops[$1] - from) }) ?? 0
        if aim > stops[i] + 40 { i += 1 } else if aim < stops[i] - 40 { i -= 1 }
        target.rect.origin.x = stops[min(max(i, 0), stops.count - 1)]
    }
}

#if os(macOS)
/// Put behind a window's content (`ProjectWindow`): gives it an empty unified toolbar. Nothing shows, but
/// the taller bar puts the window's buttons further in from the corner, inside the drawer's
/// rounded panel (as in Nurby).
struct TallTitleBar: NSViewRepresentable {
    /// Told the window it sits in.
    var found: (NSWindow) -> Void = { _ in }

    func makeNSView(context: Context) -> NSView { let p = Probe(); p.found = found; return p }
    func updateNSView(_ view: NSView, context: Context) {}

    final class Probe: NSView {
        var found: (NSWindow) -> Void = { _ in }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { found(window) }
            guard let window, window.toolbar == nil else { return }
            let toolbar = NSToolbar(identifier: "studio")
            toolbar.displayMode = .iconOnly
            toolbar.allowsUserCustomization = false
            toolbar.showsBaselineSeparator = false
            window.toolbar = toolbar
            window.toolbarStyle = .unified
            window.titlebarSeparatorStyle = .none
        }
    }
}
#endif
