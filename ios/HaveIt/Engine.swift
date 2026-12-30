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
    /// Plain-language file-system failure (permission, missing file, …).
    case io(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let message): return message
        case .corrupt(let message): return "Archive looks damaged: \(message). Try Doctor."
        case .encrypted: return "This archive is password-protected."
        case .wrongPassword: return "Wrong password."
        case .cancelled: return "Cancelled."
        case .io(let message): return message
        case .notEnoughSpace(let needed, let free):
            let neededText = needed > 0
                ? "needs \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)), "
                : ""
            return "Not enough free space: \(neededText)only \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free. Try Storage Saver or extract fewer files."
        }
    }

    /// Human message for any error: ArchiveError as-is, common Cocoa/POSIX
    /// codes in plain words, never "The operation couldn't be completed.
    /// (NSCocoaErrorDomain error 640.)" style text.
    static func humanMessage(for error: Error) -> String {
        if let archiveError = error as? ArchiveError {
            return archiveError.errorDescription ?? "Something went wrong."
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case 640: // NSFileWriteOutOfSpaceError
                return "Not enough free space on this iPhone. Free up space (Storage Saver helps) and try again."
            case 257, 513: // read/write no-permission
                return "HaveIt doesn't have permission to access that file. Pick it again from Files and try again."
            case 260, 4: // no such file
                return "That file is no longer there — it may have been moved or deleted. Pick it again."
            case 516: // file exists
                return "A file with that name already exists there."
            case 642: // volume read-only
                return "That location is read-only, so HaveIt can't write there."
            case 256, 512: // read/write unknown
                return "The file couldn't be read or written — it may be damaged or the storage is full."
            default: break
            }
        }
        if nsError.domain == NSPOSIXErrorDomain {
            switch nsError.code {
            case 28: // ENOSPC
                return "Not enough free space on this iPhone. Free up space (Storage Saver helps) and try again."
            case 13, 1: // EACCES / EPERM
                return "HaveIt doesn't have permission to access that file. Pick it again from Files and try again."
            case 2: // ENOENT
                return "That file is no longer there — it may have been moved or deleted. Pick it again."
            case 17: // EEXIST
                return "A file with that name already exists there."
            case 30: // EROFS
                return "That location is read-only, so HaveIt can't write there."
            case 5: // EIO
                return "Storage read/write failed — the file may be damaged or the storage is full."
            default: break
            }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            let under = underlying as NSError
            if under.domain != nsError.domain || under.code != nsError.code {
                return humanMessage(for: underlying)
            }
        }
        let description = nsError.localizedDescription
        return description.isEmpty ? "Something went wrong." : description
    }

    /// Wrap a file-system error with context; ENOSPC becomes
    /// .notEnoughSpace, ArchiveErrors pass through untouched.
    static func ioFailure(_ error: Error, context: String,
                          needed: Int64 = 0) -> ArchiveError {
        if let archiveError = error as? ArchiveError { return archiveError }
        let nsError = error as NSError
        let outOfSpace = (nsError.domain == NSPOSIXErrorDomain && nsError.code == 28)
            || (nsError.domain == NSCocoaErrorDomain && nsError.code == 640)
        if outOfSpace {
            return .notEnoughSpace(needed: needed, free: ArchiveEngine.freeSpace())
        }
        return .io("\(context): \(humanMessage(for: error))")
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
    private static let tables: [[UInt32]] = {
        var all = [table]
        for k in 1..<8 {
            all.append((0..<256).map { i in
                let c = all[k - 1][i]
                return table[Int(c & 0xFF)] ^ (c >> 8)
            })
        }
        return all
    }()
    static func update(_ crc: UInt32, data: Data) -> UInt32 {
        // Slicing-by-8: byte-at-a-time CRC over a multi-GB entry was a
        // real extract bottleneck on device.
        var c = crc
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var i = 0
            while i + 8 <= bytes.count {
                let v = c ^ (UInt32(bytes[i]) | (UInt32(bytes[i + 1]) << 8)
                    | (UInt32(bytes[i + 2]) << 16) | (UInt32(bytes[i + 3]) << 24))
                c = tables[7][Int(v & 0xFF)] ^ tables[6][Int((v >> 8) & 0xFF)]
                    ^ tables[5][Int((v >> 16) & 0xFF)] ^ tables[4][Int(v >> 24)]
                    ^ tables[3][Int(bytes[i + 4])] ^ tables[2][Int(bytes[i + 5])]
                    ^ tables[1][Int(bytes[i + 6])] ^ tables[0][Int(bytes[i + 7])]
                i += 8
            }
            while i < bytes.count {
                c = updateRaw(c, byte: bytes[i])
                i += 1
            }
        }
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
        // Split-archive part (.001/.002/…): even when part 1 sniffs as a
        // real archive, extracting it alone yields a truncated file.
        if ext.count == 3, ext.allSatisfy({ $0.isNumber }),
           let part = Int(ext), part >= 1 {
            throw ArchiveError.unsupported(
                "This is part .\(ext) of a split archive, so it can't be extracted on its own. Use Tools → Join parts: pick every part (.001, .002, …), join them into one file, then extract that.")
        }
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
        case .zip:
            let zipEntries = try ZipEngine.entries(archive)
            // Password supplied + encrypted entries: prove it now (smallest
            // encrypted entry, full CRC/AES-auth verify) so a wrong password
            // fails at the prompt, not halfway through extraction. Only a
            // wrong-password verdict blocks listing; a damaged/unsupported
            // probe entry is logged and listing still succeeds.
            if let password, !password.isEmpty,
               let probe = zipEntries
                   .filter({ $0.encrypted && !$0.isDirectory
                             && ($0.method == 0 || $0.method == 8 || $0.method == 99) })
                   .min(by: { $0.compressedSize < $1.compressedSize }),
               // Don't decompress a huge entry just to list: past the cap
               // the password is proven at extraction instead.
               probe.compressedSize <= 64 * 1024 * 1024 {
                do {
                    let handle = try FileHandle(forReadingFrom: archive)
                    defer { try? handle.close() }
                    try ZipEngine.verifyEntry(probe, handle: handle,
                                              password: password,
                                              control: ExtractControl())
                } catch let error as ArchiveError {
                    if case .wrongPassword = error { throw error }
                    HaveLog.breadcrumb("zip password probe inconclusive: \(error.localizedDescription)")
                } catch {
                    HaveLog.breadcrumb("zip password probe inconclusive: \(ArchiveError.humanMessage(for: error))")
                }
            }
            return (format, zipEntries.map { $0.archiveEntry })
        case .tar: return (format, try TarEngine.list(archive))
        case .gzip:
            var name = archive.lastPathComponent
            if name.lowercased().hasSuffix(".gz") { name = String(name.dropLast(3)) }
            return (format, [ArchiveEntry(path: name.isEmpty ? "extracted" : name,
                                           size: gzipUncompressedSize(archive),
                                           compressedSize: fileSize(archive),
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

    /// Uncompressed size from the gzip ISIZE trailer (last 4 bytes).
    /// Caveat: ISIZE is modulo 2^32 and, for multi-member files, covers
    /// only the last member — good enough for listing/free-space checks.
    static func gzipUncompressedSize(_ archive: URL) -> Int64 {
        let size = fileSize(archive)
        guard size >= 18,
              let trailer = try? readBytes(archive, offset: UInt64(size - 8), count: 8),
              trailer.count == 8 else { return 0 }
        return Int64(trailer.u32le(4))
    }

    /// Sum of selected uncompressed sizes when listing is cheap (header
    /// scan only). Formats whose listing decompresses (TAR.GZ/BZ2/XZ, DEB)
    /// or whose size is unknown (BZ2) return nil — no pre-check, the
    /// streaming writers still map ENOSPC to .notEnoughSpace.
    private static func knownSelectedSize(_ archive: URL, format: ArchiveFormat,
                                          selected: Set<String>?,
                                          password: String?,
                                          destination: URL) -> Int64? {
        let entries: [ArchiveEntry]?
        switch format {
        case .zip: entries = (try? ZipEngine.entries(archive))?.map { $0.archiveEntry }
        case .tar: entries = try? TarEngine.list(archive)
        case .iso: entries = try? IsoEngine.list(archive)
        case .ar: entries = try? ArEngine.list(archive)
        case .rar: entries = try? RarEngine.list(archive, password: password)
        case .sevenZ, .xz:
            entries = try? SevenZipEngine.list(archive, format: format, password: password)
        case .gzip: return gzipUncompressedSize(archive)
        case .tarGzip, .tarBzip2, .tarXz, .bzip2, .deb: return nil
        }
        guard let entries else { return nil }
        return saturatingSum(entries.lazy
            .filter { !$0.isDirectory && $0.size > 0
                      && isSelected($0.path, in: selected)
                      && safeDestination(entryPath: $0.path, in: destination) != nil }
            .map { $0.size })
    }

    /// Extract all (selected == nil) or selected entry paths into destination.
    @discardableResult
    static func extract(_ archive: URL, selected: Set<String>?, into destination: URL,
                        password: String?, control: ExtractControl,
                        progress: @escaping Progress) throws -> Int {
        let format = try detectFormat(archive)
        HaveLog.breadcrumb("extract \(archive.lastPathComponent) format=\(format.rawValue) size=\(fileSize(archive)) selected=\(selected?.count.description ?? "all") -> \(destination.lastPathComponent)")
        if let needed = knownSelectedSize(archive, format: format, selected: selected,
                                          password: password, destination: destination),
           needed > 0 {
            let free = freeSpace()
            if needed > free {
                throw ArchiveError.notEnoughSpace(needed: needed, free: free)
            }
        }
        do {
            try FileManager.default.createDirectory(at: destination,
                                                    withIntermediateDirectories: true)
        } catch {
            throw ArchiveError.ioFailure(error, context: "Couldn't create the extraction folder")
        }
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
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            throw ArchiveError.ioFailure(error, context: "Couldn't create a temporary folder")
        }
        do {
            let count = try extract(archive, selected: [entry.path], into: dir,
                                    password: password, control: control,
                                    progress: progress)
            guard count > 0, let target = safeDestination(entryPath: entry.path, in: dir),
                  FileManager.default.fileExists(atPath: target.path) else {
                throw ArchiveError.corrupt("could not read \(entry.name) from the archive")
            }
            return target
        } catch {
            // Never leak the peek temp dir on failure/cancel.
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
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
        guard !components.isEmpty else { return nil }
        // __MACOSX folder itself is allowed (some archives keep real files
        // under it), but AppleDouble metadata (__MACOSX/._*) is refused.
        for index in components.indices.dropLast()
        where components[index] == "__MACOSX"
            && components[index + 1].hasPrefix("._") {
            return nil
        }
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
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: offset)
            // read(upToCount:) throws on I/O error instead of silently
            // returning short/empty data like readData(ofLength:).
            return try handle.read(upToCount: count) ?? Data()
        } catch let error as ArchiveError {
            throw error
        } catch {
            throw ArchiveError.ioFailure(error, context: "Couldn't read \(url.lastPathComponent)")
        }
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
                           transform: ((Data) throws -> Data)? = nil,
                           discard: Bool = false,
                           onChunk: (Int64) -> Void = { _ in }) throws -> UInt32 {
        guard length >= 0 else { throw ArchiveError.corrupt("negative entry size") }
        if !discard, length >= 1024 * 1024 {
            let free = freeSpace()
            if length > free {
                throw ArchiveError.notEnoughSpace(needed: length, free: free)
            }
        }
        var out: FileHandle?
        var createdFile = false
        do {
            if !discard {
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                guard FileManager.default.createFile(atPath: destination.path,
                                                     contents: Data()) else {
                    throw ArchiveError.io(
                        "Couldn't create \(destination.lastPathComponent) — the folder may be read-only or the storage is full.")
                }
                createdFile = true
                out = try FileHandle(forWritingTo: destination)
            }
            var crc: UInt32 = 0xFFFF_FFFF
            var remaining = length
            while remaining > 0 {
                try control.check()
                let wanted = Int(min(Int64(256 * 1024), remaining))
                guard let raw = try handle.read(upToCount: wanted), !raw.isEmpty else {
                    throw ArchiveError.corrupt("unexpected end of file")
                }
                let inputCount = Int64(raw.count)
                let chunk = try transform?(raw) ?? raw
                crc = CRC32.update(crc, data: chunk)
                try out?.write(contentsOf: chunk)
                remaining -= inputCount
                onChunk(inputCount)
            }
            try out?.close()
            out = nil
            return crc ^ 0xFFFF_FFFF
        } catch {
            try? out?.close()
            // Delete the partial file we created/truncated; a pre-existing
            // file we never touched (folder creation failed) stays.
            if createdFile { try? FileManager.default.removeItem(at: destination) }
            throw ArchiveError.ioFailure(
                error, context: "Couldn't write \(destination.lastPathComponent)",
                needed: length)
        }
    }

    /// Raw-deflate inflate stream; optional pre-transform (ZipCrypto/AES).
    @discardableResult
    static func inflateStream(from handle: FileHandle, compressedLength: Int64,
                              expectedSize: Int64, to target: URL,
                              control: ExtractControl,
                              transform: ((Data) throws -> Data)? = nil,
                              discard: Bool = false,
                              onChunk: (Int64) -> Void = { _ in }) throws -> UInt32 {
        guard compressedLength >= 0 else {
            throw ArchiveError.corrupt("negative compressed size")
        }
        if !discard, expectedSize >= 1024 * 1024 {
            let free = freeSpace()
            if expectedSize > free {
                throw ArchiveError.notEnoughSpace(needed: expectedSize, free: free)
            }
        }
        var out: FileHandle?
        var createdFile = false
        var written: Int64 = 0
        do {
            if !discard {
                try FileManager.default.createDirectory(
                    at: target.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                guard FileManager.default.createFile(atPath: target.path,
                                                     contents: Data()) else {
                    throw ArchiveError.io(
                        "Couldn't create \(target.lastPathComponent) — the folder may be read-only or the storage is full.")
                }
                createdFile = true
                out = try FileHandle(forWritingTo: target)
            }
            let spaceCap = freeSpace()
            var crc: UInt32 = 0xFFFF_FFFF
            var writeError: Error?
            let filter = try OutputFilter(.decompress, using: .zlib) { data in
                guard let data, !data.isEmpty, writeError == nil else { return }
                do {
                    // Zip-bomb / runaway guard: never write past the
                    // declared size, and (when writing) never past free
                    // space. Discard/verify mode writes nothing, so the
                    // space cap doesn't apply there.
                    if expectedSize > 0, written + Int64(data.count) > expectedSize {
                        throw ArchiveError.corrupt("entry expands past declared size")
                    }
                    if expectedSize == 0, !discard,
                       written + Int64(data.count) > spaceCap {
                        throw ArchiveError.notEnoughSpace(
                            needed: written + Int64(data.count), free: spaceCap)
                    }
                    crc = CRC32.update(crc, data: data)
                    try out?.write(contentsOf: data)
                    written += Int64(data.count)
                } catch { writeError = error }
            }
            var remaining = compressedLength
            while remaining > 0 {
                try control.check()
                if let writeError { throw writeError }
                let wanted = Int(min(Int64(256 * 1024), remaining))
                guard let raw = try handle.read(upToCount: wanted), !raw.isEmpty else {
                    throw ArchiveError.corrupt("unexpected end of compressed data")
                }
                let inputCount = Int64(raw.count)
                let chunk = try transform?(raw) ?? raw
                try filter.write(chunk)
                remaining -= inputCount
                onChunk(inputCount)
            }
            try filter.finalize()
            if let writeError { throw writeError }
            if expectedSize > 0, written != expectedSize {
                throw ArchiveError.corrupt(
                    "size mismatch (\(written) of \(expectedSize) bytes)")
            }
            try out?.close()
            out = nil
            return crc ^ 0xFFFF_FFFF
        } catch {
            try? out?.close()
            if createdFile { try? FileManager.default.removeItem(at: target) }
            // Compression-framework failures mean damaged deflate data, not
            // an I/O problem — say so instead of blaming the write.
            let nsError = error as NSError
            if !(error is ArchiveError),
               nsError.domain != NSPOSIXErrorDomain,
               nsError.domain != NSCocoaErrorDomain {
                throw ArchiveError.corrupt(
                    "compressed data could not be decompressed (\(ArchiveError.humanMessage(for: error)))")
            }
            throw ArchiveError.ioFailure(
                error, context: "Couldn't write \(target.lastPathComponent)",
                needed: expectedSize > 0 ? expectedSize : written)
        }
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
