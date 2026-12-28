import CryptoKit
import Foundation
import RealityKit
import simd

/// The real 3D models of parts for the 3D views: a part's `cadModel` OBJ, either a library part's
/// (downloaded once into Application Support/Traces/Models, shared with `PackageModels`) or a file in
/// the project (`models/J1.obj`, made by the agent's `make_model` / `generate_model`; read as the agent
/// sees it, so a model shows before its change is accepted). A model is known by a key: a board
/// keeps `source → key` for the models that are loaded (`DocumentModel.modelKeys`), and a part
/// whose model isn't loaded is drawn as a box.
final class PartModels: @unchecked Sendable {
    static let shared = PartModels()

    /// A model ready to draw: triangles a colour at a time, three vertices each with the face's
    /// normal (flat shading), in the model's own axes (mm, z up).
    struct Flat: Sendable {
        struct Group: Sendable { var color: SIMD3<Float>; var positions: [SIMD3<Float>]; var normals: [SIMD3<Float>] }
        var groups: [Group]
        /// Shiny grey and yellow parts are leads, shields and plated pins.
        static func metallic(_ c: SIMD3<Float>) -> Bool { c.x > 0.6 && c.y > 0.6 }
    }

    private let lock = NSLock()
    private var flats: [String: Flat] = [:]
    private var failed: Set<String> = []

    func flat(_ key: String) -> Flat? {
        lock.lock(); defer { lock.unlock() }
        return flats[key]
    }

    private func known(_ key: String) -> Bool { lock.lock(); defer { lock.unlock() }; return flats[key] != nil }
    private func hasFailed(_ key: String) -> Bool { lock.lock(); defer { lock.unlock() }; return failed.contains(key) }
    private func store(_ key: String, _ flat: Flat?) {
        lock.lock(); defer { lock.unlock() }
        if let flat { flats[key] = flat } else { failed.insert(key) }
    }

    /// Load the models these parts name; returns `source → key` for the ones that are ready.
    func load(_ sources: Set<String>, project: Project) async -> [String: String] {
        var out: [String: String] = [:]
        for source in sources {
            if let key = await load(source, project: project) { out[source] = key }
        }
        return out
    }

    private func load(_ source: String, project: Project) async -> String? {
        if let url = URL(string: source), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            let key = PackageModels.key(url)
            if known(key) { return key }
            if hasFailed(key) { return nil }
            let file = PackageModels.objURL(key)
            if !FileManager.default.fileExists(atPath: file.path) {
                var request = URLRequest(url: url)
                request.timeoutInterval = 20
                guard let (data, resp) = try? await URLSession.shared.data(for: request),
                      (resp as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else { return nil }   // asked again after the next compile
                try? data.write(to: file, options: .atomic)
            }
            let flat = await Task.detached(priority: .utility) { (try? String(contentsOf: file, encoding: .utf8)).flatMap(Self.flatten) }.value
            store(key, flat)
            return flat == nil ? nil : key
        }
        // A file of the project, as the agent's branch has it.
        guard let text = try? project.readFile(path: source, agentView: true), !text.isEmpty else { return nil }
        let key = "local-" + SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        if known(key) { return key }
        if hasFailed(key) { return nil }
        let flat = await Task.detached(priority: .utility) { Self.flatten(text) }.value
        store(key, flat)
        return flat == nil ? nil : key
    }

    private static func flatten(_ text: String) -> Flat? {
        let mesh = ObjMesh.parse(text)
        var groups: [Flat.Group] = []
        for g in mesh.groups where g.indices.count >= 3 {
            var group = Flat.Group(color: g.color, positions: [], normals: [])
            group.positions.reserveCapacity(g.indices.count)
            group.normals.reserveCapacity(g.indices.count)
            var i = 0
            while i + 2 < g.indices.count {
                defer { i += 3 }
                let ids = [Int(g.indices[i]), Int(g.indices[i + 1]), Int(g.indices[i + 2])]
                guard ids.allSatisfy({ $0 >= 0 && $0 < mesh.positions.count }) else { continue }
                let (a, b, c) = (mesh.positions[ids[0]], mesh.positions[ids[1]], mesh.positions[ids[2]])
                let n = simd_cross(b - a, c - a)
                let len = simd_length(n)
                guard len > 1e-12 else { continue }
                group.positions += [a, b, c]
                group.normals += [n / len, n / len, n / len]
            }
            if !group.positions.isEmpty { groups.append(group) }
        }
        return groups.isEmpty ? nil : Flat(groups: groups)
    }

    // MARK: Placing a model

    /// The model's axes in the 3D views' (x right, y up, z towards the viewer; the board's +y is −z).
    static func scene(_ v: SIMD3<Float>) -> SIMD3<Float> { [v.x, v.z, -v.y] }

    /// A part's turn (`cad_component.rotation`, degrees about the model's x, then y, then z axes as
    /// three.js applies them) in the 3D views' axes.
    static func orientation(_ r: SIMD3<Double>) -> simd_quatf {
        func q(_ degrees: Double, _ axis: SIMD3<Float>) -> simd_quatf { simd_quatf(angle: Float(degrees * .pi / 180), axis: axis) }
        return q(r.x, [1, 0, 0]) * q(r.y, [0, 0, -1]) * q(r.z, [0, 1, 0])
    }

    // MARK: RealityKit

    @MainActor private static var resources: [String: (mesh: MeshResource, materials: [any RealityKit.Material])] = [:]

    /// The model as an entity in mm, in the 3D view's axes, its origin at the entity's.
    @MainActor func entity(_ key: String) -> ModelEntity? {
        if Self.resources[key] == nil {
            guard let flat = flat(key) else { return nil }
            var descriptors: [MeshDescriptor] = []
            var materials: [any RealityKit.Material] = []
            for (i, g) in flat.groups.enumerated() {
                var d = MeshDescriptor(name: "c\(i)")
                d.positions = MeshBuffers.Positions(g.positions.map(Self.scene))
                d.normals = MeshBuffers.Normals(g.normals.map(Self.scene))
                d.primitives = .triangles(Array(0..<UInt32(g.positions.count)))
                d.materials = .allFaces(UInt32(i))
                descriptors.append(d)
                var m = PhysicallyBasedMaterial()
                m.baseColor = .init(tint: PlatformColor(red: CGFloat(g.color.x), green: CGFloat(g.color.y), blue: CGFloat(g.color.z), alpha: 1))
                m.roughness = .init(floatLiteral: Flat.metallic(g.color) ? 0.35 : 0.6)
                m.metallic = .init(floatLiteral: Flat.metallic(g.color) ? 0.6 : 0)
                m.faceCulling = .none   // models don't all wind their faces the same way
                materials.append(m)
            }
            guard let mesh = try? MeshResource.generate(from: descriptors) else { return nil }
            Self.resources[key] = (mesh, materials)
        }
        guard let r = Self.resources[key] else { return nil }
        return ModelEntity(mesh: r.mesh, materials: r.materials)
    }
}
