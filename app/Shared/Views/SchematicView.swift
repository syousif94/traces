import SwiftUI

struct SchematicView: View {
    @Bindable var doc: DocumentModel
    @State private var t = ViewTransform()
    @State private var panStart: CGPoint?
    @State private var zoomStart: CGFloat?
    @State private var fitted = false
    @State private var lastSize: CGSize = .zero
    /// Set once you pan or zoom; until then the drawing refits whenever the view changes size.
    @State private var userMoved = false
    @State private var cache = SchematicCache()
    /// Space covered by floating panels; the drawing fits in what is left.
    var fitInsets = EdgeInsets()

    var body: some View {
        GeometryReader { geo in
            Canvas { ctx, size in
                var tt = t
                tt.size = size
                SchematicRenderer.draw(&ctx, model: doc.circuit, t: tt, selection: doc.selection, highlight: Set(doc.selected), cache: cache)
            }
            .background(Palette.schematic.canvas)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2)
                .onChanged { v in
                    if panStart == nil { panStart = t.center; userMoved = true }
                    if let s = panStart { t.center = CGPoint(x: s.x - v.translation.width / t.scale, y: s.y + v.translation.height / t.scale) }
                }
                .onEnded { _ in panStart = nil })
            .simultaneousGesture(MagnifyGesture()
                .onChanged { v in
                    if zoomStart == nil { zoomStart = t.scale; userMoved = true }
                    t.zoom(to: min(800, max(4, (zoomStart ?? t.scale) * v.magnification)), about: v.startLocation)
                }
                .onEnded { _ in zoomStart = nil })
            .onTapGesture(count: 2) { userMoved = false; fit(geo.size, animated: true) }
            .onTapGesture { loc in doc.select(doc.circuit.schHitTest(t.toBoard(loc))?.name, reveal: true, adding: addingModifier) }
            #if os(macOS)
            .modifier(ScrollZoom(t: $t) { userMoved = true })
            #endif
            .onAppear { lastSize = geo.size; t.size = geo.size; fit(geo.size) }
            .onChange(of: geo.size) { _, s in
                t.size = s
                if !fitted || !userMoved || lastSize == .zero { fit(s) }
                lastSize = s
            }
            .onChange(of: doc.circuit.elementCount) { _, _ in if !fitted { fit(geo.size) } }
            .onChange(of: fitInsets) { old, new in
                if userMoved { t.recentre(from: old, to: new) } else { fit(geo.size) }
            }
            .onChange(of: doc.fitRequested) { _, _ in userMoved = false; fit(geo.size, animated: true) }
            .accessibilityLabel("Schematic view")
        }
    }

    /// Fit the drawing into the part of the screen the bar and panels leave clear.
    private func fit(_ size: CGSize, animated: Bool = false) {
        // Names and values sit outside the parts, mostly above them.
        guard !doc.circuit.isEmpty,
              let nt = ViewTransform.fit(doc.circuit.schBounds.insetBy(dx: -0.4, dy: -0.6), in: size, insets: fitInsets, padding: 24)
        else { return }
        if animated { withAnimation(.snappy) { t = nt } } else { t = nt }
        fitted = true
    }
}
