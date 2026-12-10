import Foundation

/// What the Place tool drops on the board next: a tscircuit element with its attributes, and
/// optionally a component module (a real part imported from JLCPCB/EasyEDA) the board imports.
struct PartToPlace: Sendable, Hashable {
    /// Short name for the tool and banners ("10k 0402", "ESP32-S3FN8").
    var label: String
    /// Reference designator prefix (R, C, D, U…).
    var prefix: String
    /// JSX tag: a built-in element (`resistor`) or an imported component (`ESP32_S3FN8`).
    var tag: String
    /// Attributes besides name and position.
    var attributes: String = ""
    /// The module to import the tag from (`imports/ESP32_S3FN8.tsx`), if any.
    var module: String?

    func jsx(name: String, x: Double, y: Double) -> String {
        let attrs = attributes.isEmpty ? "" : attributes + " "
        return "<\(tag) name=\"\(name)\" \(attrs)pcbX={\(fmt(x))} pcbY={\(fmt(y))} />"
    }

    static func generic(_ p: PlaceablePart) -> PartToPlace {
        switch p {
        case .resistor: PartToPlace(label: "Resistor", prefix: "R", tag: "resistor", attributes: "resistance=\"10k\" footprint=\"0402\"")
        case .capacitor: PartToPlace(label: "Capacitor", prefix: "C", tag: "capacitor", attributes: "capacitance=\"100nF\" footprint=\"0402\"")
        case .led: PartToPlace(label: "LED", prefix: "D", tag: "led", attributes: "color=\"red\" footprint=\"0603\"")
        case .chip: PartToPlace(label: "Chip", prefix: "U", tag: "chip", attributes: "footprint=\"soic8\"")
        }
    }

    /// Reference prefix for a tscircuit element kind.
    static func prefix(forElement e: String) -> String {
        switch e {
        case "resistor": "R"
        case "capacitor": "C"
        case "led", "diode": "D"
        case "inductor": "L"
        case "crystal", "resonator": "Y"
        case "connector", "pinheader", "jumper": "J"
        case "pushbutton", "switch": "SW"
        case "fuse": "F"
        case "transistor", "mosfet": "Q"
        default: "U"
        }
    }
}

/// Real parts: JLCPCB/LCSC through jlcsearch (tscircuit's public JLC index) with footprints from
/// EasyEDA.
enum PartsCatalog {
    enum Source: String, CaseIterable, Identifiable, Sendable {
        case jlc = "JLCPCB"
        var id: String { rawValue }
    }

    struct Hit: Identifiable, Sendable, Hashable {
        var id: String { source.rawValue + ":" + partNumber }
        var source: Source
        /// LCSC part number (C25804).
        var partNumber: String
        var mpn: String
        var manufacturer: String?
        var package: String?
        var description: String
        var stock: Int
        var price: Double?
        /// JLCPCB Basic parts carry no extended-part loading fee.
        var basic = false
        var category: String?
        var url: URL?
    }

    enum CatalogError: LocalizedError {
        case http(Int, String), notFound(String), rateLimited
        var errorDescription: String? {
            switch self {
            case .http(let c, let m): "The parts service answered \(c). \(m)"
            case .notFound(let p): "EasyEDA has no symbol and footprint for \(p)."
            case .rateLimited: "EasyEDA is rate-limiting this network. Wait a couple of minutes and try again."
            }
        }
    }

    // MARK: JLCPCB

    static func searchJLC(_ query: String, inStock: Bool = true) async throws -> [Hit] {
        var c = URLComponents(string: "https://jlcsearch.tscircuit.com/components/list.json")!
        c.queryItems = [URLQueryItem(name: "search", value: query), URLQueryItem(name: "limit", value: "40")]
        let (data, resp) = try await URLSession.shared.data(from: c.url!)
        try check(resp, data)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let rows = obj?["components"] as? [[String: Any]] ?? []
        return rows.compactMap { r -> Hit? in
            guard let n = (r["lcsc"] as? NSNumber)?.intValue ?? Int(String(describing: r["lcsc"] ?? "").dropFirst()) else { return nil }
            let stock = (r["stock"] as? NSNumber)?.intValue ?? 0
            if inStock && stock <= 0 { return nil }
            return Hit(source: .jlc, partNumber: "C\(n)", mpn: r["mfr"] as? String ?? "C\(n)", package: r["package"] as? String,
                       description: r["description"] as? String ?? "", stock: stock, price: firstTierPrice(r["price"]),
                       basic: (r["is_basic"] as? Bool) ?? false, category: r["subcategory"] as? String ?? r["category"] as? String,
                       url: URL(string: "https://jlcpcb.com/partdetail/C\(n)"))
        }
        // Basic parts first (no loading fee), then by stock.
        .sorted { ($0.basic ? 1 : 0, $0.stock) > ($1.basic ? 1 : 0, $1.stock) }
    }

    /// "1-9:3.3286,10-29:2.98" → 3.3286
    private static func firstTierPrice(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        guard let s = v as? String, let first = s.split(separator: ",").first else { return nil }
        return Double(first.split(separator: ":").last ?? "")
    }

    /// The EasyEDA symbol + footprint for an LCSC part number, as raw JSON for the engine.
    static func fetchEasyEDA(_ lcsc: String) async throws -> Data {
        let headers = [
            "accept": "application/json, text/javascript, */*; q=0.01",
            "x-requested-with": "XMLHttpRequest",
            "content-type": "application/x-www-form-urlencoded; charset=UTF-8",
            "origin": "https://easyeda.com",
            "referer": "https://easyeda.com/editor",
        ]
        var search = URLRequest(url: URL(string: "https://easyeda.com/api/components/search")!)
        search.httpMethod = "POST"
        for (k, v) in headers { search.setValue(v, forHTTPHeaderField: k) }
        let wd = lcsc.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? lcsc
        search.httpBody = Data("type=3&doctype%5B%5D=2&uid=0819f05c4eef4c71ace90d822a990e87&returnListStyle=classifyarr&wd=\(wd)&version=6.4.7".utf8)
        let (sd, sr) = try await URLSession.shared.data(for: search)
        if (sr as? HTTPURLResponse)?.statusCode == 403 { throw CatalogError.rateLimited }
        try check(sr, sd)
        let want = lcsc.uppercased()
        let list = (((try JSONSerialization.jsonObject(with: sd) as? [String: Any])?["result"] as? [String: Any])?["lists"] as? [String: Any])?["lcsc"] as? [[String: Any]] ?? []
        let match = list.first { c in
            let head = ((c["dataStr"] as? [String: Any])?["head"] as? [String: Any])?["c_para"] as? [String: Any]
            let ids = [head?["Supplier Part"], (c["lcsc"] as? [String: Any])?["number"], (c["szlcsc"] as? [String: Any])?["number"]]
            return ids.contains { ($0 as? String)?.uppercased() == want }
        }
        guard let uuid = match?["uuid"] as? String else { throw CatalogError.notFound(lcsc) }
        var get = URLRequest(url: URL(string: "https://easyeda.com/api/components/\(uuid)?version=6.4.7&uuid=\(uuid)&datastrid=")!)
        for (k, v) in headers { get.setValue(v, forHTTPHeaderField: k) }
        get.setValue("https://easyeda.com/editor?uuid=\(uuid)", forHTTPHeaderField: "referer")
        let (cd, cr) = try await URLSession.shared.data(for: get)
        if (cr as? HTTPURLResponse)?.statusCode == 403 { throw CatalogError.rateLimited }
        try check(cr, cd)
        guard let result = (try JSONSerialization.jsonObject(with: cd) as? [String: Any])?["result"] else { throw CatalogError.notFound(lcsc) }
        return try JSONSerialization.data(withJSONObject: result)
    }

    /// An imported module: where it goes and the component it exports.
    struct ImportedModule: Sendable {
        var path: String
        var componentName: String
        var source: String
        var element: String
    }

    /// JLCPCB part → `imports/<Name>.tsx` (the same layout `tsci import` uses).
    static func importJLC(_ lcsc: String) async throws -> ImportedModule {
        let raw = try await fetchEasyEDA(lcsc)
        let tsx = try await EngineBridge.shared.easyEDAToTSX(raw: raw)
        guard let r = tsx.range(of: #"export const (\w+)"#, options: .regularExpression) else { throw CatalogError.notFound(lcsc) }
        let name = String(tsx[r].split(separator: " ").last ?? "Part")
        var element = "chip"
        if let body = tsx.range(of: "return (") {
            let rest = tsx[body.upperBound...]
            if let t = rest.range(of: #"<([a-z]+)"#, options: .regularExpression) { element = String(rest[t].dropFirst()) }
        }
        return ImportedModule(path: "imports/\(name).tsx", componentName: name, source: tsx, element: element)
    }

    // MARK: Turning a hit into something to place

    /// The part's EasyEDA symbol and footprint, imported as a module.
    static func prepare(_ hit: Hit) async throws -> (PartToPlace, ImportedModule?) {
        let m = try await importJLC(hit.partNumber)
        return (PartToPlace(label: hit.mpn, prefix: PartToPlace.prefix(forElement: m.element), tag: m.componentName, module: m.path), m)
    }

    static func check(_ resp: URLResponse, _ data: Data) throws {
        guard let h = resp as? HTTPURLResponse else { return }
        guard (200..<300).contains(h.statusCode) else {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]).flatMap { $0["detail"] as? String ?? $0["ErrorMessage"] as? String ?? $0["error_description"] as? String } ?? ""
            throw CatalogError.http(h.statusCode, msg)
        }
    }
}
