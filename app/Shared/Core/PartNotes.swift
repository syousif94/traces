import Foundation

/// Notes on each part of a board, kept in the project's `part-notes.json` (so they're in git and
/// the agent can read and write them): what the part is for, its datasheet, and what each pin does.
///
/// ```json
/// { "U1": { "purpose": "Main MCU", "datasheet": "https://…", "pins": { "EN": "Chip enable; low resets" } } }
/// ```
struct PartNote: Codable, Equatable, Sendable {
    var purpose: String?
    var datasheet: String?
    /// Pin name (as the part labels it) → what it does here.
    var pins: [String: String]?

    var isEmpty: Bool { (purpose ?? "").isEmpty && (datasheet ?? "").isEmpty && (pins ?? [:]).isEmpty }
}

enum PartNotes {
    static let path = "part-notes.json"

    static func decode(_ text: String) -> [String: PartNote] {
        guard let d = text.data(using: .utf8), !text.isEmpty else { return [:] }
        return (try? JSONDecoder().decode([String: PartNote].self, from: d)) ?? [:]
    }

    static func encode(_ notes: [String: PartNote]) -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let kept = notes.filter { !$0.value.isEmpty }
        return (try? e.encode(kept)).flatMap { String(data: $0, encoding: .utf8) }.map { $0 + "\n" } ?? "{}\n"
    }

    /// The datasheet to open: the note's, else the part's LCSC page (which links its datasheet).
    static func datasheetURL(note: PartNote?, supplierPart: String?) -> URL? {
        if let s = note?.datasheet, !s.isEmpty, let u = URL(string: s) { return u }
        if let lcsc = supplierPart, lcsc.uppercased().hasPrefix("C") { return URL(string: "https://www.lcsc.com/product-detail/\(lcsc).html") }
        return nil
    }

    /// What the agent is asked when you tap "Describe with AI" on a part.
    static func agentPrompt(for c: CircuitModel.Component) -> String {
        let pins = c.pins.map { p in "\(p.name)\(p.connection.map { " (→ \($0))" } ?? "")" }.joined(separator: ", ")
        return """
        Fill in the notes for \(c.name) (\(c.displayPart)\(c.supplierPart.map { ", LCSC \($0)" } ?? "")) in \(path). \
        Keep every other entry as it is. Set "purpose" to one or two sentences on what \(c.name) does on this board, \
        "datasheet" to the manufacturer's datasheet URL if you know it (else leave it out), and "pins" to one short line \
        per pin, keyed by these pin names, on what the pin does and how it's used here: \(pins). Don't change any other file.
        """
    }
}
