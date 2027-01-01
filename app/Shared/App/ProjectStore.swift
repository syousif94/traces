import CryptoKit
import Foundation
import Observation

/// Projects are plain folders. The default library is ~/Documents/Traces on the Mac. On iPhone/iPad it is
/// the app's iCloud Drive folder (`iCloudLibrary`: iCloud Drive ▸ Traces, which the Mac lists too), the app's
/// own Documents folder when iCloud is off (visible in Files, not synced), or a folder chosen in Settings
/// (`chooseLibrary`). Folders opened elsewhere are remembered as security-scoped bookmarks.
@MainActor @Observable
final class ProjectStore {
    struct Item: Identifiable, Hashable {
        var id: String { url.path }
        var url: URL
        var name: String
        var modified: Date
        var external: Bool
    }

    var items: [Item] = []

    static var libraryURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #if os(macOS)
        let url = docs.appendingPathComponent("Traces", isDirectory: true)
        // The app was called Traceworks: move its old library folder over once.
        let old = docs.appendingPathComponent("Traceworks", isDirectory: true)
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path), fm.fileExists(atPath: old.path) {
            try? fm.moveItem(at: old, to: url)
        }
        return url
        #else
        return chosenLibrary ?? iCloudLibrary ?? docs
        #endif
    }

    // MARK: The app's iCloud Drive folder

    /// The app's iCloud container (the iPhone and iPad apps carry its entitlement; the Mac app is signed
    /// without a profile and can't).
    static let iCloudContainer = "iCloud.com.sammy.traceworks"

    #if os(macOS)
    /// The container's Documents folder as iCloud Drive keeps it on this Mac (iCloud Drive ▸ Traces):
    /// boards made on the iPhone and iPad. Nil until one of them has made it.
    static var iCloudLibrary: URL? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/\(iCloudContainer.replacingOccurrences(of: ".", with: "~"))/Documents", isDirectory: true)
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue ? url : nil
    }
    #else
    /// The container's Documents folder (iCloud Drive ▸ Traces), once iCloud has answered: nil before
    /// that, with iCloud Drive off, and in a build signed without the entitlement.
    private(set) static var iCloudLibrary: URL?
    private static var askedICloud = false

    /// Ask iCloud for the container, off the main thread (the first call can take a while). When it
    /// answers, the folder becomes the library and the boards in the app's own folder move into it.
    private static func findICloudLibrary() {
        guard !askedICloud else { return }
        askedICloud = true
        let container = iCloudContainer
        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            guard let docs = fm.url(forUbiquityContainerIdentifier: container)?.appendingPathComponent("Documents", isDirectory: true) else { return }
            try? fm.createDirectory(at: docs, withIntermediateDirectories: true)
            await MainActor.run {
                iCloudLibrary = docs
                moveLocalBoards(to: docs)
                NotificationCenter.default.post(name: libraryChanged, object: nil)
            }
        }
    }

    /// Boards made before the app had an iCloud folder go into it, so the Mac sees them. Left where they
    /// are: a board that is open, one whose name is taken there, and all of them when a folder was chosen.
    private static func moveLocalBoards(to library: URL) {
        guard chosenLibrary == nil else { return }
        let fm = FileManager.default
        let open = Set(AppRouter.shared.documents.map { $0.url.standardizedFileURL.path })
        let dirs = (try? fm.contentsOfDirectory(at: localURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        for d in dirs where (try? d.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            guard isProject(d), !open.contains(d.standardizedFileURL.path) else { continue }
            let dest = library.appendingPathComponent(d.lastPathComponent, isDirectory: true)
            guard !fm.fileExists(atPath: dest.path) else { continue }
            try? fm.moveItem(at: d, to: dest)
        }
    }
    #endif

    /// The app's own Documents folder: where boards go on iPhone and iPad unless a folder is chosen.
    static var localURL: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    // MARK: A chosen boards folder (iPhone and iPad)

    /// iPhone and iPad keep boards in the app's own folder, which iCloud doesn't sync. A folder picked
    /// in Settings (say iCloud Drive ▸ Documents ▸ Traces, where the Mac keeps its boards when Documents
    /// is in iCloud) becomes the library instead: new boards go there and its boards are listed. Kept as
    /// a bookmark; the folder's security scope is held for as long as the app runs.
    private static let libraryBookmarkKey = "libraryFolderBookmark"
    private static var resolvedLibrary: URL?
    private static var triedLibrary = false

    static var chosenLibrary: URL? {
        if triedLibrary { return resolvedLibrary }
        triedLibrary = true
        guard let data = UserDefaults.standard.data(forKey: libraryBookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
              url.startAccessingSecurityScopedResource() else { return nil }
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: libraryBookmarkKey)
        }
        resolvedLibrary = url
        return url
    }

    /// Keep boards in `url` (a folder the user picked) from now on, or in the app's own folder again
    /// with nil. Boards already on the device stay there and stay listed.
    static let libraryChanged = Notification.Name("TracesLibraryChanged")

    static func chooseLibrary(_ url: URL?) throws {
        defer { NotificationCenter.default.post(name: libraryChanged, object: nil) }
        resolvedLibrary?.stopAccessingSecurityScopedResource()
        resolvedLibrary = nil
        triedLibrary = false
        guard let url else { UserDefaults.standard.removeObject(forKey: libraryBookmarkKey); return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        UserDefaults.standard.set(try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil), forKey: libraryBookmarkKey)
    }

    private let bookmarksKey = "externalProjectBookmarks"

    init() {
        // Another folder was chosen for boards in Settings.
        NotificationCenter.default.addObserver(forName: Self.libraryChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        #if !os(macOS)
        Self.findICloudLibrary()
        #endif
        reload()
        refreshUntouched()
        seedDemo()
    }

    /// The template new boards start from: an empty board.
    var blankTemplate: URL? { templates().first { $0.lastPathComponent == "blank" } ?? templates().first }
    /// The ESP32-S3 demo board, with real parts and notes.
    var demoTemplate: URL? { templates().first { $0.lastPathComponent == "esp32-s3-devboard" } }

    private let seededKey = "seededDemoBoard"

    /// Put the demo board in the library the first time the app runs.
    private func seedDemo() {
        guard !UserDefaults.standard.bool(forKey: seededKey) else { return }
        UserDefaults.standard.set(true, forKey: seededKey)
        guard items.isEmpty, let demo = demoTemplate else { return }
        _ = try? create(from: demo, name: "ESP32-S3 DevKit")
    }

    /// A fresh copy of the demo board.
    func createDemo() throws -> URL {
        guard let demo = demoTemplate else { throw CocoaError(.fileNoSuchFile) }
        return try create(from: demo, name: "ESP32-S3 DevKit")
    }

    /// The folders whose boards are listed: the library, on the Mac the app's iCloud Drive folder (boards
    /// made on the iPhone and iPad), and on iPhone and iPad the app's own folder when the library is another.
    static var folders: [URL] {
        var folders = [libraryURL]
        #if os(macOS)
        if let cloud = iCloudLibrary { folders.append(cloud) }
        #else
        if libraryURL.standardizedFileURL.path != localURL.standardizedFileURL.path { folders.append(localURL) }
        #endif
        return folders
    }

    func reload() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.libraryURL, withIntermediateDirectories: true)
        var out: [Item] = []
        let folders = Self.folders
        let cloud = Self.iCloudLibrary?.standardizedFileURL.path
        let dirs = folders.flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey], options: [.skipsHiddenFiles])) ?? [] }
        for d in dirs where (try? d.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            guard Self.isProject(d) else { continue }
            // A board another device made or changed: have iCloud bring its files down.
            if let cloud, d.standardizedFileURL.path.hasPrefix(cloud + "/") { try? fm.startDownloadingUbiquitousItem(at: d) }
            out.append(Item(url: d, name: d.lastPathComponent, modified: modified(d), external: false))
        }
        for b in bookmarks() {
            var stale = false
            if let u = try? URL(resolvingBookmarkData: b, options: bookmarkResolveOptions, relativeTo: nil, bookmarkDataIsStale: &stale), !out.contains(where: { $0.url.path == u.path }) {
                out.append(Item(url: u, name: u.lastPathComponent, modified: modified(u), external: true))
            }
        }
        items = out.sorted { $0.modified > $1.modified }
    }

    /// A board's folder, also one whose files are still in iCloud.
    private static func isProject(_ d: URL) -> Bool {
        ["index.tsx", "index.circuit.tsx", "package.json"].contains { CloudSync.has($0, in: d) }
    }

    private func modified(_ u: URL) -> Date {
        (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    func templates() -> [URL] {
        guard let t = Bundle.main.url(forResource: "templates", withExtension: nil) else { return [] }
        return ((try? FileManager.default.contentsOfDirectory(at: t, includingPropertiesForKeys: nil)) ?? []).filter { !$0.lastPathComponent.hasPrefix(".") }.sorted { $0.path < $1.path }
    }

    func create(from template: URL, name: String) throws -> URL {
        let fm = FileManager.default
        var base = name.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-")
        if base.isEmpty { base = template.lastPathComponent }
        var dest = Self.libraryURL.appendingPathComponent(base, isDirectory: true)
        var n = 2
        while fm.fileExists(atPath: dest.path) { dest = Self.libraryURL.appendingPathComponent("\(base)-\(n)", isDirectory: true); n += 1 }
        try copy(template, to: dest)
        reload()
        Thumbnails.generate(for: dest)
        return dest
    }

    /// Copies a template to `dest` and makes it a board: package name, agent settings, and a note of
    /// which template it is and what that looked like (`refreshUntouched`).
    private func copy(_ template: URL, to dest: URL) throws {
        let fm = FileManager.default
        try fm.copyItem(at: template, to: dest)
        // Name the package after the folder so the tsci CLI agrees with the app.
        let pkg = dest.appendingPathComponent("package.json")
        if var json = (try? Data(contentsOf: pkg)).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) {
            json["name"] = dest.lastPathComponent
            if let d = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) { try? d.write(to: pkg) }
        }
        // Start the board's agent on the provider last picked, not the core's default (Claude).
        let settings = AppSettings.shared
        let json: [String: Any] = ["network_tools": true, "provider": settings.provider, "model": settings.model(provider: settings.provider)]
        let dir = dest.appendingPathComponent(".traceworks", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let d = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: dir.appendingPathComponent("settings.json"))
        }
        let stamp = ["template": template.lastPathComponent, "hash": Self.contentHash(template)]
        if let d = try? JSONSerialization.data(withJSONObject: stamp, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: dir.appendingPathComponent("template.json"))
        }
    }

    // MARK: Boards that are still the template

    /// The demo board as releases before the stamp shipped it: boards made then carry no stamp.
    /// The second is the demo with real parts and notes, before its parts had 3D models.
    private nonisolated static let earlierDemoHashes: Set<String> = ["a8a16ecd16d181fb1d91b5da9f7d47807637e0a1105119abc9d35a258e4b97f6",
                                                         "510882dcaac730c0e23ad0030d034b90da82d395a1ca03c6f872913824b0e01e"]

    /// A board in the library that is still exactly the template it was made from (no edits, no
    /// chats) is replaced with the template this version ships, so the example keeps up with the app.
    /// Anything the user has touched is left alone. The old copy goes to the Trash on the Mac.
    /// The boards are read off the main thread, and one whose files are still in iCloud is left for
    /// another launch: reading it would wait for iCloud to bring every file down.
    private func refreshUntouched() {
        let boards = items.filter { !$0.external }.map(\.url)
        let templates = templates()
        let demo = demoTemplate
        Task {
            let stale = await Task.detached(priority: .utility) {
                boards.compactMap { board in Self.newerTemplate(for: board, templates: templates, demo: demo).map { (board, $0) } }
            }.value
            let fm = FileManager.default
            var changed = false
            for (board, template) in stale where !Thumbnails.openProjects.contains(board.standardizedFileURL.path) {
                do {
                    #if os(macOS)
                    try fm.trashItem(at: board, resultingItemURL: nil)
                    #else
                    try fm.removeItem(at: board)
                    #endif
                    Thumbnails.remove(for: board)
                    try copy(template, to: board)
                    Thumbnails.generate(for: board)
                    changed = true
                } catch {}
            }
            if changed { reload() }
        }
    }

    /// The template to replace `board` with: it is still the template it was made from, untouched, and
    /// this version ships another. Nil for any other board, and for one whose files are still in iCloud.
    private nonisolated static func newerTemplate(for board: URL, templates: [URL], demo: URL?) -> URL? {
        guard CloudSync.isHere(board) else { return nil }
        let dir = board.appendingPathComponent(".traceworks", isDirectory: true)
        let stamp = (try? Data(contentsOf: dir.appendingPathComponent("template.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }
        let current = contentHash(board)
        let template: URL?
        if let stamp {
            guard stamp["hash"] == current else { return nil }
            template = templates.first { $0.lastPathComponent == stamp["template"] }
        } else {
            guard earlierDemoHashes.contains(current) else { return nil }
            template = demo
        }
        guard let template, contentHash(template) != current else { return nil }
        let threads = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("threads").path)) ?? []
        return threads.isEmpty ? template : nil
    }

    /// A hash of a board's own files: everything but hidden entries (.git, .traceworks), node_modules
    /// and package.json, whose name the app rewrites.
    nonisolated static func contentHash(_ folder: URL) -> String {
        let fm = FileManager.default
        let root = folder.standardizedFileURL.path
        var files: [String] = []
        if let e = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for case let url as URL in e {
                if url.lastPathComponent == "node_modules" { e.skipDescendants(); continue }
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let rel = String(url.standardizedFileURL.path.dropFirst(root.count + 1))
                if rel != "package.json" { files.append(rel) }
            }
        }
        var hash = SHA256()
        for rel in files.sorted() {
            hash.update(data: Data(rel.utf8)); hash.update(data: Data([0]))
            hash.update(data: (try? Data(contentsOf: folder.appendingPathComponent(rel))) ?? Data()); hash.update(data: Data([0]))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func remember(_ url: URL) {
        guard !url.path.hasPrefix(Self.libraryURL.path) else { return }
        guard let b = try? url.bookmarkData(options: bookmarkCreateOptions, includingResourceValuesForKeys: nil, relativeTo: nil) else { return }
        var all = bookmarks().filter { d in
            var s = false
            return (try? URL(resolvingBookmarkData: d, options: bookmarkResolveOptions, relativeTo: nil, bookmarkDataIsStale: &s))?.path != url.path
        }
        all.insert(b, at: 0)
        UserDefaults.standard.set(Array(all.prefix(20)), forKey: bookmarksKey)
        reload()
        Thumbnails.generate(for: url)
    }

    func forget(_ item: Item) {
        let all = bookmarks().filter { d in
            var s = false
            return (try? URL(resolvingBookmarkData: d, options: bookmarkResolveOptions, relativeTo: nil, bookmarkDataIsStale: &s))?.path != item.url.path
        }
        UserDefaults.standard.set(all, forKey: bookmarksKey)
        reload()
    }

    /// Delete a board in the library, folder and all: to the Trash on the Mac, for good on iPhone and
    /// iPad. Folders opened from elsewhere are only forgotten (`forget`).
    func delete(_ item: Item) throws {
        guard !item.external else { forget(item); return }
        let fm = FileManager.default
        #if os(macOS)
        try fm.trashItem(at: item.url, resultingItemURL: nil)
        #else
        try fm.removeItem(at: item.url)
        #endif
        Thumbnails.remove(for: item.url)
        reload()
    }

    struct RenameError: LocalizedError {
        var errorDescription: String?
    }

    /// Give a board in the library another name: its folder is renamed (the board's name is its
    /// folder's), and its picture follows. Not while it is open, and not for folders opened from elsewhere.
    @discardableResult
    func rename(_ item: Item, to name: String) throws -> URL {
        let new = name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        guard !new.isEmpty, !new.hasPrefix(".") else { throw RenameError(errorDescription: "Give the board a name.") }
        guard new != item.name else { return item.url }
        guard !item.external else { throw RenameError(errorDescription: "This board's folder is outside Traces: rename the folder itself.") }
        let open = AppRouter.shared.documents.contains { $0.url.standardizedFileURL.path == item.url.standardizedFileURL.path }
        guard !open else { throw RenameError(errorDescription: "\(item.name) is open. Close it first, then rename it.") }
        let fm = FileManager.default
        let dest = item.url.deletingLastPathComponent().appendingPathComponent(new, isDirectory: true)
        // A change of capitals only is the same folder on most disks: it goes by way of another name.
        let sameFolder = new.lowercased() == item.name.lowercased()
        guard sameFolder || !fm.fileExists(atPath: dest.path) else { throw RenameError(errorDescription: "There is already a board called \(new).") }
        let (oldPicture, oldCircuit) = (Thumbnails.url(for: item.url), Thumbnails.circuitURL(for: item.url))
        if sameFolder {
            let via = item.url.deletingLastPathComponent().appendingPathComponent(".renaming-\(UUID().uuidString)", isDirectory: true)
            try fm.moveItem(at: item.url, to: via)
            do { try fm.moveItem(at: via, to: dest) } catch { try? fm.moveItem(at: via, to: item.url); throw error }
        } else {
            try fm.moveItem(at: item.url, to: dest)
        }
        try? fm.moveItem(at: oldPicture, to: Thumbnails.url(for: dest))
        try? fm.moveItem(at: oldCircuit, to: Thumbnails.circuitURL(for: dest))
        if AppRouter.shared.lastBoard == item.name { AppRouter.shared.lastBoard = new }
        reload()
        return dest
    }

    private func bookmarks() -> [Data] { UserDefaults.standard.array(forKey: bookmarksKey) as? [Data] ?? [] }

    private var bookmarkCreateOptions: URL.BookmarkCreationOptions {
        #if os(macOS)
        [.withSecurityScope]
        #else
        []
        #endif
    }
    private var bookmarkResolveOptions: URL.BookmarkResolutionOptions {
        #if os(macOS)
        [.withSecurityScope]
        #else
        []
        #endif
    }
}
