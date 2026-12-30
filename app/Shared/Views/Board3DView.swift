import RealityKit
import SwiftUI

/// 3D board: extruded board, pads and copper as thin slabs, and each part as its real model when it
/// has one that is loaded (`PartModels`), else a box of a likely height. Orbit with drag/pinch.
struct Board3DView: View {
    @Bindable var doc: DocumentModel

    /// Width over height of the view (it is stretched past the panels; the camera's field of view is
    /// fixed vertically), so a narrow view gets a smaller board.
    @State private var aspect: Float = 1

    var body: some View {
        RealityView { content in
            content.add(Self.posed(doc.circuit, models: doc.modelKeys, aspect: aspect))
        } update: { content in
            content.entities.removeAll()
            content.add(Self.posed(doc.circuit, models: doc.modelKeys, aspect: aspect))
        }
        .realityViewCameraControls(.orbit)
        .onGeometryChange(for: Float.self) { g in Float(g.size.width / max(g.size.height, 1)) } action: { aspect = $0 }
        .background(Palette.threeD.canvas)
        .accessibilityLabel("3D board view")
    }

    /// The board turned to a three-quarter view (the camera starts square-on from the front, which
    /// would show only its edge); orbiting starts from there.
    @MainActor
    static func posed(_ m: CircuitModel, models: [String: String] = [:], aspect: Float = 1) -> Entity {
        let e = makeBoard(m, models: models)
        // Scale the board so its long side is a fixed share of the frame, whatever its size in mm.
        let all = m.pcbBounds
        let long = Float(max(all.width, all.height)) * 0.01
        // Several boards are looked at around their shared middle, not the first board's.
        if m.boards.count > 1 {
            let h = m.stackHeight
            e.position = [-Float(all.midX) * 0.01, -Float(h.lowerBound + h.upperBound) / 2 * 0.01, Float(all.midY) * 0.01]
        }
        let target: Float = 0.95 * min(max(aspect, 0.6), 1.3)
        let scaled = Entity()
        scaled.addChild(e)
        if long > 0 { scaled.scale = .init(repeating: target / long) }
        let yaw = simd_quatf(angle: -.pi / 9, axis: [0, 1, 0])
        let tilt = simd_quatf(angle: .pi / 4, axis: [1, 0, 0])
        let holder = Entity()
        holder.addChild(scaled)
        holder.orientation = tilt * yaw
        return holder
    }

    @MainActor
    static func makeBoard(_ m: CircuitModel, models: [String: String] = [:]) -> Entity {
        let root = Entity()
        let s: Float = 0.01  // 1 mm → 1 cm so the default camera frames it
        func mat(_ hex: UInt32, rough: Float = 0.6, metal: Bool = false) -> SimpleMaterial {
            let key = "\(hex)-\(rough)-\(metal)"
            if let m = materials[key] { return m }
            var mm = SimpleMaterial()
            mm.color = .init(tint: platformColor(hex))
            mm.roughness = .float(rough)
            mm.metallic = .float(metal ? 0.8 : 0)
            materials[key] = mm
            return mm
        }
        // Pads and copper are plain boxes: one shared unit cube, scaled per slab (generating a mesh
        // for each of hundreds of slabs held up the main thread after every compile).
        let cube = unitCube
        for b in m.boards {
            let board = ModelEntity(mesh: .generateBox(width: Float(b.size.width) * s, height: Float(b.thickness) * s, depth: Float(b.size.height) * s, cornerRadius: 0.4 * s),
                                    materials: [mat(b.isMounted ? 0x36493F : 0x2B3A33, rough: 0.8)])
            board.position = [Float(b.center.x) * s, Float(b.lift) * s, -Float(b.center.y) * s]
            root.addChild(board)
        }
        // A panel: the sheet the boards are cut from, with its slots and mouse bites, a little
        // thinner and darker than the boards lying in it.
        if let mesh = sheetMesh(m, scale: s) {
            let sheet = ModelEntity(mesh: mesh, materials: [mat(0x1F2A25, rough: 0.85)])
            sheet.orientation = simd_quatf(angle: -.pi / 2, axis: [1, 0, 0])  // drawn in x/y, laid flat: +y of the board is −z
            root.addChild(sheet)
            sheet.position.y -= sheet.visualBounds(relativeTo: root).center.y
        }
        /// Height of the middle of a slab `h` mm thick on that side of a board.
        func y(_ board: Int, _ layer: CircuitModel.Layer, _ h: Double) -> Float { Float(m.boards[min(board, m.boards.count - 1)].surface(layer, height: h)) * s }
        for p in m.pads {
            guard case .rect(let size, _, _) = p.shape else { continue }
            let e = ModelEntity(mesh: cube, materials: [mat(0xE5C07B, rough: 0.3, metal: true)])
            e.scale = [Float(size.width) * s, 0.04 * s, Float(size.height) * s]
            e.position = [Float(p.center.x) * s, y(p.board, p.layer, 0.04), -Float(p.center.y) * s]
            root.addChild(e)
        }
        // Traces and vias: one mesh a side of each board (round ends and corners, nothing overlapping).
        for (c, mesh) in copperMeshes(m, scale: s) {
            let e = ModelEntity(mesh: mesh, materials: [mat(c.layer == .top ? 0xD08770 : 0x81A1C1, rough: 0.4, metal: true)])
            e.orientation = simd_quatf(angle: -.pi / 2, axis: [1, 0, 0])  // drawn in x/y, laid flat: +y of the board is −z
            root.addChild(e)
            e.position.y += y(c.board, c.layer, 0.036) - e.visualBounds(relativeTo: root).center.y
        }
        for c in m.components {
            // The part's real model, when it has one and it is loaded.
            if let place = c.model, let key = models[place.source], let model = PartModels.shared.entity(key) {
                let board = m.boards[min(c.board, m.boards.count - 1)]
                let holder = Entity()
                model.position = -PartModels.scene(SIMD3<Float>(place.origin))
                holder.addChild(model)
                holder.scale = .init(repeating: s)
                holder.orientation = PartModels.orientation(place.rotation)
                holder.position = [Float(place.position.x) * s, Float(board.lift + place.position.z) * s, -Float(place.position.y) * s]
                root.addChild(holder)
                continue
            }
            let h = Float(c.height3D)
            let w = Float(c.ftype == "simple_chip" ? max(c.size.width * 0.42, c.size.width - 1.4) : c.size.width * 0.55)
            let d = Float(c.ftype == "simple_chip" ? max(c.size.height * 0.42, c.size.height - 1.4) : c.size.height * 0.55)
            let color: UInt32 = c.ftype == "simple_led" ? (c.value?.contains("blue") == true ? 0x81A1C1 : 0xA3BE8C) : c.ftype == "simple_chip" ? 0x2E3440 : 0xD8C9A8
            let e = ModelEntity(mesh: .generateBox(width: w * s, height: h * s, depth: d * s, cornerRadius: 0.1 * s), materials: [mat(color, rough: 0.5)])
            e.position = [Float(c.center.x) * s, y(c.board, c.layer, Double(h)), -Float(c.center.y) * s]
            root.addChild(e)
        }
        return root
    }

    /// The panel's sheet as a mesh, kept until the circuit changes (the view rebuilds on every update).
    @MainActor private static var sheet: (revision: UUID?, mesh: MeshResource?) = (nil, nil)
    @MainActor private static func sheetMesh(_ m: CircuitModel, scale s: Float) -> MeshResource? {
        if m.revision != nil, sheet.revision == m.revision { return sheet.mesh }
        var mesh: MeshResource?
        if let path = m.sheetPath {
            var options = MeshResource.ShapeExtrusionOptions()
            options.extrusionMethod = .linear(depth: Float(m.boardThickness - 0.06) * s)
            var scale = CGAffineTransform(scaleX: CGFloat(s), y: CGFloat(s))
            if let scaled = path.copy(using: &scale) { mesh = try? MeshResource(extruding: Path(scaled), extrusionOptions: options) }
        }
        sheet = (m.revision, mesh)
        return mesh
    }

    /// The copper of each side as a mesh, kept until the circuit changes.
    @MainActor private static var copper: (revision: UUID?, meshes: [(CircuitModel.Copper, MeshResource)]) = (nil, [])
    @MainActor private static func copperMeshes(_ m: CircuitModel, scale s: Float) -> [(CircuitModel.Copper, MeshResource)] {
        if m.revision != nil, copper.revision == m.revision { return copper.meshes }
        var options = MeshResource.ShapeExtrusionOptions()
        options.extrusionMethod = .linear(depth: 0.035 * s)
        var scale = CGAffineTransform(scaleX: CGFloat(s), y: CGFloat(s))
        let meshes = m.copper.compactMap { c -> (CircuitModel.Copper, MeshResource)? in
            guard let scaled = c.path.copy(using: &scale), let mesh = try? MeshResource(extruding: Path(scaled), extrusionOptions: options) else { return nil }
            return (c, mesh)
        }
        copper = (m.revision, meshes)
        return meshes
    }

    @MainActor private static let unitCube = MeshResource.generateBox(size: 1)
    @MainActor private static var materials: [String: SimpleMaterial] = [:]

    static func platformColor(_ hex: UInt32) -> PlatformColor { PlatformColor(hex: hex) }
}

#if os(macOS)
typealias PlatformColor = NSColor
typealias PlatformBezierPath = NSBezierPath
#else
typealias PlatformColor = UIColor
typealias PlatformBezierPath = UIBezierPath
#endif
