import SwiftUI

/// Board ↔ screen mapping. Board space is mm with +y up; screen is points with +y down.
struct ViewTransform: Equatable {
    var center: CGPoint = .zero
    var scale: CGFloat = 10  // points per mm
    var size: CGSize = .zero

    func toScreen(_ p: CGPoint) -> CGPoint {
        CGPoint(x: size.width / 2 + (p.x - center.x) * scale, y: size.height / 2 - (p.y - center.y) * scale)
    }
    func toBoard(_ p: CGPoint) -> CGPoint {
        CGPoint(x: center.x + (p.x - size.width / 2) / scale, y: center.y - (p.y - size.height / 2) / scale)
    }
    func len(_ mm: CGFloat) -> CGFloat { mm * scale }

    static func fit(_ rect: CGRect, in size: CGSize, padding: CGFloat = 40) -> ViewTransform {
        guard rect.width > 0, rect.height > 0, size.width > 0, size.height > 0 else { return ViewTransform(size: size) }
        let s = min((size.width - padding * 2) / rect.width, (size.height - padding * 2) / rect.height)
        return ViewTransform(center: CGPoint(x: rect.midX, y: rect.midY), scale: max(0.5, s), size: size)
    }

    /// Fit `rect` into the part of a `size` view that `insets` leave open, centred there.
    /// Nil until the view is big enough to hold anything (mid-layout or mid-transition).
    static func fit(_ rect: CGRect, in size: CGSize, insets: EdgeInsets, padding: CGFloat) -> ViewTransform? {
        let w = size.width - insets.leading - insets.trailing, h = size.height - insets.top - insets.bottom
        guard w > 120, h > 120 else { return nil }
        var t = fit(rect, in: CGSize(width: w, height: h), padding: padding)
        t.size = size
        t.center.x -= (insets.leading - insets.trailing) / 2 / t.scale
        t.center.y += (insets.top - insets.bottom) / 2 / t.scale
        return t
    }

    /// Keep what was in the middle of the open area there when the panels change it.
    mutating func recentre(from old: EdgeInsets, to new: EdgeInsets) {
        center.x -= ((new.leading - new.trailing) - (old.leading - old.trailing)) / 2 / scale
        center.y += ((new.top - new.bottom) - (old.top - old.bottom)) / 2 / scale
    }

    /// Zoom keeping the board point under `screen` where it is.
    mutating func zoom(to newScale: CGFloat, about screen: CGPoint) {
        let before = toBoard(screen)
        scale = newScale
        let after = toBoard(screen)
        center = CGPoint(x: center.x + before.x - after.x, y: center.y + before.y - after.y)
    }

    /// Grid step in mm for the zoom: 0.1 / 0.5 / 1 / 5 / 10.
    var gridStep: CGFloat {
        for s: CGFloat in [0.1, 0.5, 1, 5, 10] where s * scale >= 14 { return s }
        return 10
    }
}

struct PCBOverlay {
    var selection: String?
    var highlight: Set<String> = []
    var ghost: (name: String, offset: CGPoint)?
    var measure: (CGPoint, CGPoint?)?
    var routeFrom: CGPoint?
    var drcMarkers: [(CGPoint, Bool)] = []
}

/// Keeps the board's shapes between frames: `rest` for everything that isn't being dragged, `ghost`
/// for the part that is. They are in board mm, so panning, zooming and dragging only change the
/// transform they are drawn with.
@MainActor
final class PCBCache {
    private var key: (UUID?, String?)?
    private(set) var rest = PCBScene(), ghost: PCBScene?
    private var gridKey: (CGFloat, CGSize)?
    private var gridDots = Path()

    func update(_ m: CircuitModel, dragging id: String?) {
        if let key, key == (m.revision, id) { return }
        rest = PCBScene(m) { id == nil || $0 != id }
        ghost = id.map { id in PCBScene(m) { $0 == id } }
        key = (m.revision, id)
    }

    /// Dots `pitch` points apart, one more than fills `size` each way: the caller shifts them by less than a pitch.
    func grid(pitch: CGFloat, size: CGSize) -> Path {
        if let gridKey, gridKey == (pitch, size) { return gridDots }
        let p = CGMutablePath()
        for i in 0...Int(size.width / pitch) + 1 {
            for j in 0...Int(size.height / pitch) + 1 {
                p.addRect(CGRect(x: CGFloat(i) * pitch - 0.75, y: CGFloat(j) * pitch - 0.75, width: 1.5, height: 1.5))
            }
        }
        gridDots = Path(p)
        gridKey = (pitch, size)
        return gridDots
    }
}

/// A board's shapes in mm with +y up, merged by how they are drawn. `include` picks by PCB component id.
@MainActor
struct PCBScene {
    typealias Layer = CircuitModel.Layer
    /// Lines of one width.
    typealias Lines = [CGFloat: Path]
    private(set) var copper: [Layer: Lines] = [:]
    private(set) var bodies: [Layer: Path] = [:]
    private(set) var pads: [Layer: Path] = [:]
    private(set) var rings = Path(), drills = Path()
    private(set) var silk: Lines = [:]
    /// Silkscreen text by size: small sizes are left out when they can't be read.
    private(set) var silkText: Lines = [:]

    init() {}

    init(_ m: CircuitModel, include: (String?) -> Bool) {
        func circle(_ c: CGPoint, _ r: CGFloat) -> CGRect { CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2) }
        func finish(_ p: [CGFloat: CGMutablePath]) -> Lines { p.mapValues { Path($0) } }
        if include(nil) {
            for layer in [Layer.bottom, .top] {
                var byWidth: [CGFloat: CGMutablePath] = [:]
                var end: CGPoint?, last: CGMutablePath?
                for s in m.traces where s.layer == layer {
                    let p = byWidth[s.width] ?? CGMutablePath()
                    byWidth[s.width] = p
                    // Carry on the same line where one piece starts at the end of the last, so corners join.
                    if end != s.a || last !== p { p.move(to: s.a) }
                    p.addLine(to: s.b)
                    (end, last) = (s.b, p)
                }
                copper[layer] = finish(byWidth)
            }
            var texts: [CGFloat: CGMutablePath] = [:]
            for tx in m.silkTexts where tx.layer == .top {
                let glyphs = GlyphPaths.shared, a = PCBRenderer.anchor(tx.anchor)
                let p = texts[tx.size] ?? CGMutablePath()
                texts[tx.size] = p
                let place = CGAffineTransform(translationX: tx.at.x, y: tx.at.y).rotated(by: tx.rotation * .pi / 180).scaledBy(x: tx.size, y: tx.size)
                    .translatedBy(x: -glyphs.width(tx.text, weight: .semibold) * a.x, y: -GlyphPaths.cap * (1 - a.y))
                p.addPath(glyphs.path(tx.text, weight: .semibold), transform: place)
            }
            silkText = finish(texts)
        }
        var chips: [Layer: CGMutablePath] = [:]
        for c in m.components where c.ftype == "simple_chip" && include(c.pcbId) {
            let w = max(c.size.width * 0.42, c.size.width - 1.4), h = max(c.size.height * 0.42, c.size.height - 1.4)
            let r = min(0.3, w / 2, h / 2)
            let p = chips[c.layer] ?? CGMutablePath()
            chips[c.layer] = p
            p.addPath(Path(roundedRect: CGRect(x: c.center.x - w / 2, y: c.center.y - h / 2, width: w, height: h), cornerRadius: r, style: .continuous).cgPath)
        }
        bodies = chips.mapValues { Path($0) }
        let padInk: [Layer: CGMutablePath] = [.top: CGMutablePath(), .bottom: CGMutablePath()]
        for pad in m.pads where include(pad.componentId) { Self.add(pad.shape, at: pad.center, to: padInk[pad.layer]!) }
        pads = padInk.mapValues { Path($0) }
        let ring = CGMutablePath(), drill = CGMutablePath()
        for h in m.platedHoles where include(h.componentId) {
            Self.add(h.outer, at: h.center, to: ring)
            drill.addEllipse(in: circle(h.center, h.holeDiameter / 2))
        }
        (rings, drills) = (Path(ring), Path(drill))
        var lines: [CGFloat: CGMutablePath] = [:]
        for s in m.silkPaths where s.layer == .top && s.points.count > 1 && include(s.componentId) {
            let p = lines[s.width] ?? CGMutablePath()
            lines[s.width] = p
            p.addLines(between: s.points)
        }
        silk = finish(lines)
    }

    private static func add(_ shape: CircuitModel.PadShape, at c: CGPoint, to p: CGMutablePath) {
        func rounded(_ size: CGSize, _ rotation: Double, _ radius: CGFloat) {
            let r = min(radius, size.width / 2, size.height / 2)
            p.addRoundedRect(in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height), cornerWidth: r, cornerHeight: r,
                             transform: CGAffineTransform(translationX: c.x, y: c.y).rotated(by: rotation * .pi / 180))
        }
        switch shape {
        case .circle(let r): p.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        case .rect(let size, let rotation, let radius): rounded(size, rotation, radius)
        case .pill(let size, let rotation): rounded(size, rotation, min(size.width, size.height) / 2)
        case .polygon(let pts):
            guard pts.count > 2 else { return }
            p.addLines(between: pts)
            p.closeSubpath()
        }
    }
}

@MainActor
enum PCBRenderer {
    static func draw(_ ctx: inout GraphicsContext, model m: CircuitModel, t: ViewTransform, layers: [PCBLayer: Bool], opacity: [PCBLayer: Double] = [:],
                     overlay o: PCBOverlay, showGrid: Bool = true, cache: PCBCache? = nil) {
        let vis = { (l: PCBLayer) in layers[l] ?? true }
        let op = { (l: PCBLayer) in opacity[l] ?? 1 }
        let ghostComp = o.ghost.flatMap { g in m.component(named: g.name).map { ($0, g.offset) } }
        let cache = cache ?? PCBCache()
        cache.update(m, dragging: ghostComp?.0.pcbId)

        if showGrid { drawGrid(&ctx, t: t, cache: cache) }

        // Board mm (+y up) to the screen.
        var mm = ctx
        let origin = t.toScreen(.zero)
        mm.translateBy(x: origin.x, y: origin.y)
        mm.scaleBy(x: t.scale, y: -t.scale)
        /// A width in mm, at least `points` on screen.
        func width(_ w: CGFloat, atLeast points: CGFloat) -> CGFloat { max(points / t.scale, w) }
        // The board and, shifted, the part being dragged.
        var scenes = [(mm, cache.rest)]
        if let ghost = cache.ghost, let (_, off) = ghostComp {
            var moved = mm
            moved.translateBy(x: off.x, y: off.y)
            scenes.append((moved, ghost))
        }

        // Board
        // The panel the boards are cut from, then each board; one mounted over another is lighter.
        if let panel = m.panel {
            let path = Path(roundedRect: panel, cornerRadius: 1.2, style: .continuous)
            mm.fill(path, with: .color(Theme.board.opacity(0.45)))
            mm.stroke(path, with: .color(Theme.boardEdge.opacity(0.5)), style: StrokeStyle(lineWidth: width(0.15, atLeast: 1), dash: [width(0.8, atLeast: 4)]))
        }
        for b in m.boards {
            let boardPath: Path
            if b.outline.count > 2 {
                var p = Path()
                p.addLines(b.outline)
                p.closeSubpath()
                boardPath = p
            } else {
                boardPath = Path(roundedRect: b.rect, cornerRadius: 1.2, style: .continuous)
            }
            mm.fill(boardPath, with: .color(b.isMounted ? Theme.boardMounted.opacity(0.92) : Theme.board))
            mm.stroke(boardPath, with: .color(Theme.boardEdge.opacity(0.9)), lineWidth: width(0.15, atLeast: 1))
        }

        // Slots cut through the sheet: a panel's routed lines between the tabs that hold its boards.
        if !m.cutouts.isEmpty {
            var slots = Path()
            for c in m.cutouts {
                switch c.shape {
                case .circle(let r): slots.addEllipse(in: CGRect(x: c.center.x - r, y: c.center.y - r, width: r * 2, height: r * 2))
                case .polygon(let pts) where pts.count > 2:
                    slots.addLines(pts)
                    slots.closeSubpath()
                case .rect(let size, let rotation, let radius):
                    let r = min(radius, min(size.width, size.height) / 2)
                    let box = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
                    slots.addPath(Path(roundedRect: box, cornerRadius: r), transform: CGAffineTransform(translationX: c.center.x, y: c.center.y).rotated(by: rotation * .pi / 180))
                default: break
                }
            }
            mm.fill(slots, with: .color(Theme.hole))
            mm.stroke(slots, with: .color(Theme.boardEdge.opacity(0.9)), lineWidth: width(0.1, atLeast: 0.75))
        }
        // Fabrication lines (a panel's V-score cuts): dashed across the sheet.
        if !m.fabPaths.isEmpty {
            var lines = Path()
            for f in m.fabPaths where f.points.count > 1 { lines.addLines(f.points) }
            mm.stroke(lines, with: .color(Theme.warning.opacity(0.9)), style: StrokeStyle(lineWidth: width(0.12, atLeast: 1), dash: [width(1, atLeast: 5), width(0.6, atLeast: 3)]))
        }

        // Copper: bottom first, then top.
        for layer in [CircuitModel.Layer.bottom, .top] {
            let pl: PCBLayer = layer == .top ? .topCopper : .bottomCopper
            guard vis(pl) else { continue }
            let color = (layer == .top ? Theme.copperTop : Theme.copperBottom).opacity((layer == .bottom ? 0.85 : 1) * op(pl))
            for (w, lines) in cache.rest.copper[layer] ?? [:] {
                mm.stroke(lines, with: .color(color), style: StrokeStyle(lineWidth: width(w, atLeast: 1), lineCap: .round, lineJoin: .round))
            }
        }
        // Component bodies (chips) under pads.
        for (c, scene) in scenes {
            for (layer, body) in scene.bodies {
                c.fill(body, with: .color(Color(hex: 0x3B4252).opacity(layer == .bottom ? 0.4 : 0.95)))
                c.stroke(body, with: .color(Color(hex: 0x4C566A)), lineWidth: 1 / t.scale)
            }
        }
        if vis(.pads) {
            for (c, scene) in scenes {
                if let p = scene.pads[.bottom] { c.fill(p, with: .color(Theme.copperBottom.opacity(0.7 * op(.pads)))) }
                if let p = scene.pads[.top] { c.fill(p, with: .color(Theme.pad.opacity(op(.pads)))) }
                c.fill(scene.rings, with: .color(Theme.pad.opacity(op(.pads))))
                c.fill(scene.drills, with: .color(Theme.hole))
            }
        }
        if vis(.vias), !m.vias.isEmpty {
            var rings = Path(), drills = Path()
            for v in m.vias {
                let d = width(v.outer, atLeast: 3), hd = width(v.hole, atLeast: 1.5)
                rings.addEllipse(in: CGRect(x: v.center.x - d / 2, y: v.center.y - d / 2, width: d, height: d))
                drills.addEllipse(in: CGRect(x: v.center.x - hd / 2, y: v.center.y - hd / 2, width: hd, height: hd))
            }
            mm.fill(rings, with: .color(Theme.pad.opacity(op(.vias))))
            mm.fill(drills, with: .color(Theme.hole))
        }
        for h in m.holes {
            let sc = t.toScreen(h.center), d = t.len(h.diameter)
            let r = CGRect(x: sc.x - d / 2, y: sc.y - d / 2, width: d, height: d)
            ctx.fill(Path(ellipseIn: r), with: .color(Theme.hole))
            ctx.stroke(Path(ellipseIn: r.insetBy(dx: -1.5, dy: -1.5)), with: .color(Theme.pad), lineWidth: 1.5)
        }
        if vis(.silk) {
            let silk = GraphicsContext.Shading.color(Theme.silk.opacity(0.85 * op(.silk)))
            for (c, scene) in scenes {
                for (w, lines) in scene.silk {
                    c.stroke(lines, with: silk, style: StrokeStyle(lineWidth: width(w, atLeast: 0.75), lineCap: .round, lineJoin: .round))
                }
                for (size, text) in scene.silkText where t.len(size) >= 4 { c.fill(text, with: silk) }
            }
        }
        // Ratsnest
        if vis(.ratsnest) {
            for r in m.ratsnest {
                var p = Path()
                p.move(to: t.toScreen(r.a)); p.addLine(to: t.toScreen(r.b))
                ctx.stroke(p, with: .color(Theme.warning.opacity(0.9 * op(.ratsnest))), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
        }
        // Selection and highlights: dashed accent outline (like the mockups).
        for c in m.components where c.name == o.selection || o.highlight.contains(c.name) {
            var center = c.center
            if let (gc, off) = ghostComp, gc.name == c.name { center = CGPoint(x: center.x + off.x, y: center.y + off.y) }
            let r = screenRect(center: center, size: CGSize(width: c.size.width + 0.8, height: c.size.height + 0.8), t: t)
            let path = Path(roundedRect: r, cornerRadius: 4, style: .continuous)
            ctx.stroke(path, with: .color(Palette.pcb.accent), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
        }
        // DRC markers
        if vis(.drc) {
            for (p, isErr) in o.drcMarkers {
                let sc = t.toScreen(p)
                let r = CGRect(x: sc.x - 7, y: sc.y - 7, width: 14, height: 14)
                ctx.stroke(Path(ellipseIn: r), with: .color((isErr ? Theme.danger : Theme.warning).opacity(op(.drc))), lineWidth: 2)
            }
        }
        // Measure
        if let (a, b) = o.measure {
            let sa = t.toScreen(a)
            ctx.fill(Path(ellipseIn: CGRect(x: sa.x - 4, y: sa.y - 4, width: 8, height: 8)), with: .color(Palette.pcb.accent))
            if let b {
                let sb = t.toScreen(b)
                var p = Path(); p.move(to: sa); p.addLine(to: sb)
                ctx.stroke(p, with: .color(Palette.pcb.accent), style: StrokeStyle(lineWidth: 1.5, dash: [6, 3]))
                ctx.fill(Path(ellipseIn: CGRect(x: sb.x - 4, y: sb.y - 4, width: 8, height: 8)), with: .color(Palette.pcb.accent))
            }
        }
        if let r = o.routeFrom {
            let s = t.toScreen(r)
            ctx.stroke(Path(ellipseIn: CGRect(x: s.x - 9, y: s.y - 9, width: 18, height: 18)), with: .color(Palette.pcb.accent), lineWidth: 2)
        }
    }

    static func anchor(_ a: String) -> UnitPoint {
        switch a {
        case "center_left", "left": .leading
        case "center_right", "right": .trailing
        case "top_left": .topLeading
        case "top_right": .topTrailing
        case "bottom_left": .bottomLeading
        case "bottom_right": .bottomTrailing
        default: .center
        }
    }

    static func screenRect(center: CGPoint, size: CGSize, t: ViewTransform) -> CGRect {
        let c = t.toScreen(center)
        let w = t.len(size.width), h = t.len(size.height)
        return CGRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h)
    }

    static func drawGrid(_ ctx: inout GraphicsContext, t: ViewTransform, cache: PCBCache) {
        let pitch = t.gridStep * t.scale
        guard pitch >= 4, t.size.width > 0 else { return }
        let o = t.toScreen(.zero)
        func phase(_ v: CGFloat) -> CGFloat { v - (v / pitch).rounded(.up) * pitch }
        var c = ctx
        c.translateBy(x: phase(o.x), y: phase(o.y))
        c.fill(cache.grid(pitch: pitch, size: t.size), with: .color(Palette.pcb.grid))
    }
}

/// Off-screen renders for the agent (render_snapshot) and sharing.
enum Snapshot {
    @MainActor
    static func png(model: CircuitModel, view: String, highlight: [String], layers: [PCBLayer: Bool], size: CGSize = CGSize(width: 1200, height: 860)) -> Data? {
        guard !model.isEmpty else { return nil }
        let content: AnyView
        if view == "schematic" {
            let t = ViewTransform.fit(model.schBounds, in: size, padding: 40)
            content = AnyView(Canvas { ctx, _ in
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Palette.schematic.canvas))
                SchematicRenderer.draw(&ctx, model: model, t: t, selection: nil, highlight: Set(highlight))
            }.frame(width: size.width, height: size.height).environment(\.colorScheme, .light))
        } else {
            let t = ViewTransform.fit(model.pcbBounds, in: size, padding: 40)
            content = AnyView(Canvas { ctx, _ in
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Palette.pcb.canvas))
                PCBRenderer.draw(&ctx, model: model, t: t, layers: layers, overlay: PCBOverlay(highlight: Set(highlight)), showGrid: false)
                // Label every component so the model can refer to designators.
                for c in model.components {
                    let p = t.toScreen(CGPoint(x: c.center.x, y: c.center.y + c.size.height / 2 + 0.6))
                    ctx.draw(Text(c.name).font(.system(size: 13, weight: .semibold, design: .monospaced)).foregroundStyle(Color(hex: 0xEBCB8B)), at: p)
                }
            }.frame(width: size.width, height: size.height).environment(\.colorScheme, .dark))
        }
        let r = ImageRenderer(content: content)
        r.scale = 1
        guard let cg = r.cgImage else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
