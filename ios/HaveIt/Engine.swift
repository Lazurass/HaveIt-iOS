import Compression
import Foundation

// HaveIt engine. ZIP/IPA/APK/EPUB/DOCX (zip family), TAR, GZIP, TAR.GZ and
// ISO9660 are pure Swift here; RAR is in RarEngine.swift (UnrarKit) and
// 7z/XZ/TAR.XZ in SevenZipEngine.swift (PLzmaSDK). Formats not listed in
// ArchiveFormat are NOT supported in v0.1 and say so honestly.
//
// Every format applies zip-slip protection: entry paths are normalized and
// anything escaping the destination folder is rejected; symlinks are skipped.

enum ArchiveFormat: String {
    case zip = "ZIP"
    case sevenZ = "7Z"
    case rar = "RAR"
    case tar = "TAR"
    case gzip = "GZIP"
    case tarGzip = "TAR.GZ"
    case xz = "XZ"
    case tarXz = "TAR.XZ"
    case iso = "ISO"
    case bzip2 = "BZ2"
    case tarBzip2 = "TAR.BZ2"
    case ar = "AR"
    case deb = "DEB"
}

enum ArchiveError: LocalizedError {
    case unsupported(String)
    case corrupt(String)
    case encrypted
    case wrongPassword
    case cancelled
    case notEnoughSpace(needed: Int64, free: Int64)

    var errorDescription: String? {
        switch self {
        case .unsupported(let message): return message
        case .corrupt(let message): return "Archive looks damaged: \(message). Try Doctor."
        case .encrypted: return "This archive is password-protected."
        case .wrongPassword: return "Wrong password."
        case .cancelled: return "Cancelled."
        case .notEnoughSpace(let needed, let free):
            return "Not enough free space: needs \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)), only \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free. Try Storage Saver or extract fewer files."
        }
    }
}

final class ExtractControl {
    private let lock = NSLock()
    private var _cancelled = false
    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }
    func cancel() { lock.lock(); _cancelled = true; lock.unlock() }
    func check() throws { if cancelled { throw ArchiveError.cancelled } }
}

struct ArchiveEntry: Identifiable, Hashable {
    // Unique per listing row: archives can contain duplicate paths, and
    // duplicate Identifiable ids crash/misbehave in SwiftUI lists.
    var uid = UUID()
    var path: String
    var size: Int64
    var compressedSize: Int64
    var isDirectory: Bool
    var encrypted: Bool
    var crc32: UInt32
    var id: UUID { uid }
    var name: String { (path as NSString).lastPathComponent }
}

enum CRC32 {
    static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1) }
        return c
    }
    /// Raw update (no init/final xor) — used by ZipCrypto keys.
    static func updateRaw(_ crc: UInt32, byte: UInt8) -> UInt32 {
        table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
    }
    static func update(_ crc: UInt32, data: Data) -> UInt32 {
        var c = crc
        for byte in data { c = updateRaw(c, byte: byte) }
        return c
    }
    static func checksum(data: Data) -> UInt32 {
        update(0xFFFF_FFFF, data: data) ^ 0xFFFF_FFFF
    }
}

/// Traditional PKWARE ZipCrypto decryption (streaming).
struct ZipCrypto {
    private var key0: UInt32 = 305419896
    private var key1: UInt32 = 591751049
    private var key2: UInt32 = 878082192

    init(password: String) {
        for byte in Array(password.utf8) { updateKeys(byte) }
    }
    private mutating func updateKeys(_ byte: UInt8) {
        key0 = CRC32.updateRaw(key0, byte: byte)
        key1 = key1 &+ (key0 & 0xFF)
        key1 = key1 &* 134775813 &+ 1
        key2 = CRC32.updateRaw(key2, byte: UInt8((key1 >> 24) & 0xFF))
    }
    mutating func encrypt(_ data: Data) -> Data {
        var out = Data()
        out.reserveCapacity(data.count)
        for byte in data {
            let temp = key2 | 2
            out.append(byte ^ UInt8(((temp &* (temp ^ 1)) >> 8) & 0xFF))
            updateKeys(byte)
        }
        return out
    }
    mutating func decrypt(_ data: Data) -> Data {
        // Iterate bytes, never subscript: Data slices have non-zero
        // startIndex and data[i] traps on them.
        var out = Data()
        out.reserveCapacity(data.count)
        for byte in data {
            let temp = key2 | 2
            let plain = byte ^ UInt8(((temp &* (temp ^ 1)) >> 8) & 0xFF)
            updateKeys(plain)
            out.append(plain)
        }
        return out
    }
}

enum ArchiveEngine {
    typealias Progress = (_ fraction: Double?, _ label: String) -> Void

    /// Overflow-proof addition for untrusted archive sizes: bogus headers
    /// must saturate, never trap (beta-6 crash class).
    static func saturatingAdd(_ a: Int64, _ b: Int64) -> Int64 {
        let (result, overflow) = a.addingReportingOverflow(b)
        if overflow { return b >= 0 ? Int64.max : Int64.min }
        return result
    }
    static func saturatingSum(_ values: some Sequence<Int64>) -> Int64 {
        values.reduce(0) { saturatingAdd($0, $1) }
    }

    static func detectFormat(_ archive: URL) throws -> ArchiveFormat {
        let name = archive.lastPathComponent.lowercased()
        let ext = (name as NSString).pathExtension
        let head = (try? readBytes(archive, offset: 0, count: 8)) ?? Data()
        if head.starts(with: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return .sevenZ }
        if head.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) { return .rar }
        if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) || head.starts(with: [0x50, 0x4B, 0x05, 0x06])
            || head.starts(with: [0x50, 0x4B, 0x07, 0x08]) { return .zip }
        if head.starts(with: [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) {
            return (name.hasSuffix(".tar.xz") || ext == "txz") ? .tarXz : .xz
        }
        if head.starts(with: [0x1F, 0x8B]) {
            return (name.hasSuffix(".tar.gz") || ext == "tgz") ? .tarGzip : .gzip
        }
        if head.starts(with: [0x42, 0x5A, 0x68]) {
            return (name.hasSuffix(".tar.bz2") || ext == "tbz2" || ext == "tbz")
                ? .tarBzip2 : .bzip2
        }
        if head.starts(with: Array("!<arch>\n".utf8)) {
            return ext == "deb" ? .deb : .ar
        }
        if let cd = try? readBytes(archive, offset: 32769, count: 5),
           cd == Data("CD001".utf8) { return .iso }
        if let magic = try? readBytes(archive, offset: 257, count: 5),
           magic == Data("ustar".utf8) { return .tar }
        switch ext {
        case "zip", "ipa", "apk", "jar", "epub", "docx", "xlsx", "pptx", "odt", "cbz":
            return .zip
        case "7z": return .sevenZ
        case "rar": return .rar
        case "tar": return .tar
        case "tgz": return .tarGzip
        case "gz": return name.hasSuffix(".tar.gz") ? .tarGzip : .gzip
        case "xz": return name.hasSuffix(".tar.xz") ? .tarXz : .xz
        case "txz": return .tarXz
        case "iso": return .iso
        case "bz2": return name.hasSuffix(".tar.bz2") ? .tarBzip2 : .bzip2
        case "tbz2", "tbz": return .tarBzip2
        case "deb": return .deb
        case "ar", "a": return .ar
        case "zst", "tzst":
            throw ArchiveError.unsupported("Zstandard (ZST) isn't supported yet — no verified iOS decoder is bundled. Supported: ZIP (incl. AES + ZipCrypto passwords), 7Z, RAR, TAR, GZ, BZ2, XZ, TAR.GZ, TAR.BZ2, TAR.XZ, ISO, DEB, AR + zip-family (IPA/APK/EPUB/DOCX).")
        case "cab":
            throw ArchiveError.unsupported("CAB isn't supported yet (MSZIP/LZX cabinets need a decoder HaveIt doesn't bundle). Supported: ZIP, 7Z, RAR, TAR, GZ, BZ2, XZ, ISO, DEB, AR + zip-family.")
        case "dmg":
            throw ArchiveError.unsupported("DMG disk images aren't supported (Apple UDIF format). Supported: ZIP, 7Z, RAR, TAR, GZ, BZ2, XZ, ISO, DEB, AR + zip-family.")
        case "msi":
            throw ArchiveError.unsupported("MSI installers aren't supported (Windows OLE/CAB container). Supported: ZIP, 7Z, RAR, TAR, GZ, BZ2, XZ, ISO, DEB, AR + zip-family.")
        default:
            throw ArchiveError.unsupported("That file type can't be extracted yet. Supported: ZIP (incl. AES + ZipCrypto passwords), 7Z, RAR, TAR, GZ, BZ2, XZ, TAR.GZ, TAR.BZ2, TAR.XZ, ISO, DEB, AR + zip-family (IPA/APK/EPUB/DOCX).")
        }
    }

    static func list(_ archive: URL, password: String?) throws -> (format: ArchiveFormat, entries: [ArchiveEntry]) {
        let format = try detectFormat(archive)
        HaveLog.breadcrumb("list \(archive.lastPathComponent) format=\(format.rawValue) size=\(fileSize(archive))")
        switch format {
        case .zip: return (format, try ZipEngine.entries(archive).map { $0.archiveEntry })
        case .tar: return (format, try TarEngine.list(archive))
        case .gzip:
            var name = archive.lastPathComponent
            if name.lowercased().hasSuffix(".gz") { name = String(name.dropLast(3)) }
            return (format, [ArchiveEntry(path: name.isEmpty ? "extracted" : name,
                                           size: 0, compressedSize: fileSize(archive),
                                           isDirectory: false, encrypted: false, crc32: 0)])
        case .tarGzip:
            let temp = try GzipEngine.decompressToTemp(archive, control: ExtractControl())
            defer { try? FileManager.default.removeItem(at: temp) }
            return (format, try TarEngine.list(temp))
        case .iso: return (format, try IsoEngine.list(archive))
        case .bzip2:
            var name = archive.lastPathComponent
            if name.lowercased().hasSuffix(".bz2") { name = String(name.dropLast(4)) }
            return (format, [ArchiveEntry(path: name.isEmpty ? "extracted" : name,
                                           size: 0, compressedSize: fileSize(archive),
                                           isDirectory: false, encrypted: false, crc32: 0)])
        case .tarBzip2:
            let temp = try Bzip2Engine.decompressToTemp(archive, control: ExtractControl())
            defer { try? FileManager.default.removeItem(at: temp) }
            return (format, try TarEngine.list(temp))
        case .ar: return (format, try ArEngine.list(archive))
        case .deb: return (format, try DebEngine.list(archive))
        case .rar: return (format, try RarEngine.list(archive, password: password))
        case .sevenZ, .xz, .tarXz:
            return (format, try SevenZipEngine.list(archive, format: format, password: password))
        }
    }

    /// Extract all (selected == nil) or selected entry paths into destination.
    @discardableResult
    static func extract(_ archive: URL, selected: Set<String>?, into destination: URL,
                        password: String?, control: ExtractControl,
                        progress: @escaping Progress) throws -> Int {
        let format = try detectFormat(archive)
        HaveLog.breadcrumb("extract \(archive.lastPathComponent) format=\(format.rawValue) size=\(fileSize(archive)) selected=\(selected?.count.description ?? "all") -> \(destination.lastPathComponent)")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        switch format {
        case .zip:
            return try ZipEngine.extract(archive, selected: selected, into: destination,
                                         password: password, control: control, progress: progress)
        case .tar:
            return try TarEngine.extract(archive, selected: selected, into: destination,
                                         control: control, progress: progress)
        case .gzip:
            return try GzipEngine.extractSingle(archive, into: destination,
                                                control: control, progress: progress)
        case .tarGzip:
            progress(nil, "TAR.GZ · decompressing")
            let temp = try GzipEngine.decompressToTemp(archive, control: control)
            defer { try? FileManager.default.removeItem(at: temp) }
            return try TarEngine.extract(temp, selected: selected, into: destination,
                                         control: control, progress: progress)
        case .iso:
            return try IsoEngine.extract(archive, selected: selected, into: destination,
                                         control: control, progress: progress)
        case .bzip2:
            return try Bzip2Engine.extractSingle(archive, into: destination,
                                                 control: control, progress: progress)
        case .tarBzip2:
            progress(nil, "TAR.BZ2 · decompressing")
            let temp = try Bzip2Engine.decompressToTemp(archive, control: control)
            defer { try? FileManager.default.removeItem(at: temp) }
            return try TarEngine.extract(temp, selected: selected, into: destination,
                                         control: control, progress: progress)
        case .ar:
            return try ArEngine.extract(archive, selected: selected, into: destination,
                                        control: control, progress: progress)
        case .deb:
            return try DebEngine.extract(archive, selected: selected, into: destination,
                                         control: control, progress: progress)
        case .rar:
            return try RarEngine.extract(archive, selected: selected, into: destination,
                                         password: password, control: control, progress: progress)
        case .sevenZ, .xz, .tarXz:
            return try SevenZipEngine.extract(archive, format: format, selected: selected,
                                              into: destination, password: password,
                                              control: control, progress: progress)
        }
    }

    /// Peek: extract one entry to a temp file for QuickLook/share.
    static func extractSingle(_ archive: URL, entry: ArchiveEntry,
                              password: String?,
                              control: ExtractControl = ExtractControl(),
                              progress: @escaping Progress = { _, _ in }) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("haveit-peek-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let count = try extract(archive, selected: [entry.path], into: dir,
                                password: password, control: control,
                                progress: progress)
        guard count > 0, let target = safeDestination(entryPath: entry.path, in: dir),
              FileManager.default.fileExists(atPath: target.path) else {
            throw ArchiveError.corrupt("could not read \(entry.name) from the archive")
        }
        return target
    }

    // MARK: Shared helpers

    static func baseName(of archive: URL) -> String {
        var name = archive.lastPathComponent
        let lower = name.lowercased()
        for suffix in [".tar.gz", ".tar.xz", ".tar.bz2"] where lower.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
            return sanitize(name)
        }
        if !(name as NSString).pathExtension.isEmpty {
            name = (name as NSString).deletingPathExtension
        }
        return sanitize(name)
    }

    static func sanitize(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let clean = name.components(separatedBy: bad).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? "Extracted" : clean
    }

    static func dedupedFolder(_ base: String, in parent: URL) -> URL {
        var candidate = parent.appendingPathComponent(base, isDirectory: true)
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = parent.appendingPathComponent("\(base)-\(counter)", isDirectory: true)
            counter += 1
        }
        return candidate
    }

    static func safeDestination(entryPath: String, in destination: URL) -> URL? {
        var path = entryPath.replacingOccurrences(of: "\\", with: "/")
        while path.hasPrefix("/") { path.removeFirst() }
        if path.count > 2, path[path.index(path.startIndex, offsetBy: 1)] == ":" {
            path = String(path.dropFirst(2))
            while path.hasPrefix("/") { path.removeFirst() }
        }
        var components: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { return nil }
            components.append(String(part))
        }
        guard !components.isEmpty, components.first != "__MACOSX" else { return nil }
        var url = destination
        for component in components { url.appendPathComponent(component) }
        let destPath = destination.standardizedFileURL.path
        guard url.standardizedFileURL.path.hasPrefix(destPath + "/") else { return nil }
        return url
    }

    static func readBytes(_ url: URL, offset: UInt64, count: Int) throws -> Data {
        guard count >= 0, count <= 256 * 1024 * 1024 else {
            throw ArchiveError.corrupt("unreasonable read size \(count)")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        return handle.readData(ofLength: count)
    }

    static func fileSize(_ url: URL) -> Int64 {
        Int64(clamping: (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    static func freeSpace() -> Int64 {
        let values = try? FileManager.default.temporaryDirectory
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? Int64.max
    }

    /// Selected-set match incl. folder selection (path under a selected folder).
    static func isSelected(_ path: String, in selected: Set<String>?) -> Bool {
        guard let selected else { return true }
        if selected.contains(path) { return true }
        return selected.contains { path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
    }

    static func copyStream(from handle: FileHandle, length: Int64, to destination: URL,
                           control: ExtractControl,
                           transform: ((Data) -> Data)? = nil,
                           discard: Bool = false,
                           onChunk: (Int64) -> Void = { _ in }) throws -> UInt32 {
        guard length >= 0 else { throw ArchiveError.corrupt("negative entry size") }
        var out: FileHandle?
        if !discard {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: destination.path, contents: Data())
            out = try FileHandle(forWritingTo: destination)
        }
        defer { try? out?.close() }
        var crc: UInt32 = 0xFFFF_FFFF
        var remaining = length
        while remaining > 0 {
            try control.check()
            let wanted = Int(min(Int64(256 * 1024), remaining))
            var chunk = handle.readData(ofLength: wanted)
            if chunk.isEmpty { throw ArchiveError.corrupt("unexpected end of file") }
            if let transform { chunk = transform(chunk) }
            crc = CRC32.update(crc, data: chunk)
            try out?.write(contentsOf: chunk)
            remaining -= Int64(chunk.count)
            onChunk(Int64(chunk.count))
        }
        return crc ^ 0xFFFF_FFFF
    }

    /// Raw-deflate inflate stream; optional pre-transform (ZipCrypto).
    @discardableResult
    static func inflateStream(from handle: FileHandle, compressedLength: Int64,
                              expectedSize: Int64, to target: URL,
                              control: ExtractControl,
                              transform: ((Data) -> Data)? = nil,
                              discard: Bool = false) throws -> UInt32 {
        guard compressedLength >= 0 else {
            throw ArchiveError.corrupt("negative compressed size")
        }
        var out: FileHandle?
        if !discard {
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: target.path, contents: Data())
            out = try FileHandle(forWritingTo: target)
        }
        defer { try? out?.close() }
        let spaceCap = freeSpace()
        var written: Int64 = 0
        var crc: UInt32 = 0xFFFF_FFFF
        var writeError: Error?
        let filter = try OutputFilter(.decompress, using: .zlib) { data in
            guard let data, !data.isEmpty else { return }
            do {
                // Zip-bomb / runaway guard: never write far past the
                // declared size, and never past free space (jetsam/disk).
                if expectedSize > 0, written + Int64(data.count) > expectedSize {
                    throw ArchiveError.corrupt("entry expands past declared size")
                }
                if expectedSize == 0, written + Int64(data.count) > spaceCap {
                    throw ArchiveError.corrupt("entry expands past free space (archive bomb?)")
                }
                crc = CRC32.update(crc, data: data)
                try out?.write(contentsOf: data)
                written += Int64(data.count)
            } catch { writeError = error }
        }
        var remaining = compressedLength
        while remaining > 0 {
            try control.check()
            let wanted = Int(min(Int64(256 * 1024), remaining))
            var chunk = handle.readData(ofLength: wanted)
            if chunk.isEmpty { throw ArchiveError.corrupt("unexpected end of compressed data") }
            if let transform { chunk = transform(chunk) }
            try filter.write(chunk)
            remaining -= Int64(chunk.count)
        }
        try filter.finalize()
        if let writeError { throw writeError }
        if expectedSize > 0, written != expectedSize {
            throw ArchiveError.corrupt("size mismatch (\(written) of \(expectedSize) bytes)")
        }
        return crc ^ 0xFFFF_FFFF
    }
}

extension Data {
    // Slice-safe little-endian reads: Data slices (subdata/suffix) have a
    // non-zero startIndex, so self[offset] traps — index from startIndex
    // and bounds-check every read. Malformed archives return 0, not crash.
    private func byte(_ offset: Int) -> UInt8 {
        guard offset >= 0, offset < count else { return 0 }
        return self[startIndex + offset]
    }
    func u16le(_ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= count else { return 0 }
        return UInt16(byte(offset)) | (UInt16(byte(offset + 1)) << 8)
    }
    func u32le(_ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= count else { return 0 }
        return UInt32(byte(offset)) | (UInt32(byte(offset + 1)) << 8)
            | (UInt32(byte(offset + 2)) << 16) | (UInt32(byte(offset + 3)) << 24)
    }
    func u64le(_ offset: Int) -> UInt64 {
        guard offset >= 0, offset + 8 <= count else { return 0 }
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(byte(offset + i)) << (8 * i) }
        return value
    }
}
