import Foundation

/// Zips a board's folder into one .zip to share (deflate, the plain ZIP format every system opens),
/// reporting progress by bytes read. The archive holds one folder named after the board.
enum FolderZip {
    /// Writes `<folder name>.zip` in a fresh temporary folder and returns it. Leaves out
    /// node_modules and .DS_Store. Runs on the calling thread; call it off the main actor.
    static func zip(_ folder: URL, progress: (Double) -> Void) throws -> URL {
        let fm = FileManager.default
        let root = folder.lastPathComponent
        // Folders are kept as entries of their own ("name/"), so empty ones (in .git) survive.
        var files: [(url: URL, path: String, size: Int, date: Date, folder: Bool)] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        if let e = fm.enumerator(at: folder, includingPropertiesForKeys: keys) {
            for case let url as URL in e {
                let name = url.lastPathComponent
                if name == "node_modules" { e.skipDescendants(); continue }
                guard name != ".DS_Store", let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
                let dir = v.isDirectory == true
                guard dir || v.isRegularFile == true else { continue }
                let rel = url.path.dropFirst(folder.path.count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                files.append((url, root + "/" + rel + (dir ? "/" : ""), dir ? 0 : v.fileSize ?? 0, v.contentModificationDate ?? .now, dir))
            }
        }
        let total = max(1, files.reduce(0) { $0 + $1.size })

        let dir = fm.temporaryDirectory.appending(path: "Share-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appending(path: root + ".zip")
        fm.createFile(atPath: out.path, contents: nil)
        let h = try FileHandle(forWritingTo: out)
        defer { try? h.close() }

        var central = Data()
        var offset = 0
        var done = 0
        progress(0)
        for f in files {
            let raw = f.folder ? Data() : try Data(contentsOf: f.url)
            let crc = CRC32.of(raw)
            var method: UInt16 = 0
            var body = raw
            if raw.count > 64, let packed = try? (raw as NSData).compressed(using: .zlib) as Data, packed.count < raw.count {
                method = 8; body = packed   // .zlib is raw DEFLATE, what ZIP stores
            }
            let name = Data(f.path.utf8)
            let (time, date) = dosTime(f.date)

            var local = Data()
            local.le32(0x0403_4b50); local.le16(20); local.le16(0x0800); local.le16(method)
            local.le16(time); local.le16(date); local.le32(crc)
            local.le32(UInt32(body.count)); local.le32(UInt32(raw.count))
            local.le16(UInt16(name.count)); local.le16(0)
            local.append(name)
            try h.write(contentsOf: local)
            try h.write(contentsOf: body)

            central.le32(0x0201_4b50); central.le16(0x031E); central.le16(20); central.le16(0x0800); central.le16(method)
            central.le16(time); central.le16(date); central.le32(crc)
            central.le32(UInt32(body.count)); central.le32(UInt32(raw.count))
            central.le16(UInt16(name.count)); central.le16(0); central.le16(0); central.le16(0); central.le16(0)
            central.le32(UInt32(f.folder ? 0o40755 : 0o100644) << 16 | (f.folder ? 0x10 : 0)); central.le32(UInt32(offset))
            central.append(name)

            offset += local.count + body.count
            done += f.size
            progress(Double(done) / Double(total))
        }
        var end = Data()
        end.le32(0x0605_4b50); end.le16(0); end.le16(0)
        end.le16(UInt16(files.count)); end.le16(UInt16(files.count))
        end.le32(UInt32(central.count)); end.le32(UInt32(offset)); end.le16(0)
        try h.write(contentsOf: central)
        try h.write(contentsOf: end)
        progress(1)
        return out
    }

    private static func dosTime(_ d: Date) -> (UInt16, UInt16) {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
        let time = (c.hour ?? 0) << 11 | (c.minute ?? 0) << 5 | (c.second ?? 0) / 2
        let date = max(0, (c.year ?? 1980) - 1980) << 9 | (c.month ?? 1) << 5 | (c.day ?? 1)
        return (UInt16(time), UInt16(date))
    }
}

private enum CRC32 {
    static let table: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }
    static func of(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { buf in
            for b in buf { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        return c ^ 0xFFFF_FFFF
    }
}

private extension Data {
    mutating func le16(_ v: UInt16) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func le32(_ v: UInt32) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
}
