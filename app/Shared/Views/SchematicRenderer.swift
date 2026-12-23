import CoreText
import SwiftUI

/// Draws the schematic from a `SchematicScene`: paths and placed text built once per circuit and
/// zoom, so panning only moves them.
@MainActor
enum SchematicRenderer {
    static func draw(_ ctx: inout GraphicsContext, model m: CircuitModel, t: ViewTransform, selection: String?, highlight: Set<String>,
                     cache: SchematicCache? = nil) {
        let ds = max(1, ctx.environment.displayScale)
        let s = (cache ?? SchematicCache()).scene(for: m, scale: t.scale, displayScale: ds)
        // The scene's origin is the schematic's; put it on a whole pixel so everything in it stays on one.
        let o = t.toScreen(.zero)
        ctx.translateBy(x: (o.x * ds).rounded() / ds, y: (o.y * ds).rounded() / ds)

        for role in CircuitModel.NetRole.allCases {
            guard let w = s.wires[role] else { continue }
            let color = GraphicsContext.Shading.color(Palette.schWire(role))
            ctx.stroke(w.lines, with: color, style: StrokeStyle(lineWidth: s.wireWidth, lineCap: .square, lineJoin: .miter))
            ctx.fill(w.dots, with: color)
        }
        let ink = GraphicsContext.Shading.color(Palette.schBody)
        ctx.stroke(s.idleLeads, with: .color(Palette.schMuted), lineWidth: s.thinWidth)
        ctx.stroke(s.leads, with: ink, lineWidth: s.thinWidth)
        ctx.fill(s.bodies, with: .color(Palette.schFill))
        for (path, color) in s.lit { ctx.fill(path, with: .color(color)) }
        ctx.stroke(s.outlines, with: ink, style: StrokeStyle(lineWidth: s.bodyWidth, lineCap: .round, lineJoin: .round))
        ctx.fill(s.solids, with: ink)

        for role in CircuitModel.NetRole.allCases {
            guard let tag = s.tags[role] else { continue }
            let color = Palette.schWire(role)
            ctx.fill(tag.shapes, with: .color(Palette.schFill))
            ctx.stroke(tag.shapes, with: .color(color), style: StrokeStyle(lineWidth: s.thinWidth, lineJoin: .round))
            ctx.stroke(tag.marks, with: .color(color), lineWidth: s.bodyWidth)
        }
        for (color, path) in s.text { ctx.fill(path, with: .color(color)) }

        for c in m.components where c.name == selection || highlight.contains(c.name) {
            guard let r = s.frames[c.name] else { continue }
            let path = Path(roundedRect: r.insetBy(dx: -6, dy: -6), cornerRadius: 6)
            ctx.fill(path, with: .color(Palette.schematic.accent.opacity(0.08)))
            ctx.stroke(path, with: .color(Palette.schematic.accent), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
        }
    }
}

/// Keeps the last scene; rebuilt when the circuit, zoom or screen changes, not when panning.
@MainActor
final class SchematicCache {
    private var key: (UUID?, CGFloat, CGFloat)?
    private var scene: SchematicScene?

    func scene(for m: CircuitModel, scale: CGFloat, displayScale: CGFloat) -> SchematicScene {
        if let scene, let key, key == (m.revision, scale, displayScale) { return scene }
        let s = SchematicScene(m, scale: scale, displayScale: displayScale)
        scene = s
        key = (m.revision, scale, displayScale)
        return s
    }
}

/// The whole schematic at one zoom, in points from the schematic's origin with +y down. Straight
/// lines sit on whole device pixels, and widths are whole pixels, so they stay sharp at every zoom.
/// Text shrinks with the drawing and is left out once it is too small to read.
@MainActor
struct SchematicScene {
    struct Wires { let lines: Path; let dots: Path }
    struct Tags { let shapes: Path; let marks: Path }
    /// Building the paths: appending to a `CGMutablePath` is much cheaper than to a `Path`.
    private struct Ink {
        let wires = CGMutablePath(), dots = CGMutablePath(), shapes = CGMutablePath(), marks = CGMutablePath()
    }

    private(set) var wires: [CircuitModel.NetRole: Wires] = [:]
    private(set) var tags: [CircuitModel.NetRole: Tags] = [:]
    /// Pins from a part's box to where a wire meets them; `idleLeads` have nothing on them.
    private(set) var leads = Path(), idleLeads = Path()
    private(set) var bodies = Path(), outlines = Path(), solids = Path()
    /// LED bodies, in the light they give.
    private(set) var lit: [(Path, Color)] = []
    private(set) var text: [(Color, Path)] = []
    private(set) var frames: [String: CGRect] = [:]

    private let roles: [CircuitModel.NetRole: Ink] = Dictionary(uniqueKeysWithValues: CircuitModel.NetRole.allCases.map { ($0, Ink()) })
    private let leadInk = CGMutablePath(), idleInk = CGMutablePath(), bodyInk = CGMutablePath(), outlineInk = CGMutablePath(), solidInk = CGMutablePath()
    private var textInk: [Color: CGMutablePath] = [:]
    /// What each symbol really covers (its frame includes room for the name).
    private var drawn: [String: CGRect] = [:]
    let wireWidth: CGFloat, bodyWidth: CGFloat, thinWidth: CGFloat

    private let scale: CGFloat, ds: CGFloat
    private var labels = LabelLayout()
    /// Below this many points text can't be read.
    private static let smallest: CGFloat = 5.5

    init(_ m: CircuitModel, scale: CGFloat, displayScale: CGFloat) {
        self.scale = scale
        ds = displayScale
        // Wires and parts keep a full point until the drawing is tiny; finer lines may go down to one pixel.
        let least = scale >= 16 ? displayScale.rounded() : 1
        func width(_ units: CGFloat, atLeast pixels: CGFloat = 1) -> CGFloat { max(pixels, (units * scale * displayScale).rounded()) / displayScale }
        wireWidth = width(0.028, atLeast: least)
        bodyWidth = width(0.028, atLeast: least)
        thinWidth = width(0.02)

        for w in m.schWires { add(w) }
        let dot = max(wireWidth * 1.3, len(0.042))
        for j in m.schJunctions { roles[j.role]!.dots.addEllipse(in: circle(snap(j.at, wireWidth), dot)) }
        let parts = m.schComponents
        for c in parts { add(c) }
        let boxed = Dictionary(parts.filter { $0.symbol == nil }.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        for p in m.schPorts { if let id = p.componentId, boxed[id] != nil { addLead(p) } }

        // Text, most important first: anything that would run into text or parts already there is left out.
        for l in m.schLabels { add(l) }
        for (name, f) in frames { labels.addObstacle(drawn[name] ?? f) }
        let pinSize = len(0.115)
        let pinNames = pinSize >= Self.smallest
        for tx in m.schTexts {
            if let id = tx.componentId {
                // Too small for pin names: the chip's name goes in the middle of its box instead.
                guard pinNames || boxed[id] == nil else { continue }
                place(tx.text, size: len(tx.size * 0.92), weight: tx.text == id ? .bold : .medium, color: tx.text == id ? Palette.schBody : Palette.schMuted,
                      at: point(tx.at), anchor: Self.anchor(tx.anchor))
            }
        }
        if !pinNames {
            for (name, c) in boxed { if let r = frames[name] { placeCentred(name, part: c.mpn, in: r) } }
        }
        for w in m.schWires {
            let a = point(w.a), b = point(w.b)
            labels.addWire(CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y)).insetBy(dx: -1, dy: -1))
        }
        for c in parts where c.symbol != nil { placeName(c) }
        for tx in m.schTexts where tx.componentId == nil {
            let up = tx.anchor.hasPrefix("bottom"), at = point(tx.at)
            // A name halfway along an upright wire goes beside it, not across it.
            if m.schWires.contains(where: { abs($0.a.x - tx.at.x) < 0.01 && abs($0.b.x - tx.at.x) < 0.01 && min($0.a.y, $0.b.y) + 0.05 < tx.at.y && tx.at.y < max($0.a.y, $0.b.y) - 0.05 }) {
                place(tx.text, size: len(tx.size * 0.92), weight: .medium, color: Palette.schWire(.signal),
                      at: CGPoint(x: at.x + wireWidth / 2 + len(0.05), y: at.y), anchor: .leading)
                continue
            }
            place(tx.text, size: len(tx.size * 0.92), weight: .medium, color: Palette.schWire(.signal),
                  at: CGPoint(x: at.x, y: at.y + (up ? -1 : 1) * (wireWidth / 2 + len(0.03))), anchor: Self.anchor(tx.anchor))
        }
        if pinNames { for p in m.schPorts { if let id = p.componentId, boxed[id] != nil { addPinText(p, size: pinSize) } } }

        for (role, ink) in roles {
            if !ink.wires.isEmpty || !ink.dots.isEmpty { wires[role] = Wires(lines: Path(ink.wires), dots: Path(ink.dots)) }
            if !ink.shapes.isEmpty || !ink.marks.isEmpty { tags[role] = Tags(shapes: Path(ink.shapes), marks: Path(ink.marks)) }
        }
        (leads, idleLeads) = (Path(leadInk), Path(idleInk))
        (bodies, outlines, solids) = (Path(bodyInk), Path(outlineInk), Path(solidInk))
        text = textInk.map { ($0.key, Path($0.value)) }
    }

    // MARK: Coordinates

    private func len(_ units: CGFloat) -> CGFloat { units * scale }
    private func point(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * scale, y: -p.y * scale) }
    /// The nearest spot where a line `width` wide covers whole pixels.
    private func snap(_ p: CGPoint, _ width: CGFloat) -> CGPoint { snapPoint(point(p), width) }
    private func snapPoint(_ p: CGPoint, _ width: CGFloat) -> CGPoint {
        let half: CGFloat = Int((width * ds).rounded()) % 2 == 0 ? 0 : 0.5
        return CGPoint(x: ((p.x * ds - half).rounded() + half) / ds, y: ((p.y * ds - half).rounded() + half) / ds)
    }
    private func circle(_ c: CGPoint, _ r: CGFloat) -> CGRect { CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2) }

    // MARK: Wires and pins

    private mutating func add(_ w: CircuitModel.SchWire) {
        let a = snap(w.a, wireWidth), b = snap(w.b, wireWidth)
        let p = roles[w.role]!.wires
        p.move(to: a)
        let d = hypot(b.x - a.x, b.y - a.y)
        if w.crossing, d >= 4 {
            // Hop over the wire it crosses.
            let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), angle = atan2(b.y - a.y, b.x - a.x)
            p.addArc(center: mid, radius: d / 2, startAngle: angle + .pi, endAngle: angle, clockwise: abs(angle) > .pi / 2)
        } else {
            p.addLine(to: b)
        }
    }

    private static func inward(_ side: String?) -> CGVector {
        switch side {
        case "left": CGVector(dx: 1, dy: 0)
        case "right": CGVector(dx: -1, dy: 0)
        case "top": CGVector(dx: 0, dy: 1)
        default: CGVector(dx: 0, dy: -1)
        }
    }

    private mutating func addLead(_ p: CircuitModel.SchPort) {
        let v = Self.inward(p.side)
        let end = snap(p.at, thinWidth)
        let box = snapPoint(CGPoint(x: end.x + v.dx * len(p.lead), y: end.y + v.dy * len(p.lead)), thinWidth)
        if p.connected {
            leadInk.move(to: end); leadInk.addLine(to: box)
        } else {
            // Nothing on this pin: a short lead with an open end.
            let r = len(0.03), stub = len(p.lead * 0.5)
            let tip = snapPoint(CGPoint(x: box.x - v.dx * stub, y: box.y - v.dy * stub), thinWidth)
            idleInk.move(to: tip); idleInk.addLine(to: box)
            if r >= 1.2 { idleInk.addEllipse(in: circle(CGPoint(x: tip.x - v.dx * r, y: tip.y - v.dy * r), r)) }
        }
    }

    private mutating func addPinText(_ p: CircuitModel.SchPort, size: CGFloat) {
        let v = Self.inward(p.side), at = point(p.at)
        let edge = CGPoint(x: at.x + v.dx * len(p.lead), y: at.y + v.dy * len(p.lead))
        let upright = v.dx == 0
        if let label = p.label {
            let inset = len(0.06)
            place(label, size: size, weight: .medium, color: p.connected ? Palette.schBody : Palette.schMuted, at: CGPoint(x: edge.x + v.dx * inset, y: edge.y + v.dy * inset),
                  anchor: upright ? (v.dy > 0 ? .trailing : .leading) : (v.dx > 0 ? .leading : .trailing), upright: upright)
        }
        let small = len(0.075)
        if let n = p.number, small >= Self.smallest {
            // The pin's number sits on its lead, next to the box.
            let gap = len(0.05), over = thinWidth / 2 + len(0.02)
            let spot = upright ? CGPoint(x: edge.x - over, y: edge.y - v.dy * gap) : CGPoint(x: edge.x - v.dx * gap, y: edge.y - over)
            let anchor: UnitPoint = upright ? UnitPoint(x: v.dy > 0 ? 0 : 1, y: 1) : UnitPoint(x: v.dx > 0 ? 1 : 0, y: 1)
            place("\(n)", size: small, color: Palette.schMuted, at: spot, anchor: anchor, upright: upright)
        }
    }

    // MARK: Parts

    private mutating func add(_ c: CircuitModel.Component) {
        guard let cc = c.schCenter, let sz = c.schSize else { return }
        let a = snap(CGPoint(x: cc.x - sz.width / 2, y: cc.y + sz.height / 2), bodyWidth)
        let b = snap(CGPoint(x: cc.x + sz.width / 2, y: cc.y - sz.height / 2), bodyWidth)
        let box = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
        frames[c.name] = box
        guard let name = c.symbol, let sym = SchematicSymbols.all[name] else {
            let path = CGPath(roundedRect: box, cornerWidth: min(3, len(0.03)), cornerHeight: min(3, len(0.03)), transform: nil)
            bodyInk.addPath(path)
            outlineInk.addPath(path)
            return
        }
        func at(_ p: CGPoint) -> CGPoint { snap(CGPoint(x: cc.x + p.x - sym.center.x, y: cc.y + p.y - sym.center.y), bodyWidth) }
        let closed = CGMutablePath(), open = CGMutablePath(), solid = CGMutablePath()
        for l in sym.bodies { closed.addLines(between: l.map(at)); closed.closeSubpath() }
        for o in sym.circles { closed.addEllipse(in: circle(at(o.center), len(o.radius))) }
        if name.contains("led"), let color = Self.light(c.value) { lit.append((Path(closed), color)) } else { bodyInk.addPath(closed) }
        for l in sym.lines { open.addLines(between: l.map(at)) }
        for l in sym.solids { solid.addLines(between: l.map(at)); solid.closeSubpath() }
        outlineInk.addPath(closed); outlineInk.addPath(open); solidInk.addPath(solid)
        drawn[c.name] = [closed, open, solid].filter { !$0.isEmpty }.reduce(CGRect.null) { $0.union($1.boundingBoxOfPath) }
    }

    private static func light(_ value: String?) -> Color? {
        guard let v = value?.lowercased() else { return nil }
        let colors: [(String, UInt32)] = [("red", 0xE8604C), ("green", 0x6CC070), ("blue", 0x5B9BE6), ("yellow", 0xF2CC4B), ("orange", 0xF29A4B), ("amber", 0xF2B04B)]
        return colors.first { v.contains($0.0) }.map { Color(hex: $0.1) }
    }

    /// A part's name over its value: beside an upright part, above or below one lying down.
    private mutating func placeName(_ c: CircuitModel.Component) {
        guard let r = drawn[c.name] ?? frames[c.name] else { return }
        let size = readable(len(0.15), upTo: 0.36), small = len(0.13)
        guard size >= Self.smallest else { return }
        let gap = max(3, len(0.05)), line = size * 1.15
        let value = c.value.flatMap { c.symbol?.contains("led") == true ? $0.replacingOccurrences(of: "LED ", with: "") : $0 }
        let two: CGFloat = value == nil || small < Self.smallest ? 0 : 1
        let right = (CGPoint(x: r.maxX + gap, y: r.midY - two * line / 2), UnitPoint.leading)
        let left = (CGPoint(x: r.minX - gap, y: r.midY - two * line / 2), UnitPoint.trailing)
        let above = (CGPoint(x: r.midX, y: r.minY - gap - two * line), UnitPoint.bottom)
        let below = (CGPoint(x: r.midX, y: r.maxY + gap), UnitPoint.top)
        let lying = c.symbol?.hasSuffix("_left") == true || c.symbol?.hasSuffix("_right") == true || c.symbol?.hasSuffix("_horz") == true
        let spots = lying ? [above, below, right, left] : [right, left, above, below]
        // Clear of everything with the value, then the name alone, then the name over a wire.
        for (withValue, overWires) in [(two == 1, false), (false, false), (false, true)] {
            for (at, anchor) in spots {
                let under = CGPoint(x: at.x, y: at.y + line)
                let avoid: LabelLayout.Avoid = overWires ? .parts : .partsAndWires
                guard isFree(c.name, size: size, weight: .bold, at: at, anchor: anchor, avoid: avoid) else { continue }
                if withValue, let value, !isFree(value, size: small, weight: .regular, at: under, anchor: anchor, avoid: avoid) { continue }
                place(c.name, size: size, weight: .bold, color: Palette.schBody, at: at, anchor: anchor)
                if withValue, let value { place(value, size: small, color: Palette.schMuted, at: under, anchor: anchor) }
                return
            }
        }
    }

    private mutating func placeCentred(_ name: String, part: String?, in r: CGRect) {
        let fit = min(12, r.height * 0.5, r.width * 0.9 / GlyphPaths.shared.width(name, weight: .bold))
        guard fit >= Self.smallest else { return }
        let sub = part.map { min(fit * 0.75, r.width * 0.92 / GlyphPaths.shared.width($0, weight: .regular)) } ?? 0
        let two = sub >= Self.smallest && r.height > fit * 2.6
        place(name, size: fit, weight: .bold, color: Palette.schBody, at: CGPoint(x: r.midX, y: r.midY - (two ? fit * 0.6 : 0)), anchor: .center)
        if two, let part { place(part, size: sub, color: Palette.schMuted, at: CGPoint(x: r.midX, y: r.midY + fit * 0.6), anchor: .center) }
    }

    // MARK: Net labels

    /// Ground as the three-bar symbol, power as a bar with its name, other nets as a tag pointing at the wire.
    private mutating func add(_ l: CircuitModel.SchLabel) {
        let at = snap(l.at, bodyWidth)
        // Which way the label goes from the wire's end.
        let v: CGVector = switch l.side {
        case "left": CGVector(dx: 1, dy: 0)
        case "right": CGVector(dx: -1, dy: 0)
        case "top": CGVector(dx: 0, dy: 1)
        default: CGVector(dx: 0, dy: -1)
        }
        let size = readable(len(0.13), upTo: v.dx == 0 ? 0.32 : 0.2), color = Palette.schWire(l.role)
        func out(_ d: CGFloat, _ side: CGFloat = 0) -> CGPoint {
            snapPoint(CGPoint(x: at.x + v.dx * len(d) - v.dy * len(side), y: at.y + v.dy * len(d) + v.dx * len(side)), bodyWidth)
        }
        let ink = roles[l.role]!
        func bar(_ d: CGFloat, _ half: CGFloat) { ink.marks.move(to: out(d, -half)); ink.marks.addLine(to: out(d, half)) }
        let past: UnitPoint = v.dx > 0 ? .leading : v.dx < 0 ? .trailing : v.dy > 0 ? .top : .bottom
        if l.role == .ground {
            ink.marks.move(to: at); ink.marks.addLine(to: out(0.09))
            for (d, half) in [(0.09, 0.12), (0.135, 0.075), (0.18, 0.03)] as [(CGFloat, CGFloat)] { bar(d, half) }
            labels.occupy(CGRect(origin: out(0, -0.12), size: .zero).union(CGRect(origin: out(0.18, 0.12), size: .zero)))
            place(l.text, size: len(0.11), weight: .medium, color: color, at: out(0.23), anchor: past)
        } else if v.dx == 0 {
            // Up or down from the wire: a bar (power) or just a stem, with the name past it.
            ink.marks.move(to: at); ink.marks.addLine(to: out(0.14))
            if l.role == .power || l.rail { bar(0.14, 0.12) }
            labels.occupy(CGRect(origin: out(0, -0.12), size: .zero).union(CGRect(origin: out(0.14, 0.12), size: .zero)))
            place(l.text, size: size, weight: .bold, color: color, at: out(0.18), anchor: past)
        } else {
            let half: CGFloat = 0.082
            let w = GlyphPaths.shared.width(l.text, weight: .bold) * size / scale
            let shown = size >= Self.smallest
            // Too small to read: only the tag's point, so the net still shows it goes somewhere.
            let long = shown ? half + w + 0.06 : half * 1.6
            let tag = CGMutablePath()
            tag.addLines(between: [at, out(half, -half), out(long, -half), out(long, half), out(half, half)])
            tag.closeSubpath()
            ink.shapes.addPath(tag)
            if shown {
                draw(l.text, size: size, weight: .bold, color: color, at: CGPoint(x: at.x + v.dx * len(half + 0.01), y: at.y), anchor: past)
            }
            labels.occupy(tag.boundingBoxOfPath.insetBy(dx: 0, dy: 1))
        }
    }

    // MARK: Text

    /// `size`, or 6.5 pt while that is no bigger than `limit` units, so names outlast the smaller text as you zoom out.
    private func readable(_ size: CGFloat, upTo limit: CGFloat) -> CGFloat { len(limit) >= 6.5 ? max(size, 6.5) : size }

    private func isFree(_ s: String, size: CGFloat, weight: Font.Weight, at: CGPoint, anchor: UnitPoint, avoid: LabelLayout.Avoid) -> Bool {
        labels.isFree(GlyphPaths.shared.box(s, size: size, weight: weight, at: at, anchor: anchor), avoid: avoid)
    }

    private mutating func place(_ s: String, size: CGFloat, weight: Font.Weight = .regular, color: Color, at: CGPoint, anchor: UnitPoint, upright: Bool = false) {
        guard size >= Self.smallest, !s.isEmpty else { return }
        let box = GlyphPaths.shared.box(s, size: size, weight: weight, at: at, anchor: anchor, upright: upright)
        guard labels.isFree(box, avoid: .text) else { return }
        labels.occupy(box)
        draw(s, size: size, weight: weight, color: color, at: at, anchor: anchor, upright: upright)
    }

    private mutating func draw(_ s: String, size: CGFloat, weight: Font.Weight, color: Color, at: CGPoint, anchor: UnitPoint, upright: Bool = false) {
        if textInk[color] == nil { textInk[color] = CGMutablePath() }
        textInk[color]!.addPath(GlyphPaths.shared.path(s, weight: weight), transform:
            GlyphPaths.shared.transform(s, size: size, weight: weight, at: at, anchor: anchor, upright: upright, displayScale: ds))
    }

    /// circuit-json text anchors name the point of the text box that sits on `position`.
    static func anchor(_ a: String) -> UnitPoint {
        switch a {
        case "left", "center_left": .leading
        case "right", "center_right": .trailing
        case "top", "top_center": .top
        case "bottom", "bottom_center": .bottom
        case "top_left": .topLeading
        case "top_right": .topTrailing
        case "bottom_left": .bottomLeading
        case "bottom_right": .bottomTrailing
        default: .center
        }
    }
}

/// tscircuit's schematic symbols (`symbols.json`, written by `engine/build-symbols.ts`): outlines in
/// schematic units, +y up, whose pins land on the circuit's ports.
struct SchematicSymbols: Sendable {
    var center: CGPoint
    var lines: [[CGPoint]], bodies: [[CGPoint]], solids: [[CGPoint]]
    var circles: [(center: CGPoint, radius: CGFloat)]

    static let all: [String: SchematicSymbols] = {
        struct Raw: Decodable { var c: [Double]; var p: [[Double]]; var b: [[Double]]; var f: [[Double]]; var o: [[Double]] }
        guard let url = Bundle.main.url(forResource: "symbols", withExtension: "json"), let data = try? Data(contentsOf: url),
              let raw = try? JSONDecoder().decode([String: Raw].self, from: data) else { return [:] }
        func points(_ v: [Double]) -> [CGPoint] { stride(from: 0, to: v.count - 1, by: 2).map { CGPoint(x: v[$0], y: v[$0 + 1]) } }
        return raw.mapValues { r in
            SchematicSymbols(center: CGPoint(x: r.c[0], y: r.c[1]), lines: r.p.map(points), bodies: r.b.map(points), solids: r.f.map(points),
                             circles: r.o.map { (CGPoint(x: $0[0], y: $0[1]), CGFloat($0[2])) })
        }
    }()
}

/// Which places on the drawing are taken, for greedy label placement.
struct LabelLayout {
    enum Avoid { case text, parts, partsAndWires }
    private var placed: [CGRect] = [], parts: [CGRect] = [], wires: [CGRect] = []

    mutating func addObstacle(_ r: CGRect) { parts.append(r) }
    mutating func addWire(_ r: CGRect) { wires.append(r) }
    mutating func occupy(_ r: CGRect) { placed.append(r) }

    func isFree(_ r: CGRect, avoid: Avoid) -> Bool {
        if placed.contains(where: { $0.intersects(r) }) { return false }
        if avoid != .text, parts.contains(where: { $0.intersects(r) }) { return false }
        return avoid != .partsAndWires || !wires.contains(where: { $0.intersects(r) })
    }
}

/// Text in the monospaced system font as outlines, kept per string at 1 pt. Text drawn as `Text` is
/// laid out again on every frame, which was most of the time a schematic took to draw.
@MainActor
final class GlyphPaths {
    static let shared = GlyphPaths()
    private struct Key: Hashable { var text: String; var weight: Font.Weight }
    private var kept: [Key: (path: CGPath, width: CGFloat)] = [:]
    /// Height of a capital, as a share of the font size.
    static let cap: CGFloat = 0.705

    /// Outline at 1 pt from the start of the baseline, +y up.
    func path(_ s: String, weight: Font.Weight) -> CGPath { entry(s, weight).path }
    func width(_ s: String, weight: Font.Weight) -> CGFloat { entry(s, weight).width }

    func box(_ s: String, size: CGFloat, weight: Font.Weight, at: CGPoint, anchor: UnitPoint, upright: Bool = false) -> CGRect {
        let w = width(s, weight: weight) * size, h = Self.cap * size
        let r = upright ? CGRect(x: at.x - h * anchor.y, y: at.y - w * (1 - anchor.x), width: h, height: w)
                        : CGRect(x: at.x - w * anchor.x, y: at.y - h * anchor.y, width: w, height: h)
        return r.insetBy(dx: -1, dy: -1)
    }

    /// Puts `path` on screen (+y down) with `anchor` on `at`, the baseline on a whole pixel. `upright` reads bottom to top.
    func transform(_ s: String, size: CGFloat, weight: Font.Weight, at: CGPoint, anchor: UnitPoint, upright: Bool, displayScale ds: CGFloat) -> CGAffineTransform {
        func px(_ v: CGFloat) -> CGFloat { (v * ds).rounded() / ds }
        let w = width(s, weight: weight) * size, h = Self.cap * size
        return upright
            ? CGAffineTransform(a: 0, b: -size, c: -size, d: 0, tx: px(at.x + h * (1 - anchor.y)), ty: px(at.y + w * anchor.x))
            : CGAffineTransform(a: size, b: 0, c: 0, d: -size, tx: px(at.x - w * anchor.x), ty: px(at.y + h * (1 - anchor.y)))
    }

    private func entry(_ s: String, _ weight: Font.Weight) -> (path: CGPath, width: CGFloat) {
        let key = Key(text: s, weight: weight)
        if let e = kept[key] { return e }
        let size: CGFloat = 100
        #if os(macOS)
        let w: NSFont.Weight = weight == .bold ? .bold : weight == .semibold ? .semibold : weight == .medium ? .medium : .regular
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: w) as CTFont
        #else
        let w: UIFont.Weight = weight == .bold ? .bold : weight == .semibold ? .semibold : weight == .medium ? .medium : .regular
        let font = UIFont.monospacedSystemFont(ofSize: size, weight: w) as CTFont
        #endif
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        let out = CGMutablePath()
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            // The run's own font: a character the monospaced one lacks comes from another.
            let runFont = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String] as! CTFont
            let n = CTRunGetGlyphCount(run)
            var glyphs = [CGGlyph](repeating: 0, count: n), spots = [CGPoint](repeating: .zero, count: n)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &spots)
            for i in 0..<n {
                guard let g = CTFontCreatePathForGlyph(runFont, glyphs[i], nil) else { continue }
                out.addPath(g, transform: CGAffineTransform(a: 1 / size, b: 0, c: 0, d: 1 / size, tx: spots[i].x / size, ty: spots[i].y / size))
            }
        }
        let e = (out as CGPath, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) / size)
        if kept.count > 4000 { kept.removeAll() }
        kept[key] = e
        return e
    }
}
