import CryptoKit
import Foundation
import Observation
import SceneKit
import SwiftUI

/// 3D packages of library parts (the OBJ from the part's `cadModel`, EasyEDA's models on
/// tscircuit's CDN), downloaded once into Application Support/Traces/Models and drawn as small
/// pictures for the parts list. A part shows its picture once its model has been downloaded.
@MainActor @Observable
final class PackageModels {
    static let shared = PackageModels()

    private(set) var images: [String: Image] = [:]
    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private var failed: Set<String> = []

    nonisolated static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Traces/Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    /// One key per model, whatever cache-busting query the URL carries.
    nonisolated static func key(_ url: URL) -> String {
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let kept = c?.queryItems?.filter { $0.name == "uuid" }
        c?.queryItems = kept
        let s = c?.string ?? url.absoluteString
        return SHA256.hash(data: Data(s.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func objURL(_ key: String) -> URL { dir.appendingPathComponent("\(key).obj") }
    nonisolated static func pictureURL(_ key: String) -> URL { dir.appendingPathComponent("\(key).png") }

    /// The package's picture, if its model has been downloaded (loads it from disk the first time).
    func image(for url: URL) -> Image? {
        let k = Self.key(url)
        if let i = images[k] { return i }
        guard FileManager.default.fileExists(atPath: Self.pictureURL(k).path), let i = Self.load(Self.pictureURL(k)) else { return nil }
        images[k] = i
        return i
    }

    /// Download the models of these parts that aren't here yet, and draw them.
    func fetch(_ urls: [URL]) {
        for url in Set(urls) {
            let k = Self.key(url)
            guard images[k] == nil, !inFlight.contains(k), !failed.contains(k) else { continue }
            if FileManager.default.fileExists(atPath: Self.pictureURL(k).path) { _ = image(for: url); continue }
            inFlight.insert(k)
            Task {
                defer { inFlight.remove(k) }
                do {
                    let obj = Self.objURL(k)
                    if !FileManager.default.fileExists(atPath: obj.path) {
                        let (data, resp) = try await URLSession.shared.data(from: url)
                        guard (resp as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else { throw URLError(.badServerResponse) }
                        try data.write(to: obj, options: .atomic)
                    }
                    let text = try String(contentsOf: obj, encoding: .utf8)
                    let mesh = await Task.detached(priority: .utility) { ObjMesh.parse(text) }.value
                    guard let png = Self.render(mesh) else { throw URLError(.cannotDecodeContentData) }
                    try png.write(to: Self.pictureURL(k), options: .atomic)
                    if let i = Self.load(Self.pictureURL(k)) { images[k] = i }
                } catch {
                    failed.insert(k)
                }
            }
        }
    }

    private static func load(_ url: URL) -> Image? {
        #if os(macOS)
        NSImage(contentsOf: url).map { Image(nsImage: $0) }
        #else
        UIImage(contentsOfFile: url.path).map { Image(uiImage: $0) }
        #endif
    }

    /// A three-quarter view of the package on a transparent background.
    private static func render(_ mesh: ObjMesh) -> Data? {
        guard !mesh.positions.isEmpty else { return nil }
        let scene = SCNScene()
        scene.background.contents = PlatformColor.clear
        let source = SCNGeometrySource(vertices: mesh.positions.map { SCNVector3($0.x, $0.y, $0.z) })
        var elements: [SCNGeometryElement] = []
        var materials: [SCNMaterial] = []
        for g in mesh.groups where !g.indices.isEmpty {
            elements.append(SCNGeometryElement(indices: g.indices, primitiveType: .triangles))
            let m = SCNMaterial()
            m.lightingModel = .physicallyBased
            m.diffuse.contents = PlatformColor(red: CGFloat(g.color.x), green: CGFloat(g.color.y), blue: CGFloat(g.color.z), alpha: 1)
            m.roughness.contents = 0.55
            m.metalness.contents = g.color.x > 0.6 && g.color.y > 0.6 ? 0.5 : 0.05
            m.isDoubleSided = true
            materials.append(m)
        }
        let geo = SCNGeometry(sources: [source], elements: elements)
        geo.materials = materials
        // Models are z-up in mm; flat normals come from SceneKit's per-face shading.
        let node = SCNNode(geometry: geo)
        let (lo, hi) = node.boundingBox
        let centre = SCNVector3((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, (lo.z + hi.z) / 2)
        node.pivot = SCNMatrix4MakeTranslation(centre.x, centre.y, centre.z)
        let holder = SCNNode()
        holder.addChildNode(node)
        holder.eulerAngles = SCNVector3(-Float.pi / 2 + 0.75, 0, -0.6)
        scene.rootNode.addChildNode(holder)

        let size = max(hi.x - lo.x, hi.y - lo.y, hi.z - lo.z)
        let camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.usesOrthographicProjection = true
        camera.camera?.orthographicScale = Double(size) * 0.62
        camera.camera?.zFar = Double(size) * 20
        camera.position = SCNVector3(0, 0, CGFloat(size) * 4)
        scene.rootNode.addChildNode(camera)

        let key = SCNNode(); key.light = SCNLight(); key.light?.type = .directional; key.light?.intensity = 900
        key.eulerAngles = SCNVector3(-0.8, 0.5, 0)
        scene.rootNode.addChildNode(key)
        let fill = SCNNode(); fill.light = SCNLight(); fill.light?.type = .ambient; fill.light?.intensity = 450
        scene.rootNode.addChildNode(fill)

        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = scene
        renderer.pointOfView = camera
        let img = renderer.snapshot(atTime: 0, with: CGSize(width: 160, height: 160), antialiasingMode: .multisampling4X)
        #if os(macOS)
        guard let tiff = img.tiffRepresentation else { return nil }
        return NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        #else
        return img.pngData()
        #endif
    }
}

/// EasyEDA's OBJ: plain `v` / `f` lines with its materials inline (`newmtl … Kd … endmtl`) rather
/// than in an .mtl file, so ModelIO can't read it.
struct ObjMesh: Sendable {
    struct Group: Sendable { var color: SIMD3<Float>; var indices: [Int32] }
    var positions: [SIMD3<Float>] = []
    var groups: [Group] = []

    static func parse(_ text: String) -> ObjMesh {
        var mesh = ObjMesh()
        var colors: [String: SIMD3<Float>] = [:]
        var current: String?
        var pendingMtl: String?
        var groupIndex: [String: Int] = [:]
        func group(_ name: String?) -> Int {
            let n = name ?? ""
            if let i = groupIndex[n] { return i }
            mesh.groups.append(Group(color: colors[n] ?? SIMD3(0.55, 0.55, 0.58), indices: []))
            groupIndex[n] = mesh.groups.count - 1
            return mesh.groups.count - 1
        }
        for raw in text.split(whereSeparator: \.isNewline) {
            let parts = raw.split(separator: " ", omittingEmptySubsequences: true)
            guard let head = parts.first else { continue }
            switch head {
            case "v" where parts.count >= 4:
                mesh.positions.append(SIMD3(Float(parts[1]) ?? 0, Float(parts[2]) ?? 0, Float(parts[3]) ?? 0))
            case "newmtl": pendingMtl = parts.count > 1 ? String(parts[1]) : nil
            case "Kd" where parts.count >= 4:
                if let m = pendingMtl { colors[m] = SIMD3(Float(parts[1]) ?? 0.5, Float(parts[2]) ?? 0.5, Float(parts[3]) ?? 0.5) }
            case "endmtl": pendingMtl = nil
            case "usemtl": current = parts.count > 1 ? String(parts[1]) : nil
            case "f" where parts.count >= 4:
                let idx = parts.dropFirst().compactMap { p -> Int32? in
                    guard let i = Int(p.split(separator: "/").first ?? "") else { return nil }
                    return Int32(i > 0 ? i - 1 : mesh.positions.count + i)
                }
                guard idx.count >= 3 else { continue }
                let g = group(current)
                for k in 1..<(idx.count - 1) { mesh.groups[g].indices += [idx[0], idx[k], idx[k + 1]] }
            default: continue
            }
        }
        // Colours defined after a group was opened.
        for (n, i) in groupIndex { if let c = colors[n] { mesh.groups[i].color = c } }
        return mesh
    }
}
