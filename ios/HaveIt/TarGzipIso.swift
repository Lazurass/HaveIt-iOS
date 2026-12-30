import Compression
import Foundation

// TAR, GZIP/TAR.GZ, ISO9660 — pure Swift, adapted from Gimme's proven
// extractor and extended with listing + selective extraction for Peek.

private extension FileHandle {
    /// read(upToCount:) throws on I/O error; readData(ofLength:) silently
    /// returns short data, which looks exactly like a truncated archive.
    func readUpTo(_ count: Int) throws -> Data {
        try read(upToCount: count) ?? Data()
    }
}

enum TarEngine {
    private struct RawEntry {
        var name: String
        var size: Int64
        var dataOffset: Int64
        var isDirectory: Bool
    }

    private static func scan(_ archive: URL) throws -> [RawEntry] {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        var entries: [RawEntry] = []
        var offset: Int64 = 0
        var pendingLongName: String?
        var pendingPaxPath: String?
        var pendingPaxSize: Int64?
        let archiveSize = ArchiveEngine.fileSize(archive)
        while offset < archiveSize {
            guard offset >= 0, entries.count <= 2_000_000 else { break }
            try handle.seek(toOffset: UInt64(offset))
            let header = try handle.readUpTo(512)
            if header.count < 512 {
                // Partial trailing block: zero padding is fine, anything
                // else is a truncated header — say so instead of silently
                // listing only the entries before it.
                if header.allSatisfy({ $0 == 0 }) { break }
                throw ArchiveError.corrupt(
                    "truncated TAR header at byte \(offset) — the archive is incomplete")
            }
            if header.allSatisfy({ $0 == 0 }) { break }
            let typeFlag = header[header.startIndex + 156]
            let isMeta = typeFlag == UInt8(ascii: "L")
                || typeFlag == UInt8(ascii: "x") || typeFlag == UInt8(ascii: "g")
            let headerSize = parseSize(header)
            // Pax size= overrides the (possibly truncated/zero) header
            // size field for the following file entry.
            let size = isMeta ? headerSize : (pendingPaxSize ?? headerSize)
            let name = isMeta ? ustarName(header)
                : (pendingPaxPath ?? pendingLongName ?? ustarName(header))
            if !isMeta {
                pendingLongName = nil
                pendingPaxPath = nil
                pendingPaxSize = nil
            }
            guard size >= 0, size <= (Int64(1) << 62) else {
                throw ArchiveError.corrupt("TAR entry size out of range")
            }
            let dataOffset = offset + 512
            guard ArchiveEngine.saturatingAdd(dataOffset, size) <= archiveSize else {
                throw ArchiveError.corrupt(
                    "TAR entry \(name.isEmpty ? "(unnamed)" : name) is truncated — the archive is incomplete")
            }
            switch typeFlag {
            case UInt8(ascii: "L"):
                guard size <= 1024 * 1024 else {
                    throw ArchiveError.corrupt("TAR long-name entry too large")
                }
                try handle.seek(toOffset: UInt64(dataOffset))
                let data = try handle.readUpTo(Int(size))
                pendingLongName = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
            case UInt8(ascii: "x"), UInt8(ascii: "g"):
                guard size <= 1024 * 1024 else {
                    throw ArchiveError.corrupt("TAR pax header too large")
                }
                try handle.seek(toOffset: UInt64(dataOffset))
                let data = try handle.readUpTo(Int(size))
                if typeFlag == UInt8(ascii: "x") {
                    let records = paxRecords(data)
                    if let path = records["path"], !path.isEmpty {
                        pendingPaxPath = path
                    }
                    if let sizeText = records["size"],
                       let paxSize = Int64(sizeText), paxSize >= 0 {
                        pendingPaxSize = paxSize
                    }
                }
            case UInt8(ascii: "5"):
                entries.append(RawEntry(name: name.hasSuffix("/") ? name : name + "/",
                                        size: 0, dataOffset: dataOffset, isDirectory: true))
            case 0, UInt8(ascii: "0"), UInt8(ascii: "7"):
                if !name.isEmpty {
                    entries.append(RawEntry(name: name, size: size,
                                            dataOffset: dataOffset, isDirectory: false))
                }
            default:
                break // symlinks/hardlinks/devices skipped, never created
            }
            let padded = ArchiveEngine.saturatingAdd(size, 511) / 512 * 512
            offset = ArchiveEngine.saturatingAdd(dataOffset, padded)
            if offset <= dataOffset, size > 0 { break } // no-progress guard
        }
        return entries
    }

    static func list(_ archive: URL) throws -> [ArchiveEntry] {
        try scan(archive).map {
            ArchiveEntry(path: $0.name, size: $0.size, compressedSize: $0.size,
                         isDirectory: $0.isDirectory, encrypted: false, crc32: 0)
        }
    }

    static func extract(_ archive: URL, selected: Set<String>?, into destination: URL,
                        control: ExtractControl,
                        progress: @escaping ArchiveEngine.Progress) throws -> Int {
        let entries = try scan(archive).filter { ArchiveEngine.isSelected($0.name, in: selected) }
        let total = max(1, ArchiveEngine.saturatingSum(entries.map { $0.size }))
        var done: Int64 = 0
        var count = 0
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        for entry in entries {
            try control.check()
            progress(Double(done) / Double(total), "TAR · \(entry.name)")
            done = ArchiveEngine.saturatingAdd(done, entry.size)
            guard let target = ArchiveEngine.safeDestination(entryPath: entry.name,
                                                             in: destination) else { continue }
            if entry.isDirectory {
                try FileManager.default.createDirectory(at: target,
                                                        withIntermediateDirectories: true)
                continue
            }
            try handle.seek(toOffset: UInt64(entry.dataOffset))
            _ = try ArchiveEngine.copyStream(from: handle, length: entry.size,
                                             to: target, control: control)
            count += 1
        }
        progress(1, "Done")
        return count
    }

    private static func ustarName(_ header: Data) -> String {
        func field(_ start: Int, _ length: Int) -> String {
            let slice = header.subdata(in: start..<(start + length))
            let bytes = slice.prefix(while: { $0 != 0 })
            return String(data: Data(bytes), encoding: .utf8)
                ?? String(data: Data(bytes), encoding: .isoLatin1) ?? ""
        }
        let name = field(0, 100)
        if header.count >= 512,
           String(data: header.subdata(in: 257..<262), encoding: .ascii) == "ustar" {
            let prefix = field(345, 155)
            if !prefix.isEmpty { return prefix + "/" + name }
        }
        return name
    }

    private static func parseSize(_ header: Data) -> Int64 {
        if header[124] & 0x80 != 0 {
            // Base-256 size: cap the shift so bogus bytes can't overflow.
            var value: Int64 = Int64(header[124] & 0x7F)
            for i in 125..<136 {
                if value > (Int64.max >> 8) { return Int64.max }
                value = (value << 8) | Int64(header[i])
            }
            return value
        }
        let text = String(data: header.subdata(in: 124..<136), encoding: .ascii) ?? ""
        return Int64(text.trimmingCharacters(in: CharacterSet(charactersIn: " \0")),
                     radix: 8) ?? 0
    }

    /// Pax extended-header records: "<length> key=value\n" repeated.
    private static func paxRecords(_ data: Data) -> [String: String] {
        let bytes = [UInt8](data)
        var records: [String: String] = [:]
        var pos = 0
        while pos < bytes.count {
            guard let space = bytes[pos...].firstIndex(of: UInt8(ascii: " ")),
                  let length = Int(String(decoding: bytes[pos..<space], as: UTF8.self)),
                  length > (space - pos) + 1,
                  pos + length <= bytes.count else { break }
            var record = Array(bytes[(space + 1)..<(pos + length)])
            if record.last == UInt8(ascii: "\n") { record.removeLast() }
            if let equals = record.firstIndex(of: UInt8(ascii: "=")) {
                let key = String(decoding: record[..<equals], as: UTF8.self)
                let value = String(decoding: record[(equals + 1)...], as: UTF8.self)
                records[key] = value
            }
            pos += length
        }
        return records
    }
}

enum GzipEngine {
    /// Offset of the deflate payload of the member starting at memberStart.
    private static func payloadOffset(_ handle: FileHandle,
                                      memberStart: Int64) throws -> Int64 {
        try handle.seek(toOffset: UInt64(memberStart))
        let head = try handle.readUpTo(10)
        guard head.count == 10, head[head.startIndex] == 0x1F,
              head[head.startIndex + 1] == 0x8B, head[head.startIndex + 2] == 8 else {
            throw ArchiveError.corrupt("not a gzip file")
        }
        let flags = head[head.startIndex + 3]
        guard flags & 0xE0 == 0 else {
            throw ArchiveError.corrupt("gzip header has reserved flag bits set")
        }
        var offset = memberStart + 10
        func skipBytes(_ count: Int) throws {
            try handle.seek(toOffset: UInt64(offset))
            let data = try handle.readUpTo(count)
            guard data.count == count else {
                throw ArchiveError.corrupt("truncated gzip header")
            }
            offset += Int64(count)
        }
        func skipZeroTerminated() throws {
            while true {
                try handle.seek(toOffset: UInt64(offset))
                let byte = try handle.readUpTo(1)
                guard byte.count == 1 else {
                    throw ArchiveError.corrupt("truncated gzip header")
                }
                offset += 1
                if byte[byte.startIndex] == 0 { break }
            }
        }
        if flags & 0x04 != 0 {
            try handle.seek(toOffset: UInt64(offset))
            let lenData = try handle.readUpTo(2)
            guard lenData.count == 2 else {
                throw ArchiveError.corrupt("truncated gzip header")
            }
            offset += 2
            try skipBytes(Int(lenData.u16le(0)))
        }
        if flags & 0x08 != 0 { try skipZeroTerminated() }
        if flags & 0x10 != 0 { try skipZeroTerminated() }
        if flags & 0x02 != 0 { try skipBytes(2) }
        return offset
    }

    private static func trailer(_ archive: URL, at offset: Int64) throws
        -> (crc: UInt32, isize: UInt32) {
        let data = try ArchiveEngine.readBytes(archive, offset: UInt64(offset), count: 8)
        guard data.count == 8 else {
            throw ArchiveError.corrupt("truncated gzip trailer")
        }
        return (data.u32le(0), data.u32le(4))
    }

    /// Inflate one member payload into segment and verify its trailer
    /// (CRC-32 + ISIZE). Returns false on a trailer mismatch (wrong
    /// candidate boundary / damaged member), throws on cancel/space/IO.
    private static func inflateMember(_ archive: URL, handle: FileHandle,
                                      headerEnd: Int64, trailerOffset: Int64,
                                      to segment: URL,
                                      control: ExtractControl) throws -> Bool {
        let payloadLength = trailerOffset - headerEnd
        guard payloadLength > 0 else { return false }
        try handle.seek(toOffset: UInt64(headerEnd))
        let crc: UInt32
        do {
            crc = try ArchiveEngine.inflateStream(
                from: handle, compressedLength: payloadLength,
                expectedSize: 0, to: segment, control: control)
        } catch let error as ArchiveError {
            if case .corrupt = error { return false }
            throw error
        }
        let stored = try trailer(archive, at: trailerOffset)
        let written = ArchiveEngine.fileSize(segment)
        return crc == stored.crc
            && UInt32(truncatingIfNeeded: written) == stored.isize
    }

    private static func appendFile(_ source: URL, to target: URL,
                                   control: ExtractControl) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        _ = try output.seekToEnd()
        while true {
            try control.check()
            let chunk = try input.readUpTo(256 * 1024)
            if chunk.isEmpty { break }
            try output.write(contentsOf: chunk)
        }
    }

    /// All offsets where a gzip member header might start (1F 8B 08).
    /// Used only on the multi-member path; candidates are proven by
    /// inflating + trailer verification, so false hits inside compressed
    /// data are harmless (just wasted work).
    private static func memberHeaderCandidates(_ handle: FileHandle,
                                               totalSize: Int64,
                                               control: ExtractControl) throws -> [Int64] {
        var positions: [Int64] = []
        var offset: Int64 = 0
        var carry = Data()
        let magic = Data([0x1F, 0x8B, 0x08])
        while offset < totalSize {
            try control.check()
            try handle.seek(toOffset: UInt64(offset))
            let chunk = try handle.readUpTo(256 * 1024)
            if chunk.isEmpty { break }
            let data = carry + chunk
            let base = offset - Int64(carry.count)
            var searchFrom = data.startIndex
            while searchFrom < data.endIndex,
                  let range = data.range(of: magic,
                                         in: searchFrom..<data.endIndex) {
                positions.append(base + Int64(range.lowerBound - data.startIndex))
                guard positions.count <= 200_000 else {
                    throw ArchiveError.corrupt("too many gzip member candidates")
                }
                searchFrom = range.lowerBound + 1
            }
            carry = Data(data.suffix(2))
            offset += Int64(chunk.count)
        }
        return positions
    }

    /// Multi-member gzip (concatenated members, e.g. BGZF): each member
    /// is inflated to a segment, trailer-verified, then appended.
    private static func decompressMultiMember(_ archive: URL, handle: FileHandle,
                                              totalSize: Int64, to target: URL,
                                              control: ExtractControl) throws {
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: target.path, contents: Data()) else {
            throw ArchiveError.io(
                "Couldn't create \(target.lastPathComponent) — the folder may be read-only or the storage is full.")
        }
        let candidates = try memberHeaderCandidates(handle, totalSize: totalSize,
                                                    control: control)
        var memberStart: Int64 = 0
        var memberCount = 0
        var candidateIndex = 0
        while memberStart < totalSize {
            try control.check()
            let headerEnd = try payloadOffset(handle, memberStart: memberStart)
            // Candidate boundaries: a following member header, with this
            // member's 8-byte trailer immediately before it; plus the
            // final-member boundary at EOF. The candidate pointer only
            // moves forward (boundaries increase member by member), so
            // many-member files (BGZF) stay linear.
            while candidateIndex < candidates.count,
                  candidates[candidateIndex] < headerEnd + 10 {
                candidateIndex += 1
            }
            var advanced = false
            var triedFinalBoundary = false
            while !advanced {
                let trailerOffset: Int64
                if candidateIndex < candidates.count {
                    trailerOffset = candidates[candidateIndex] - 8
                    candidateIndex += 1
                } else if !triedFinalBoundary {
                    trailerOffset = totalSize - 8
                    triedFinalBoundary = true
                } else { break }
                guard trailerOffset > headerEnd else { continue }
                let segment = FileManager.default.temporaryDirectory
                    .appendingPathComponent("haveit-gzip-\(UUID().uuidString).part")
                do {
                    if try inflateMember(archive, handle: handle, headerEnd: headerEnd,
                                         trailerOffset: trailerOffset, to: segment,
                                         control: control) {
                        try appendFile(segment, to: target, control: control)
                        memberCount += 1
                        memberStart = trailerOffset + 8
                        advanced = true
                    }
                    try? FileManager.default.removeItem(at: segment)
                } catch {
                    try? FileManager.default.removeItem(at: segment)
                    throw error
                }
            }
            guard advanced else {
                throw ArchiveError.corrupt(
                    "gzip member \(memberCount + 1) failed CRC/size verification")
            }
        }
        guard memberCount > 0 else {
            throw ArchiveError.corrupt("gzip payload missing")
        }
    }

    static func decompress(_ archive: URL, to target: URL, control: ExtractControl) throws {
        var touchedTarget = false
        do {
            let totalSize = ArchiveEngine.fileSize(archive)
            guard totalSize >= 18 else {
                throw ArchiveError.corrupt("gzip file too small")
            }
            let handle = try FileHandle(forReadingFrom: archive)
            defer { try? handle.close() }
            let headerEnd = try payloadOffset(handle, memberStart: 0)
            touchedTarget = totalSize - 8 > headerEnd
            // Fast path: single member — inflate everything up to the
            // final trailer and verify CRC + ISIZE against it.
            var singleError: Error?
            do {
                let segmentOK = try inflateMember(
                    archive, handle: handle, headerEnd: headerEnd,
                    trailerOffset: totalSize - 8, to: target, control: control)
                if segmentOK { return }
                singleError = ArchiveError.corrupt(
                    "gzip CRC/size mismatch — the file is damaged or incomplete")
            } catch let error as ArchiveError {
                switch error {
                case .cancelled, .notEnoughSpace, .io: throw error
                default: singleError = error
                }
            }
            // Single-member verification failed: it may be concatenated
            // members. If that also fails, report the single-member error
            // (the accurate one for an ordinary damaged .gz).
            do {
                try decompressMultiMember(archive, handle: handle,
                                          totalSize: totalSize, to: target,
                                          control: control)
            } catch let error as ArchiveError {
                switch error {
                case .cancelled, .notEnoughSpace, .io: throw error
                default:
                    HaveLog.breadcrumb(
                        "gzip multi-member attempt failed: \(error.localizedDescription)")
                    throw singleError ?? error
                }
            }
        } catch {
            // No partial output left behind (but never delete a
            // pre-existing file we didn't get as far as truncating).
            if touchedTarget { try? FileManager.default.removeItem(at: target) }
            throw ArchiveError.ioFailure(
                error, context: "Couldn't decompress \(archive.lastPathComponent)")
        }
    }

    static func decompressToTemp(_ archive: URL, control: ExtractControl) throws -> URL {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("haveit-\(UUID().uuidString).tar")
        do {
            try decompress(archive, to: temp, control: control)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        return temp
    }

    static func extractSingle(_ archive: URL, into destination: URL,
                              control: ExtractControl,
                              progress: @escaping ArchiveEngine.Progress) throws -> Int {
        var name = archive.lastPathComponent
        if name.lowercased().hasSuffix(".gz") { name = String(name.dropLast(3)) }
        if name.isEmpty { name = "extracted" }
        guard let target = ArchiveEngine.safeDestination(entryPath: name, in: destination) else {
            throw ArchiveError.corrupt("bad output filename")
        }
        progress(nil, "GZIP · \(name)")
        try decompress(archive, to: target, control: control)
        progress(1, "Done")
        return 1
    }
}

enum IsoEngine {
    private struct DirRecord {
        var extent: Int64
        var size: Int64
        var isDirectory: Bool
        var isMultiExtent: Bool
        var name: String
    }
    private static let sectorSize: Int64 = 2048

    private static func collect(_ archive: URL, control: ExtractControl)
        throws -> [(path: String, extents: [(extent: Int64, size: Int64)])] {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        var primaryRoot: Data?
        var jolietRoot: Data?
        var sector: Int64 = 16
        while sector < 64 {
            try handle.seek(toOffset: UInt64(sector * sectorSize))
            let descriptor = try handle.readUpTo(Int(sectorSize))
            guard descriptor.count == Int(sectorSize),
                  descriptor.subdata(in: 1..<6) == Data("CD001".utf8) else { break }
            let type = descriptor[0]
            if type == 255 { break }
            if type == 1, primaryRoot == nil {
                primaryRoot = descriptor.subdata(in: 156..<190)
            }
            if type == 2 {
                let escapes = descriptor.subdata(in: 88..<120)
                if escapes.range(of: Data([0x25, 0x2F, 0x40])) != nil
                    || escapes.range(of: Data([0x25, 0x2F, 0x43])) != nil
                    || escapes.range(of: Data([0x25, 0x2F, 0x45])) != nil {
                    jolietRoot = descriptor.subdata(in: 156..<190)
                }
            }
            sector += 1
        }
        let isJoliet = jolietRoot != nil
        guard let rootData = jolietRoot ?? primaryRoot,
              let root = parseRecord(rootData, isJoliet: isJoliet) else {
            throw ArchiveError.unsupported(
                "No ISO9660/Joliet filesystem found (UDF-only ISOs aren't supported).")
        }
        var files: [(path: String, extents: [(extent: Int64, size: Int64)])] = []
        var visited: Set<Int64> = []
        var fileCount = 0
        try walk(handle: handle, record: root, prefix: "", isJoliet: isJoliet,
                 depth: 0, control: control, visited: &visited,
                 fileCount: &fileCount) { path, extents in
            files.append((path, extents))
        }
        return files
    }

    static func list(_ archive: URL) throws -> [ArchiveEntry] {
        try collect(archive, control: ExtractControl()).map { file in
            ArchiveEntry(path: file.path,
                         size: ArchiveEngine.saturatingSum(file.extents.map { $0.size }),
                         compressedSize: ArchiveEngine.saturatingSum(file.extents.map { $0.size }),
                         isDirectory: false, encrypted: false, crc32: 0)
        }
    }

    static func extract(_ archive: URL, selected: Set<String>?, into destination: URL,
                        control: ExtractControl,
                        progress: @escaping ArchiveEngine.Progress) throws -> Int {
        let files = try collect(archive, control: control)
            .filter { ArchiveEngine.isSelected($0.path, in: selected) }
        let total = max(1, ArchiveEngine.saturatingSum(
            files.flatMap { $0.extents.map { $0.size } }))
        var copied: Int64 = 0
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        for file in files {
            try control.check()
            progress(Double(copied) / Double(total), "ISO · \(file.path)")
            guard let target = ArchiveEngine.safeDestination(entryPath: file.path,
                                                             in: destination) else { continue }
            var out: FileHandle?
            var createdFile = false
            do {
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
                for extent in file.extents {
                    try handle.seek(toOffset: UInt64(extent.extent * sectorSize))
                    var remaining = extent.size
                    while remaining > 0 {
                        try control.check()
                        let wanted = Int(min(Int64(256 * 1024), remaining))
                        let chunk = try handle.readUpTo(wanted)
                        if chunk.isEmpty {
                            throw ArchiveError.corrupt("unexpected end of ISO image")
                        }
                        try out?.write(contentsOf: chunk)
                        remaining -= Int64(chunk.count)
                        copied = ArchiveEngine.saturatingAdd(copied, Int64(chunk.count))
                    }
                }
                try out?.close()
                out = nil
            } catch {
                try? out?.close()
                if createdFile { try? FileManager.default.removeItem(at: target) }
                throw ArchiveError.ioFailure(
                    error, context: "Couldn't write \(target.lastPathComponent)",
                    needed: ArchiveEngine.saturatingSum(file.extents.map { $0.size }))
            }
        }
        progress(1, "Done")
        return files.count
    }

    private static func walk(handle: FileHandle, record: DirRecord, prefix: String,
                             isJoliet: Bool, depth: Int, control: ExtractControl,
                             visited: inout Set<Int64>, fileCount: inout Int,
                             onFile: (String, [(extent: Int64, size: Int64)]) -> Void) throws {
        guard depth < 32, record.extent >= 0, record.size >= 0,
              record.size <= 8 * 1024 * 1024,
              !visited.contains(record.extent), fileCount < 2_000_000
        else { return }
        visited.insert(record.extent)
        try control.check()
        try handle.seek(toOffset: UInt64(record.extent * sectorSize))
        let data = try handle.readUpTo(Int(record.size))
        var pos = 0
        var pendingMulti: (name: String, extents: [(Int64, Int64)])?
        func flushMulti() {
            if let pending = pendingMulti {
                fileCount += 1
                onFile(prefix.isEmpty ? pending.name : prefix + "/" + pending.name,
                       pending.extents.map { (extent: $0.0, size: $0.1) })
                pendingMulti = nil
            }
        }
        while pos < data.count {
            let length = Int(data[pos])
            if length == 0 {
                let nextSector = ((pos / Int(sectorSize)) + 1) * Int(sectorSize)
                if nextSector <= pos { break }
                pos = nextSector
                continue
            }
            guard pos + length <= data.count, length >= 34 else { break }
            let slice = data.subdata(in: pos..<(pos + length))
            pos += length
            guard let child = parseRecord(slice, isJoliet: isJoliet) else { continue }
            if child.name == "." || child.name == ".." { continue }
            if child.name.lowercased().hasSuffix(".img"), prefix.isEmpty,
               child.name.lowercased().contains("boot") { continue }
            if child.isDirectory {
                flushMulti()
                let childPrefix = prefix.isEmpty ? child.name : prefix + "/" + child.name
                try walk(handle: handle, record: child, prefix: childPrefix,
                         isJoliet: isJoliet, depth: depth + 1,
                         control: control, visited: &visited,
                         fileCount: &fileCount, onFile: onFile)
            } else if child.isMultiExtent {
                if var pending = pendingMulti, pending.name == child.name {
                    pending.extents.append((child.extent, child.size))
                    pendingMulti = pending
                } else {
                    flushMulti()
                    pendingMulti = (child.name, [(child.extent, child.size)])
                }
            } else {
                if var pending = pendingMulti, pending.name == child.name {
                    pending.extents.append((child.extent, child.size))
                    pendingMulti = pending
                    flushMulti()
                } else {
                    flushMulti()
                    fileCount += 1
                    onFile(prefix.isEmpty ? child.name : prefix + "/" + child.name,
                           [(extent: child.extent, size: child.size)])
                }
            }
        }
        flushMulti()
    }

    private static func parseRecord(_ data: Data, isJoliet: Bool) -> DirRecord? {
        guard data.count >= 34 else { return nil }
        let length = Int(data[0])
        guard length >= 34, length <= data.count else { return nil }
        let extent = Int64(data.u32le(2))
        let size = Int64(data.u32le(10))
        let flags = data[25]
        let nameLength = Int(data[32])
        guard 33 + nameLength <= length else { return nil }
        let nameData = data.subdata(in: 33..<(33 + nameLength))
        var name: String
        if nameLength == 1, nameData[0] == 0 {
            name = "."
        } else if nameLength == 1, nameData[0] == 1 {
            name = ".."
        } else if isJoliet {
            name = String(data: nameData, encoding: .utf16BigEndian) ?? ""
        } else {
            name = String(data: nameData, encoding: .ascii)
                ?? String(data: nameData, encoding: .isoLatin1) ?? ""
            if let rockRidge = rockRidgeName(data, nameLength: nameLength) {
                name = rockRidge
            } else {
                if let semi = name.firstIndex(of: ";") {
                    name = String(name[..<semi])
                }
                if name.hasSuffix(".") { name.removeLast() }
            }
        }
        if !isJoliet, name != ".", name != "..",
           let semi = name.firstIndex(of: ";") {
            name = String(name[..<semi])
        }
        return DirRecord(extent: extent, size: size,
                         isDirectory: flags & 0x02 != 0,
                         isMultiExtent: flags & 0x80 != 0, name: name)
    }

    private static func rockRidgeName(_ data: Data, nameLength: Int) -> String? {
        var pos = 33 + nameLength
        if nameLength % 2 == 0 { pos += 1 }
        let length = Int(data[0])
        var assembled = ""
        var found = false
        while pos + 4 <= length {
            let signature = String(data: data.subdata(in: pos..<(pos + 2)),
                                   encoding: .ascii) ?? ""
            let entryLength = Int(data[pos + 2])
            guard entryLength >= 4, pos + entryLength <= length else { break }
            if signature == "NM", entryLength > 5 {
                let componentFlags = data[pos + 4]
                if componentFlags & 0x06 == 0 {
                    let bytes = data.subdata(in: (pos + 5)..<(pos + entryLength))
                    assembled += String(data: bytes, encoding: .utf8)
                        ?? String(data: bytes, encoding: .isoLatin1) ?? ""
                    found = true
                    if componentFlags & 0x01 == 0 { break }
                }
            }
            if signature == "ST" { break }
            pos += entryLength
        }
        return found && !assembled.isEmpty ? assembled : nil
    }
}
