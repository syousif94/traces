import CryptoKit
import Foundation
import SceneKit
import SwiftUI

/// 3D pictures of boards for the start page, rendered offscreen (SceneKit) from the compiled
/// circuit. Kept in Application Support/Thumbnails, keyed by the project folder's path, and held in
/// memory by `ThumbnailCache` for the start page.
///
/// A picture is drawn: as soon as a board is created or a folder is opened (`generate`, which
/// compiles in the background and outlives the start page); after compiles in the studio
/// (`DocumentModel`, flushed when the board is closed); and by `refresh` for any board whose
/// sources are newer than its picture (changed outside the app) or that has none yet.
@MainActor
enum Thumbnails {
    static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Traces/Thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    /// A board's stable name: boards in the app's Documents are keyed by their path inside it (the
    /// container's own path changes when the app is reinstalled or updated).
    nonisolated static func key(for project: URL) -> String {
        var key = project.standardizedFileURL.path
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.standardizedFileURL.path,
           key.hasPrefix(docs + "/") { key = "docs:" + key.dropFirst(docs.count + 1) }
        let h = SHA256.hash(data: Data(key.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
        return "\(project.lastPathComponent)-\(h)"
    }

    static func url(for project: URL) -> URL {
        dir.appendingPathComponent(key(for: project) + ".png")
    }

    /// The board's last compiled circuit, so the studio can draw it the moment the board opens
    /// (the compile then replaces it).
    static func circuitURL(for project: URL) -> URL {
        dir.appendingPathComponent(key(for: project) + ".json")
    }

    static func saveCircuit(_ data: Data, for project: URL) {
        guard !data.isEmpty else { return }
        let u = circuitURL(for: project)
        Task.detached(priority: .utility) { try? data.write(to: u, options: .atomic) }
    }

    /// Drop a deleted board's picture and saved circuit.
    static func remove(for project: URL) {
        try? FileManager.default.removeItem(at: url(for: project))
        try? FileManager.default.removeItem(at: circuitURL(for: project))
    }

    static func exists(for project: URL) -> Bool { FileManager.default.fileExists(atPath: url(for: project).path) }

    static func image(for project: URL) -> Image? { ThumbnailCache.shared.image(for: project) }

    fileprivate static func loadImage(for project: URL) -> Image? {
        #if os(macOS)
        NSImage(contentsOf: url(for: project)).map { Image(nsImage: $0) }
        #else
        UIImage(contentsOfFile: url(for: project).path).map { Image(uiImage: $0) }
        #endif
    }

    /// Boards open in the studio: it draws their pictures after its own compiles, so `refresh`
    /// leaves them alone instead of queueing a second compile in front of the studio's.
    static var openProjects: Set<String> = []
    private static var saveGeneration: [String: Int] = [:]

    /// Builds and renders the picture off the main thread; a newer save for the same board wins.
    static func save(_ model: CircuitModel, for project: URL, models: [String: String] = [:]) {
        guard !model.isEmpty, model.boardSize.width > 0 else { return }
        let key = project.standardizedFileURL.path
        let gen = (saveGeneration[key] ?? 0) + 1
        saveGeneration[key] = gen
        let dest = url(for: project)
        Task {
            let png = await Task.detached(priority: .utility) { render(model, models: models) }.value
            guard let png, saveGeneration[key] == gen else { return }
            await Task.detached(priority: .utility) { try? png.write(to: dest, options: .atomic) }.value
            guard saveGeneration[key] == gen else { return }
            ThumbnailCache.shared.invalidate(project)
        }
    }

    /// Where a 3D picture is taken from: the start page's three-quarter view from the front right,
    /// the same from behind, or the underside.
    enum View3D: Sendable { case front, back, bottom }

    /// A 3D picture of the board as a PNG: the start page's (clear behind the board), and the
    /// agent's `render_snapshot` of a "3d" view (larger, on the 3D view's canvas colour).
    nonisolated static func render(_ model: CircuitModel, models: [String: String], view: View3D = .front,
                                   size: CGSize = CGSize(width: 480, height: 360), background: PlatformColor? = nil) -> Data? {
        let (scene, camera) = scene(for: model, models: models, view: view)
        if let background { scene.background.contents = background }
        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = scene
        renderer.pointOfView = camera
        renderer.autoenablesDefaultLighting = false
        let img = renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
        #if os(macOS)
        guard let tiff = img.tiffRepresentation else { return nil }
        return NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        #else
        return img.pngData()
        #endif
    }

    private nonisolated static func bezier(_ path: CGPath, flatness: CGFloat) -> PlatformBezierPath {
        let b = PlatformBezierPath(cgPath: path)
        b.flatness = flatness
        return b
    }

    /// Board, copper, pads and component bodies in mm, board centre at the origin, +y up the board.
    nonisolated static func scene(for m: CircuitModel, models: [String: String] = [:], view: View3D = .front) -> (SCNScene, SCNNode) {
        let scene = SCNScene()
        scene.background.contents = PlatformColor.clear
        let root = SCNNode()
        scene.rootNode.addChildNode(root)
        func material(_ hex: UInt32, metal: Bool = false) -> SCNMaterial {
            let mat = SCNMaterial()
            mat.lightingModel = .physicallyBased
            mat.diffuse.contents = PlatformColor(hex: hex)
            mat.roughness.contents = metal ? 0.35 : 0.7
            mat.metalness.contents = metal ? 0.7 : 0
            return mat
        }
        func box(_ w: CGFloat, _ h: CGFloat, _ d: CGFloat, _ mat: SCNMaterial, at p: SCNVector3, chamfer: CGFloat = 0) -> SCNNode {
            let b = SCNBox(width: w, height: h, length: d, chamferRadius: chamfer)
            b.materials = [mat]
            let n = SCNNode(geometry: b)
            n.position = p
            return n
        }
        let all = m.pcbBounds
        let c = CGPoint(x: all.midX, y: all.midY)
        let mid = CGFloat(m.stackHeight.lowerBound + m.stackHeight.upperBound) / 2
        func at(_ p: CGPoint, _ y: CGFloat) -> SCNVector3 { vec(p.x - c.x, y - mid, -(p.y - c.y)) }
        /// Height of the middle of a slab `h` mm thick on that side of a board.
        func y(_ board: Int, _ layer: CircuitModel.Layer, _ h: CGFloat) -> CGFloat { CGFloat(m.boards[min(board, m.boards.count - 1)].surface(layer, height: Double(h))) }
        for b in m.boards {
            root.addChildNode(box(b.size.width, CGFloat(b.thickness), b.size.height, material(b.isMounted ? 0x36493F : 0x2B3A33), at: at(b.center, CGFloat(b.lift)), chamfer: 0.4))
        }
        // A panel's sheet with its slots, under the boards.
        if let path = m.sheetPath {
            let outline = bezier(path, flatness: 0.05)
            let shape = SCNShape(path: outline, extrusionDepth: CGFloat(m.boardThickness) - 0.06)
            shape.materials = [material(0x1F2A25)]
            let node = SCNNode(geometry: shape)
            node.eulerAngles = vec(-.pi / 2, 0, 0)
            node.position = vec(-c.x, -mid, c.y)
            root.addChildNode(node)
        }
        let copper = material(0xD08770, metal: true), copperB = material(0x81A1C1, metal: true), padMat = material(0xE5C07B, metal: true)
        // Traces and vias: one shape a side of each board (round ends and corners, nothing overlapping).
        for copperSide in m.copper {
            let shape = SCNShape(path: bezier(copperSide.path, flatness: 0.01), extrusionDepth: 0.035)
            shape.materials = [copperSide.layer == .top ? copper : copperB]
            let node = SCNNode(geometry: shape)
            node.eulerAngles = vec(-.pi / 2, 0, 0)
            node.position = vec(-c.x, y(copperSide.board, copperSide.layer, 0.04) - mid, c.y)
            root.addChildNode(node)
        }
        for p in m.pads {
            let size: CGSize
            switch p.shape {
            case .rect(let s, _, _), .pill(let s, _): size = s
            case .circle(let r): size = CGSize(width: r * 2, height: r * 2)
            case .polygon: continue
            }
            root.addChildNode(box(size.width, 0.04, size.height, padMat, at: at(p.center, y(p.board, p.layer, 0.05))))
        }
        var geometries: [String: SCNGeometry] = [:]
        for comp in m.components {
            // The part's real model, when it has one and it is loaded.
            if let place = comp.model, let key = models[place.source], let geo = geometries[key] ?? PartModels.shared.flat(key).map(geometry) {
                geometries[key] = geo
                let board = m.boards[min(comp.board, m.boards.count - 1)]
                let node = SCNNode(geometry: geo)
                node.simdOrientation = simd_quatf(angle: -.pi / 2, axis: [1, 0, 0])   // the model's z up → the scene's y up
                node.simdPosition = -PartModels.scene(SIMD3<Float>(place.origin))
                let holder = SCNNode()
                holder.addChildNode(node)
                holder.simdOrientation = PartModels.orientation(place.rotation)
                holder.position = at(CGPoint(x: place.position.x, y: place.position.y), CGFloat(board.lift + place.position.z))
                root.addChildNode(holder)
                continue
            }
            let h = CGFloat(comp.height3D)
            let chip = comp.ftype == "simple_chip"
            let w = chip ? max(comp.size.width * 0.42, comp.size.width - 1.4) : comp.size.width * 0.55
            let d = chip ? max(comp.size.height * 0.42, comp.size.height - 1.4) : comp.size.height * 0.55
            let color: UInt32 = comp.ftype == "simple_led" ? (comp.value?.contains("blue") == true ? 0x81A1C1 : 0xA3BE8C) : chip ? 0x2E3440 : 0xD8C9A8
            let n = box(max(w, 0.3), max(h, 0.2), max(d, 0.3), material(color), at: at(comp.center, y(comp.board, comp.layer, h)), chamfer: 0.1)
            n.eulerAngles = vec(0, CGFloat(comp.rotation * .pi / 180), 0)
            root.addChildNode(n)
        }

        // Three-quarter view from the front right, framing the board (or from behind, or of the underside).
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.fieldOfView = 30
        let span = max(all.width, all.height * 1.2, 10)
        let dist = span / 2 / tan(15 * .pi / 180) * 0.9
        camera.camera?.zNear = Double(dist) * 0.05
        camera.camera?.zFar = Double(dist) * 4
        switch view {
        case .front: camera.position = vec(dist * 0.42, dist * 0.68, dist * 0.6)
        case .back: camera.position = vec(-dist * 0.42, dist * 0.68, -dist * 0.6)
        case .bottom: camera.position = vec(dist * 0.42, -dist * 0.68, dist * 0.6)
        }
        camera.look(at: vec(0, 0, 0))
        scene.rootNode.addChildNode(camera)
        let light = SCNNode()
        light.light = SCNLight()
        light.light?.type = .directional
        light.light?.intensity = 1100
        light.eulerAngles = vec(-0.9, 0.5, 0)
        camera.addChildNode(light)
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 450
        scene.rootNode.addChildNode(ambient)
        return (scene, camera)
    }

    /// A part's model as SceneKit geometry, in the model's own axes.
    private nonisolated static func geometry(_ flat: PartModels.Flat) -> SCNGeometry {
        let positions = flat.groups.flatMap(\.positions), normals = flat.groups.flatMap(\.normals)
        var elements: [SCNGeometryElement] = [], materials: [SCNMaterial] = []
        var start: Int32 = 0
        for g in flat.groups {
            let n = Int32(g.positions.count)
            elements.append(SCNGeometryElement(indices: Array(start..<(start + n)), primitiveType: .triangles))
            start += n
            let mat = SCNMaterial()
            mat.lightingModel = .physicallyBased
            mat.diffuse.contents = PlatformColor(red: CGFloat(g.color.x), green: CGFloat(g.color.y), blue: CGFloat(g.color.z), alpha: 1)
            mat.roughness.contents = PartModels.Flat.metallic(g.color) ? 0.35 : 0.6
            mat.metalness.contents = PartModels.Flat.metallic(g.color) ? 0.6 : 0
            mat.isDoubleSided = true
            materials.append(mat)
        }
        let geo = SCNGeometry(sources: [SCNGeometrySource(vertices: positions.map { SCNVector3($0.x, $0.y, $0.z) }),
                                        SCNGeometrySource(normals: normals.map { SCNVector3($0.x, $0.y, $0.z) })], elements: elements)
        geo.materials = materials
        return geo
    }

    private nonisolated static func vec(_ x: CGFloat, _ y: CGFloat, _ z: CGFloat) -> SCNVector3 {
        #if os(macOS)
        SCNVector3(x, y, z)
        #else
        SCNVector3(Float(x), Float(y), Float(z))
        #endif
    }

    /// Boards being drawn in the background now, and the source dates already tried for boards
    /// that compile to nothing (so they aren't recompiled on every visit to the start page).
    private static var inFlight: Set<String> = []
    private static var triedEmpty: [String: Date] = [:]

    /// Draw a new or newly opened board's picture now, in the background. Not tied to any view, so
    /// it finishes even when the board is opened straight away.
    static func generate(for project: URL) {
        Task { await refresh([project]) }
    }

    /// Compile and draw, one at a time once the engine is up, every board with no picture or one
    /// older than its sources.
    static func refresh(_ projects: [URL]) async {
        await EngineBridge.shared.waitUntilReady()
        for u in projects {
            guard !Task.isCancelled else { return }
            let key = u.standardizedFileURL.path
            guard !inFlight.contains(key), !openProjects.contains(key) else { continue }
            let pic = url(for: u)
            // A board whose files are still in iCloud is drawn once they are here: opening it now
            // would wait for each file to come down.
            let (here, newest) = await Task.detached { CloudSync.isHere(u) ? (true, sourcesModified(u)) : (false, nil) }.value
            guard here else { continue }
            if let picDate = modified(pic), newest.map({ $0 <= picDate }) ?? true { continue }
            if let newest, let tried = triedEmpty[key], tried >= newest { continue }
            inFlight.insert(key)
            defer { inFlight.remove(key) }
            // Folders opened from elsewhere (Files providers on iOS) need their security scope.
            let scoped = u.startAccessingSecurityScopedResource()
            defer { if scoped { u.stopAccessingSecurityScopedResource() } }
            guard let project = try? Project.open(path: u.path),
                  let r = try? await EngineBridge.shared.compile(filesJSON: project.fileMapJson(agentView: false), entry: project.entryPath(), autoroute: true)
            else { continue }
            let data = r.circuitJSON
            let model = await Task.detached { CircuitModel.decode(data) }.value
            save(model, for: u, models: await PartModels.shared.load(Set(model.components.compactMap { $0.model?.source }), project: project))
            if !model.isEmpty { saveCircuit(data, for: u) }
            if !exists(for: u) || modified(pic).map({ $0 < (newest ?? .distantPast) }) == true { triedEmpty[key] = newest ?? Date() }
        }
    }

    private nonisolated static func modified(_ u: URL) -> Date? {
        (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// The newest change to a board's own files (hidden files, git and node_modules skipped).
    nonisolated static func sourcesModified(_ project: URL) -> Date? {
        guard let e = FileManager.default.enumerator(at: project, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
                                                     options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return nil }
        var newest: Date?
        for case let f as URL in e {
            let v = try? f.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
            if v?.isDirectory == true {
                if ["node_modules", "dist", "build"].contains(f.lastPathComponent) { e.skipDescendants() }
                continue
            }
            if let d = v?.contentModificationDate, d > (newest ?? .distantPast) { newest = d }
        }
        return newest
    }
}

/// The start page's pictures, kept in memory so cards don't re-read PNGs on every redraw.
/// Reading `version` (through `image(for:)`) redraws a card when any picture is redrawn.
@MainActor @Observable
final class ThumbnailCache {
    static let shared = ThumbnailCache()
    private(set) var version = 0
    @ObservationIgnored private var images: [String: Image] = [:]
    @ObservationIgnored private var missing: Set<String> = []

    func image(for project: URL) -> Image? {
        _ = version
        let key = project.standardizedFileURL.path
        if let img = images[key] { return img }
        if missing.contains(key) { return nil }
        guard let img = Thumbnails.loadImage(for: project) else { missing.insert(key); return nil }
        images[key] = img
        return img
    }

    func invalidate(_ project: URL) {
        let key = project.standardizedFileURL.path
        images[key] = nil
        missing.remove(key)
        version += 1
    }
}
