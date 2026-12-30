import CoreGraphics
import Foundation

/// Circuit JSON decoded once per compile and indexed for the renderers. Decoding is lenient:
/// unknown element types are counted (and logged) but never fail the decode.
struct CircuitModel: Sendable {
    enum Layer: String, Sendable { case top, bottom }

    struct Component: Sendable, Identifiable {
        var id: String { name }
        /// What the app knows the part by. A name several parts have (the same board drawn twice, an
        /// R1 on each board) gets its board in front: "s1.R1". The core's `set_placement` reads that too.
        var name: String
        /// The name as the code has it ("R1"), when `name` carries the board.
        var sourceName: String?
        var ftype: String
        var mpn: String?
        var value: String?
        var footprint: String?
        var supplierPart: String?
        var pcbId: String?
        var center: CGPoint
        var size: CGSize
        var rotation: Double
        var layer: Layer
        /// Index into `boards` of the board the part is on.
        var board = 0
        var groupCenter: CGPoint
        var schCenter: CGPoint?
        var schSize: CGSize?
        var symbol: String?
        var height3D: Double
        /// The package's 3D model (OBJ), when the part has one (library parts from JLCPCB do).
        var modelURL: URL?
        /// Where the model goes in 3D, when the part has one.
        var model: ModelPlacement?
        /// Pins in pin-number order with what each connects to.
        var pins: [Pin] = []
        var displayPart: String {
            if let mpn, !mpn.isEmpty { return mpn }
            var parts: [String] = []
            if let value { parts.append(value) }
            if let footprint { parts.append(footprint) }
            return parts.isEmpty ? ftype.replacingOccurrences(of: "simple_", with: "") : parts.joined(separator: " ")
        }
    }

    /// A part's 3D model as `cad_component` places it: the model's `origin` point sits at `position`
    /// (mm, z up from the middle of the board's thickness), turned by `rotation` (degrees about x, y, z).
    struct ModelPlacement: Sendable {
        /// `model_obj_url` as written: a link, or a file of the project (`models/J1.obj`).
        var source: String
        var position: SIMD3<Double>
        var rotation: SIMD3<Double>
        var origin: SIMD3<Double>
    }

    struct Pin: Sendable, Identifiable, Hashable {
        var id: String { "\(number ?? 0)-\(name)" }
        var name: String
        var number: Int?
        /// The net's name, or the other pins it is wired to ("R1.pin1"), or nil when unconnected.
        var connection: String?
    }

    enum PadShape: Sendable {
        case rect(CGSize, rotation: Double, radius: CGFloat)
        case circle(CGFloat)
        case pill(CGSize, rotation: Double)
        case polygon([CGPoint])
    }

    struct Pad: Sendable {
        var center: CGPoint
        var shape: PadShape
        var layer: Layer
        var componentId: String?
        var portId: String?
        var board = 0
    }

    struct PlatedHole: Sendable {
        var center: CGPoint
        var outer: PadShape
        var holeDiameter: CGFloat
        var componentId: String?
    }

    struct Via: Sendable { var center: CGPoint; var outer: CGFloat; var hole: CGFloat }
    struct Hole: Sendable { var center: CGPoint; var diameter: CGFloat }
    struct Segment: Sendable { var a: CGPoint; var b: CGPoint; var width: CGFloat; var layer: Layer; var board = 0 }
    struct Polyline: Sendable { var points: [CGPoint]; var width: CGFloat; var layer: Layer; var componentId: String? }
    struct Text: Sendable { var text: String; var at: CGPoint; var size: CGFloat; var rotation: Double; var layer: Layer; var anchor: String }
    struct RectShape: Sendable { var center: CGPoint; var size: CGSize; var rotation: Double; var layer: Layer; var componentId: String? }
    /// A slot or opening cut through the board or panel (a panel's routed slots between its tabs).
    struct Cutout: Sendable { var shape: PadShape; var center: CGPoint }
    struct Ratline: Sendable { var a: CGPoint; var b: CGPoint }
    /// One board of the circuit. A circuit can hold several: a panel, boards side by side, or a board
    /// mounted over another (`<mountedboard>`), which sits `gap` mm above (or below) its carrier.
    struct Board: Sendable, Identifiable {
        var id: String
        var name: String
        var center: CGPoint
        var size: CGSize
        var outline: [CGPoint] = []
        var thickness = 1.6
        /// The board this one is mounted on.
        var carrier: String?
        var gap = 0.0
        /// Mounted with its top side towards the carrier.
        var faceDown = false
        /// Height of the board's middle over the first board's middle, in mm (3D views).
        var lift = 0.0
        var rect: CGRect { CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height) }
        var isMounted: Bool { carrier != nil }
        /// Height of the middle of a slab `h` mm thick lying on the given side of the board.
        func surface(_ layer: Layer, height h: Double = 0) -> Double {
            let up = (layer == .top) != faceDown
            return lift + (up ? 1 : -1) * (thickness / 2 + h / 2)
        }
    }

    /// What a net is for: the schematic colours its wires and labels by it.
    enum NetRole: Sendable, CaseIterable { case ground, signal, power }
    /// `crossing`: this piece passes over another wire without joining it.
    struct SchWire: Sendable { var a: CGPoint; var b: CGPoint; var role: NetRole; var crossing: Bool }
    struct SchJunction: Sendable { var at: CGPoint; var role: NetRole }
    /// `lead` is how far outside the part's box the pin's end (`at`) is.
    struct SchPort: Sendable {
        var at: CGPoint; var label: String?; var number: Int?; var side: String?; var lead: CGFloat; var connected: Bool; var componentId: String?
    }
    /// `rail`: drawn as a power bar or ground symbol, not a tag.
    struct SchLabel: Sendable { var text: String; var at: CGPoint; var side: String; var role: NetRole; var rail: Bool }
    /// `componentId` is set on a part's own name and part number, not on a wire's net name.
    struct SchText: Sendable { var text: String; var at: CGPoint; var size: CGFloat; var anchor: String; var componentId: String? }

    /// Differs for every decoded circuit, so renderers know when to rebuild what they cached.
    private(set) var revision: UUID?
    var boardCenter = CGPoint.zero
    var boardSize = CGSize(width: 50, height: 40)
    var boardOutline: [CGPoint] = []
    var boardThickness = 1.6
    /// Every board, carriers before the boards mounted on them. `boardCenter`, `boardSize` and
    /// `boardOutline` are the first one's. Never empty.
    var boards: [Board] = [Board(id: "", name: "board", center: .zero, size: CGSize(width: 50, height: 40))]
    /// The panel the boards are cut from, when there is one.
    var panel: CGRect?
    var components: [Component] = []
    var pads: [Pad] = []
    var platedHoles: [PlatedHole] = []
    var vias: [Via] = []
    var holes: [Hole] = []
    var cutouts: [Cutout] = []
    /// Lines for the board house, not copper or ink: a panel's V-score cuts.
    var fabPaths: [Polyline] = []
    var traces: [Segment] = []
    var silkPaths: [Polyline] = []
    var silkTexts: [Text] = []
    var courtyards: [RectShape] = []
    var ratsnest: [Ratline] = []
    var schComponents: [Component] { components.filter { $0.schCenter != nil } }
    var schPorts: [SchPort] = []
    var schWires: [SchWire] = []
    var schJunctions: [SchJunction] = []
    var schLabels: [SchLabel] = []
    var schTexts: [SchText] = []
    var portPositions: [String: CGPoint] = [:]
    var elementCount = 0
    var sourceTraceCount = 0
    var unknownTypes: Set<String> = []

    var isEmpty: Bool { components.isEmpty && pads.isEmpty }

    func component(named n: String) -> Component? { components.first { $0.name == n } }
    func component(pcbId: String) -> Component? { components.first { $0.pcbId == pcbId } }

    /// Board-space bounds of everything drawn on the PCB.
    var pcbBounds: CGRect {
        boards.reduce(panel ?? .null) { $0.union($1.rect) }
    }

    /// Lowest and highest point of the boards' own slabs, in mm (a stack is taller than one board).
    var stackHeight: ClosedRange<Double> {
        let lo = boards.map { $0.lift - $0.thickness / 2 }.min() ?? 0, hi = boards.map { $0.lift + $0.thickness / 2 }.max() ?? 0
        return lo...hi
    }

    var schBounds: CGRect {
        var r = CGRect.null
        for c in schComponents {
            guard let p = c.schCenter, let s = c.schSize else { continue }
            r = r.union(CGRect(x: p.x - s.width / 2, y: p.y - s.height / 2, width: s.width, height: s.height))
        }
        for w in schWires { r = r.union(CGRect(origin: w.a, size: .zero)).union(CGRect(origin: w.b, size: .zero)) }
        for l in schLabels { r = r.union(CGRect(x: l.at.x - 0.5, y: l.at.y - 0.3, width: 1, height: 0.6)) }
        return r.isNull ? CGRect(x: -5, y: -5, width: 10, height: 10) : r.insetBy(dx: -1, dy: -1)
    }

    /// Topmost component whose footprint contains `p` (board mm), preferring the given layer.
    func hitTest(_ p: CGPoint, layer: Layer = .top, slop: CGFloat = 0.4) -> Component? {
        let hits = components.filter { c in
            let w = c.size.width + slop * 2, h = c.size.height + slop * 2
            return abs(p.x - c.center.x) <= w / 2 && abs(p.y - c.center.y) <= h / 2
        }
        return hits.sorted { a, b in
            if a.layer != b.layer { return a.layer == layer }
            return a.size.width * a.size.height < b.size.width * b.size.height
        }.first
    }

    func schHitTest(_ p: CGPoint) -> Component? {
        schComponents.first { c in
            guard let cc = c.schCenter, let s = c.schSize else { return false }
            return abs(p.x - cc.x) <= s.width / 2 + 0.2 && abs(p.y - cc.y) <= s.height / 2 + 0.2
        }
    }

    // MARK: Decode

    static func decode(_ data: Data) -> CircuitModel {
        guard let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return CircuitModel() }
        return CircuitModel(elements: arr)
    }

    init() {}

    init(elements arr: [[String: Any]]) {
        revision = UUID()
        elementCount = arr.count
        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap { Double($0.replacingOccurrences(of: "mm", with: "")) } }
        func pt(_ v: Any?) -> CGPoint? {
            guard let d = v as? [String: Any], let x = num(d["x"]), let y = num(d["y"]) else { return nil }
            return CGPoint(x: x, y: y)
        }
        func xy(_ e: [String: Any]) -> CGPoint { CGPoint(x: num(e["x"]) ?? 0, y: num(e["y"]) ?? 0) }
        func layer(_ v: Any?) -> Layer { (v as? String) == "bottom" ? .bottom : .top }
        func str(_ v: Any?) -> String? { v as? String }

        var byType: [String: [[String: Any]]] = [:]
        for e in arr { byType[str(e["type"]) ?? "", default: []].append(e) }
        sourceTraceCount = byType["source_trace"]?.count ?? 0

        let sources = Dictionary((byType["source_component"] ?? []).compactMap { e in str(e["source_component_id"]).map { ($0, e) } }, uniquingKeysWith: { a, _ in a })
        let groups = Dictionary((byType["pcb_group"] ?? []).compactMap { e in str(e["pcb_group_id"]).map { ($0, e) } }, uniquingKeysWith: { a, _ in a })
        let schBySource = Dictionary((byType["schematic_component"] ?? []).compactMap { e in str(e["source_component_id"]).map { ($0, e) } }, uniquingKeysWith: { a, _ in a })
        let cadBySource = Dictionary((byType["cad_component"] ?? []).compactMap { e in str(e["source_component_id"]).map { ($0, e) } }, uniquingKeysWith: { a, _ in a })

        // Boards: the engine names them and links each PCB element to its board (`pcb_board_id`).
        var found: [Board] = (byType["pcb_board"] ?? []).enumerated().map { i, b in
            let size = CGSize(width: num(b["width"]) ?? 50, height: num(b["height"]) ?? 40)
            var board = Board(id: str(b["pcb_board_id"]) ?? "board\(i)", name: str(b["board_name"]) ?? "board\(i + 1)", center: pt(b["center"]) ?? .zero, size: size)
            if let outline = b["outline"] as? [[String: Any]], outline.count > 2 {
                board.outline = outline.map { xy($0) }
                let xs = board.outline.map(\.x), ys = board.outline.map(\.y)
                if size.width <= 0 || size.height <= 0, let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() {
                    board.size = CGSize(width: x1 - x0, height: y1 - y0)
                    board.center = CGPoint(x: (x0 + x1) / 2, y: (y0 + y1) / 2)
                }
            }
            board.thickness = num(b["thickness"]) ?? 1.6
            if (b["is_mounted_to_carrier_board"] as? Bool) == true {
                board.carrier = str(b["carrier_pcb_board_id"]) ?? ""
                board.gap = num(b["board_to_board_distance"]) ?? 5
                board.faceDown = str(b["mount_orientation"]) == "faceDown"
            }
            return board
        }
        // Carriers first, so a mounted board is drawn over its carrier and its height is known.
        found = found.filter { !$0.isMounted } + found.filter(\.isMounted)
        for i in found.indices {
            guard let cid = found[i].carrier else { continue }
            let carrier = found[..<i].first { $0.id == cid } ?? found.first { !$0.isMounted }
            found[i].lift = (carrier?.lift ?? 0) + (carrier?.thickness ?? 1.6) / 2 + found[i].gap + found[i].thickness / 2
        }
        if let first = found.first {
            boards = found
            boardCenter = first.center
            boardSize = first.size
            boardThickness = first.thickness
            boardOutline = first.outline
        }
        if let p = byType["pcb_panel"]?.first, let w = num(p["width"]), let h = num(p["height"]), w > 0, h > 0 {
            let c = pt(p["center"]) ?? .zero
            panel = CGRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h)
        }
        let boardIndex = Dictionary(boards.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        func boardOf(_ e: [String: Any]) -> Int { str(e["pcb_board_id"]).flatMap { boardIndex[$0] } ?? 0 }
        var boardOfComponent: [String: Int] = [:]

        // Pins: what each connects to, by connectivity key (shared with the net it's on).
        var netByKey: [String: String] = [:]
        for n in byType["source_net"] ?? [] {
            if let k = str(n["subcircuit_connectivity_map_key"]), let name = str(n["name"]) { netByKey[k] = name }
        }
        var roleByKey: [String: NetRole] = [:], roleByNet: [String: NetRole] = [:]
        for n in byType["source_net"] ?? [] {
            let role: NetRole = (n["is_ground"] as? Bool) == true ? .ground : (n["is_power"] as? Bool) == true ? .power : .signal
            if let k = str(n["subcircuit_connectivity_map_key"]) { roleByKey[k] = role }
            if let id = str(n["source_net_id"]) { roleByNet[id] = role }
        }
        let ports = byType["source_port"] ?? []
        var portsByKey: [String: [String]] = [:]
        func portRef(_ p: [String: Any]) -> String {
            let owner = str(p["source_component_id"]).flatMap { str(sources[$0]?["name"]) } ?? "?"
            return "\(owner).\(str(p["name"]) ?? "?")"
        }
        for p in ports { if let k = str(p["subcircuit_connectivity_map_key"]) { portsByKey[k, default: []].append(portRef(p)) } }
        var pinsBySource: [String: [Pin]] = [:]
        for p in ports {
            guard let sid = str(p["source_component_id"]) else { continue }
            var conn: String?
            if let k = str(p["subcircuit_connectivity_map_key"]) {
                if let net = netByKey[k] { conn = net }
                else {
                    let me = portRef(p)
                    let others = (portsByKey[k] ?? []).filter { $0 != me }
                    if !others.isEmpty { conn = others.prefix(3).joined(separator: ", ") + (others.count > 3 ? "…" : "") }
                }
            }
            pinsBySource[sid, default: []].append(Pin(name: str(p["name"]) ?? "?", number: (p["pin_number"] as? NSNumber)?.intValue, connection: conn))
        }

        for p in byType["pcb_component"] ?? [] {
            if let id = str(p["pcb_component_id"]) { boardOfComponent[id] = boardOf(p) }
            guard let sid = str(p["source_component_id"]), let s = sources[sid], let name = str(s["name"]) else { continue }
            var gc = CGPoint.zero
            if let gid = str(p["pcb_group_id"]), let g = groups[gid] { gc = pt(g["anchor_position"]) ?? pt(g["center"]) ?? .zero }
            let sch = schBySource[sid]
            let cad = cadBySource[sid]
            let ftype = str(s["ftype"]) ?? ""
            let value = str(s["display_value"]) ?? str(s["display_resistance"]) ?? str(s["display_capacitance"]) ?? str(s["display_inductance"]) ?? str(s["color"]).map { "LED \($0)" }
            var supplier: String?
            if let sp = s["supplier_part_numbers"] as? [String: [String]], let j = sp["jlcpcb"]?.first { supplier = j }
            let size = CGSize(width: num(p["width"]) ?? 1, height: num(p["height"]) ?? 1)
            let h3: Double = switch ftype {
            case "simple_chip": max(1.2, min(3.2, Double(min(size.width, size.height)) * 0.35))
            case "simple_capacitor", "simple_resistor": 0.5
            case "simple_led": 0.8
            default: 1.0
            }
            components.append(Component(
                name: name, ftype: ftype, mpn: str(s["manufacturer_part_number"]), value: value,
                footprint: str(cad?["footprinter_string"]), supplierPart: supplier, pcbId: str(p["pcb_component_id"]),
                center: pt(p["center"]) ?? .zero, size: size, rotation: num(p["rotation"]) ?? 0, layer: layer(p["layer"]),
                board: boardOf(p), groupCenter: gc, schCenter: pt(sch?["center"]),
                schSize: (sch?["size"] as? [String: Any]).map { CGSize(width: num($0["width"]) ?? 1, height: num($0["height"]) ?? 1) },
                symbol: str(sch?["symbol_name"]), height3D: h3,
                modelURL: str(cad?["model_obj_url"]).flatMap { URL(string: $0) },
                model: str(cad?["model_obj_url"]).flatMap { source in
                    func v3(_ any: Any?) -> SIMD3<Double> {
                        let d = any as? [String: Any]
                        return SIMD3(num(d?["x"]) ?? 0, num(d?["y"]) ?? 0, num(d?["z"]) ?? 0)
                    }
                    return source.isEmpty ? nil : ModelPlacement(source: source, position: v3(cad?["position"]), rotation: v3(cad?["rotation"]), origin: v3(cad?["model_origin_position"]))
                },
                pins: (pinsBySource[sid] ?? []).sorted { ($0.number ?? .max, $0.name) < ($1.number ?? .max, $1.name) }))
        }
        // Parts that share a name are told apart by their board.
        let sourceIds = (byType["pcb_component"] ?? []).compactMap { p in str(p["source_component_id"]).flatMap { sid in str(sources[sid]?["name"]).map { _ in sid } } }
        let shared = Set(Dictionary(grouping: components, by: \.name).filter { $0.value.count > 1 }.keys)
        var nameBySource: [String: String] = [:]
        if boards.count > 1, !shared.isEmpty {
            var taken = Set(components.map(\.name))
            for i in components.indices where shared.contains(components[i].name) {
                let full = "\(boards[min(components[i].board, boards.count - 1)].name).\(components[i].name)"
                guard !taken.contains(full) else { continue }
                taken.insert(full)
                components[i].sourceName = components[i].name
                components[i].name = full
            }
        }
        for (i, sid) in sourceIds.enumerated() where i < components.count { nameBySource[sid] = components[i].name }
        // By the code's name, so every R1 is together, then by board.
        components.sort {
            let a = $0.sourceName ?? $0.name, b = $1.sourceName ?? $1.name
            return a == b ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : a.localizedStandardCompare(b) == .orderedAscending
        }

        for p in byType["pcb_smtpad"] ?? [] {
            let c = xy(p)
            let shape: PadShape
            switch str(p["shape"]) {
            case "circle": shape = .circle(CGFloat(num(p["radius"]) ?? 0.3))
            case "pill", "rotated_pill":
                shape = .pill(CGSize(width: num(p["width"]) ?? 0.6, height: num(p["height"]) ?? 0.6), rotation: num(p["ccw_rotation"]) ?? 0)
            case "polygon":
                shape = .polygon(((p["points"] as? [[String: Any]]) ?? []).map { xy($0) })
            default:
                shape = .rect(CGSize(width: num(p["width"]) ?? 0.6, height: num(p["height"]) ?? 0.6), rotation: num(p["ccw_rotation"]) ?? 0,
                              radius: CGFloat(num(p["rect_border_radius"]) ?? num(p["corner_radius"]) ?? 0))
            }
            pads.append(Pad(center: shape.isPolygon ? .zero : c, shape: shape, layer: layer(p["layer"]), componentId: str(p["pcb_component_id"]), portId: str(p["pcb_port_id"]),
                            board: str(p["pcb_component_id"]).flatMap { boardOfComponent[$0] } ?? boardOf(p)))
        }
        for h in byType["pcb_plated_hole"] ?? [] {
            let hole = CGFloat(num(h["hole_diameter"]) ?? num(h["hole_width"]) ?? 0.8)
            let outer: PadShape
            switch str(h["shape"]) {
            case "circle": outer = .circle(CGFloat(num(h["outer_diameter"]) ?? Double(hole) * 1.6) / 2)
            case "pill", "oval":
                outer = .pill(CGSize(width: num(h["outer_width"]) ?? 1.5, height: num(h["outer_height"]) ?? 1), rotation: num(h["ccw_rotation"]) ?? 0)
            default:
                outer = .rect(CGSize(width: num(h["rect_pad_width"]) ?? 1.5, height: num(h["rect_pad_height"]) ?? 1.5), rotation: 0,
                              radius: CGFloat(num(h["rect_border_radius"]) ?? 0))
            }
            platedHoles.append(PlatedHole(center: xy(h), outer: outer, holeDiameter: hole, componentId: str(h["pcb_component_id"])))
        }
        for v in byType["pcb_via"] ?? [] {
            vias.append(Via(center: xy(v), outer: CGFloat(num(v["outer_diameter"]) ?? 0.6), hole: CGFloat(num(v["hole_diameter"]) ?? 0.3)))
        }
        for h in byType["pcb_hole"] ?? [] {
            holes.append(Hole(center: xy(h), diameter: CGFloat(num(h["hole_diameter"]) ?? num(h["hole_width"]) ?? 1)))
        }
        for c in byType["pcb_cutout"] ?? [] {
            let center = pt(c["center"]) ?? .zero
            switch str(c["shape"]) {
            case "circle": cutouts.append(Cutout(shape: .circle(CGFloat(num(c["radius"]) ?? 0.5)), center: center))
            case "polygon": cutouts.append(Cutout(shape: .polygon(((c["points"] as? [[String: Any]]) ?? []).map { xy($0) }), center: .zero))
            default:
                cutouts.append(Cutout(shape: .rect(CGSize(width: num(c["width"]) ?? 1, height: num(c["height"]) ?? 1), rotation: num(c["rotation"]) ?? 0,
                                                   radius: CGFloat(num(c["corner_radius"]) ?? 0)), center: center))
            }
        }
        for f in byType["pcb_fabrication_note_path"] ?? [] {
            guard f["pcb_panel_id"] != nil else { continue }  // a part's own fabrication outline is not drawn
            let pts = ((f["route"] as? [[String: Any]]) ?? []).map { xy($0) }
            fabPaths.append(Polyline(points: pts, width: CGFloat(num(f["stroke_width"]) ?? 0.1), layer: layer(f["layer"]), componentId: str(f["pcb_component_id"])))
        }
        for t in byType["pcb_trace"] ?? [] {
            let route = (t["route"] as? [[String: Any]]) ?? []
            var prev: (CGPoint, Layer, CGFloat)?
            for r in route {
                guard str(r["route_type"]) == "wire" else { prev = nil; continue }
                let p = xy(r), l = layer(r["layer"]), w = CGFloat(num(r["width"]) ?? 0.15)
                if let (pp, pl, _) = prev, pl == l { traces.append(Segment(a: pp, b: p, width: w, layer: l, board: boardOf(t))) }
                prev = (p, l, w)
            }
        }
        for s in byType["pcb_silkscreen_path"] ?? [] {
            let pts = ((s["route"] as? [[String: Any]]) ?? []).map { xy($0) }
            silkPaths.append(Polyline(points: pts, width: CGFloat(num(s["stroke_width"]) ?? 0.1), layer: layer(s["layer"]), componentId: str(s["pcb_component_id"])))
        }
        for s in byType["pcb_silkscreen_line"] ?? [] {
            let a = CGPoint(x: num(s["x1"]) ?? 0, y: num(s["y1"]) ?? 0), b = CGPoint(x: num(s["x2"]) ?? 0, y: num(s["y2"]) ?? 0)
            silkPaths.append(Polyline(points: [a, b], width: CGFloat(num(s["stroke_width"]) ?? 0.1), layer: layer(s["layer"]), componentId: str(s["pcb_component_id"])))
        }
        for s in byType["pcb_silkscreen_text"] ?? [] {
            guard let t = str(s["text"]), !t.isEmpty else { continue }
            silkTexts.append(Text(text: t, at: pt(s["anchor_position"]) ?? .zero, size: CGFloat(num(s["font_size"]) ?? 0.8),
                                  rotation: num(s["ccw_rotation"]) ?? 0, layer: layer(s["layer"]), anchor: str(s["anchor_alignment"]) ?? "center"))
        }
        for c in byType["pcb_courtyard_rect"] ?? [] {
            courtyards.append(RectShape(center: pt(c["center"]) ?? .zero, size: CGSize(width: num(c["width"]) ?? 0, height: num(c["height"]) ?? 0),
                                        rotation: num(c["ccw_rotation"]) ?? 0, layer: layer(c["layer"]), componentId: str(c["pcb_component_id"])))
        }
        for p in byType["pcb_port"] ?? [] {
            if let id = str(p["pcb_port_id"]) { portPositions[id] = xy(p) }
        }
        for e in byType["pcb_trace_missing_error"] ?? [] {
            let ids = (e["pcb_port_ids"] as? [String]) ?? []
            let pts = ids.compactMap { portPositions[$0] }
            for i in 1..<max(1, pts.count) { ratsnest.append(Ratline(a: pts[i - 1], b: pts[i])) }
        }

        // Schematic
        let schCompIdToName: [String: String] = Dictionary((byType["schematic_component"] ?? []).compactMap { e in
            guard let id = str(e["schematic_component_id"]), let sid = str(e["source_component_id"]), let n = nameBySource[sid] ?? str(sources[sid]?["name"]) else { return nil }
            return (id, n)
        }, uniquingKeysWith: { a, _ in a })
        for p in byType["schematic_port"] ?? [] {
            schPorts.append(SchPort(at: pt(p["center"]) ?? .zero, label: str(p["display_pin_label"]), number: (p["pin_number"] as? NSNumber)?.intValue,
                                    side: str(p["side_of_component"]), lead: CGFloat(num(p["distance_from_component_edge"]) ?? 0.4),
                                    connected: (p["is_connected"] as? Bool) ?? true,
                                    componentId: str(p["schematic_component_id"]).flatMap { schCompIdToName[$0] }))
        }
        for t in byType["schematic_trace"] ?? [] {
            let role = str(t["subcircuit_connectivity_map_key"]).flatMap { roleByKey[$0] } ?? .signal
            for e in (t["edges"] as? [[String: Any]]) ?? [] {
                if let a = pt(e["from"]), let b = pt(e["to"]) { schWires.append(SchWire(a: a, b: b, role: role, crossing: (e["is_crossing"] as? Bool) ?? false)) }
            }
            for j in (t["junctions"] as? [[String: Any]]) ?? [] { schJunctions.append(SchJunction(at: xy(j), role: role)) }
        }
        for l in byType["schematic_net_label"] ?? [] {
            schLabels.append(SchLabel(text: str(l["text"]) ?? "", at: pt(l["anchor_position"]) ?? pt(l["center"]) ?? .zero, side: str(l["anchor_side"]) ?? "left",
                                      role: str(l["source_net_id"]).flatMap { roleByNet[$0] } ?? .signal, rail: str(l["symbol_name"])?.hasPrefix("rail") ?? false))
        }
        for t in byType["schematic_text"] ?? [] {
            guard let s = str(t["text"]), !s.isEmpty else { continue }
            schTexts.append(SchText(text: s, at: pt(t["position"]) ?? .zero, size: CGFloat(num(t["font_size"]) ?? 0.18), anchor: str(t["anchor"]) ?? "left",
                                   componentId: str(t["schematic_component_id"]).flatMap { schCompIdToName[$0] }))
        }
        // A pin with only a net label on it is reported as unconnected.
        for i in schPorts.indices where !schPorts[i].connected {
            let at = schPorts[i].at
            schPorts[i].connected = schLabels.contains { abs($0.at.x - at.x) < 0.01 && abs($0.at.y - at.y) < 0.01 }
        }

        let known: Set<String> = ["pcb_board", "pcb_component", "pcb_smtpad", "pcb_plated_hole", "pcb_via", "pcb_hole", "pcb_trace", "pcb_silkscreen_path",
                                  "pcb_silkscreen_line", "pcb_silkscreen_text", "pcb_courtyard_rect", "pcb_port", "pcb_group", "pcb_panel", "pcb_cutout", "pcb_fabrication_note_path", "schematic_component",
                                  "schematic_port", "schematic_trace", "schematic_net_label", "schematic_text", "source_component", "source_port",
                                  "source_trace", "source_net", "source_group", "cad_component"]
        for t in byType.keys where !known.contains(t) && !t.hasSuffix("_error") && !t.hasSuffix("_warning") { unknownTypes.insert(t) }
    }
}

extension CircuitModel {
    /// The panel's sheet in mm with its routed slots and holes cut out, for the 3D views; nil
    /// without a panel.
    var sheetPath: CGPath? {
        guard let panel else { return nil }
        let cuts = CGMutablePath()
        for c in cutouts {
            switch c.shape {
            case .circle(let r): cuts.addEllipse(in: CGRect(x: c.center.x - r, y: c.center.y - r, width: r * 2, height: r * 2))
            case .polygon(let pts) where pts.count > 2:
                cuts.addLines(between: pts)
                cuts.closeSubpath()
            case .rect(let size, let rotation, let radius):
                let r = max(0, min(radius, min(size.width, size.height) / 2 - 0.001))
                let box = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
                cuts.addRoundedRect(in: box, cornerWidth: r, cornerHeight: r,
                                    transform: CGAffineTransform(translationX: c.center.x, y: c.center.y).rotated(by: rotation * .pi / 180))
            default: break
            }
        }
        for h in holes {
            cuts.addEllipse(in: CGRect(x: h.center.x - h.diameter / 2, y: h.center.y - h.diameter / 2, width: h.diameter, height: h.diameter))
        }
        let sheet = CGPath(roundedRect: panel, cornerWidth: min(1, panel.width / 4), cornerHeight: min(1, panel.height / 4), transform: nil)
        return cuts.isEmpty ? sheet : sheet.subtracting(cuts.union(cuts))
    }
}

extension CircuitModel {
    /// The copper of one side of one board as a single outline in mm.
    struct Copper { var board: Int; var layer: Layer; var path: CGPath }

    /// Traces and vias for the 3D views, a side of a board at a time: the traces drawn with round
    /// ends and corners and merged into one outline, so bends have no notches, ends meet their vias
    /// and nothing overlaps (separate slabs per segment showed gaps at every corner and flickered
    /// where they crossed). Vias are rings on both sides with the hole left open.
    var copper: [Copper] {
        struct Key: Hashable { var board: Int; var layer: Layer }
        var lines: [Key: [CGFloat: CGMutablePath]] = [:]
        var order: [Key] = []
        var last: [Key: CGPoint] = [:]
        for s in traces {
            let key = Key(board: min(s.board, boards.count - 1), layer: s.layer)
            if lines[key] == nil { order.append(key) }
            let path = lines[key, default: [:]][s.width] ?? CGMutablePath()
            // A segment that starts where the last one ended carries on its line (a round join).
            if let end = last[key], abs(end.x - s.a.x) < 1e-6, abs(end.y - s.a.y) < 1e-6, !path.isEmpty, path.currentPoint == end { path.addLine(to: s.b) }
            else { path.move(to: s.a); path.addLine(to: s.b) }
            lines[key, default: [:]][s.width] = path
            last[key] = s.b
        }
        // A via belongs to the board whose trace ends on it, else to the first board it lies on.
        func board(of v: Via) -> Int {
            let near = max(v.outer / 2, 0.05)
            if let s = traces.first(where: { hypot($0.a.x - v.center.x, $0.a.y - v.center.y) < near || hypot($0.b.x - v.center.x, $0.b.y - v.center.y) < near }) { return min(s.board, boards.count - 1) }
            return boards.firstIndex { $0.rect.contains(v.center) } ?? 0
        }
        var rings: [Int: [Via]] = [:]
        for v in vias { rings[board(of: v), default: []].append(v) }
        for b in rings.keys.sorted() {
            for layer in [Layer.top, .bottom] where lines[Key(board: b, layer: layer)] == nil {
                order.append(Key(board: b, layer: layer))
                lines[Key(board: b, layer: layer)] = [:]
            }
        }
        return order.compactMap { key in
            let all = CGMutablePath()
            for (width, path) in lines[key] ?? [:] {
                all.addPath(path.copy(strokingWithWidth: max(width, 0.02), lineCap: .round, lineJoin: .round, miterLimit: 1))
            }
            var holes: CGMutablePath?
            for v in rings[key.board] ?? [] {
                all.addEllipse(in: CGRect(x: v.center.x - v.outer / 2, y: v.center.y - v.outer / 2, width: v.outer, height: v.outer))
                guard v.hole > 0, v.hole < v.outer else { continue }
                if holes == nil { holes = CGMutablePath() }
                holes?.addEllipse(in: CGRect(x: v.center.x - v.hole / 2, y: v.center.y - v.hole / 2, width: v.hole, height: v.hole))
            }
            guard !all.isEmpty else { return nil }
            var merged = all.normalized(using: .winding)
            if let holes { merged = merged.subtracting(holes.normalized(using: .winding)) }
            return merged.isEmpty ? nil : Copper(board: key.board, layer: key.layer, path: merged)
        }
    }
}

extension CircuitModel.PadShape {
    var isPolygon: Bool { if case .polygon = self { true } else { false } }
}
