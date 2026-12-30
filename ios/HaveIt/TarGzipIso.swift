import Compression
import Foundation

// TAR, GZIP/TAR.GZ, ISO9660 — pure Swift, adapted from Gimme's proven
// extractor and extended with listing + selective extraction for Peek.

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
        let archiveSize = ArchiveEngine.fileSize(archive)
        while true {
            guard offset >= 0, offset < archiveSize, entries.count <= 2_000_000 else { break }
            try handle.seek(toOffset: UInt64(offset))
            let header = handle.readData(ofLength: 512)
            if header.count < 512 { break }
            if header.allSatisfy({ $0 == 0 }) { break }
            let name = pendingPaxPath ?? pendingLongName ?? ustarName(header)
            pendingLongName = nil
            pendingPaxPath = nil
            let size = parseSize(header)
            guard size >= 0, size <= (Int64(1) << 62) else {
                throw ArchiveError.corrupt("TAR entry size out of range")
            }
            let typeFlag = header[156]
            let dataOffset = offset + 512
            switch typeFlag {
            case UInt8(ascii: "L"):
                guard size <= 1024 * 1024 else {
                    throw ArchiveError.corrupt("TAR long-name entry too large")
                }
                try handle.seek(toOffset: UInt64(dataOffset))
                let data = handle.readData(ofLength: Int(size))
                pendingLongName = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
            case UInt8(ascii: "x"), UInt8(ascii: "g"):
                guard size <= 1024 * 1024 else {
                    throw ArchiveError.corrupt("TAR pax header too large")
                }
                try handle.seek(toOffset: UInt64(dataOffset))
                let data = handle.readData(ofLength: Int(size))
                if typeFlag == UInt8(ascii: "x") { pendingPaxPath = paxPath(data) }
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

    private static func paxPath(_ data: Data) -> String? {
        var pos = 0
        while pos < data.count {
            guard let space = data[pos...].firstIndex(of: UInt8(ascii: " ")),
                  let length = Int(String(data: data[pos..<space], encoding: .ascii) ?? ""),
                  length > (space - pos) + 1,
                  pos + length <= data.count else { return nil }
            let record = data[(space + 1)..<(pos + length)]
            if let text = String(data: Data(record), encoding: .utf8),
               text.hasPrefix("path=") {
                return String(text.dropFirst(5))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
            }
            pos += length
        }
        return nil
    }
}

enum GzipEngine {
    private static func payloadOffset(_ handle: FileHandle) throws -> Int64 {
        try handle.seek(toOffset: 0)
        let head = handle.readData(ofLength: 10)
        guard head.count == 10, head[0] == 0x1F, head[1] == 0x8B, head[2] == 8 else {
            throw ArchiveError.corrupt("not a gzip file")
        }
        let flags = head[3]
        var offset: Int64 = 10
        func skipBytes(_ count: Int) throws {
            try handle.seek(toOffset: UInt64(offset))
            let data = handle.readData(ofLength: count)
            guard data.count == count else { throw ArchiveError.corrupt("truncated gzip header") }
            offset += Int64(count)
        }
        func skipZeroTerminated() throws {
            while true {
                try handle.seek(toOffset: UInt64(offset))
                let byte = handle.readData(ofLength: 1)
                guard byte.count == 1 else { throw ArchiveError.corrupt("truncated gzip header") }
                offset += 1
                if byte[0] == 0 { break }
            }
        }
        if flags & 0x04 != 0 {
            try handle.seek(toOffset: UInt64(offset))
            let lenData = handle.readData(ofLength: 2)
            guard lenData.count == 2 else { throw ArchiveError.corrupt("truncated gzip header") }
            offset += 2
            try skipBytes(Int(lenData.u16le(0)))
        }
        if flags & 0x08 != 0 { try skipZeroTerminated() }
        if flags & 0x10 != 0 { try skipZeroTerminated() }
        if flags & 0x02 != 0 { try skipBytes(2) }
        return offset
    }

    static func decompress(_ archive: URL, to target: URL, control: ExtractControl) throws {
        let totalSize = ArchiveEngine.fileSize(archive)
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        let start = try payloadOffset(handle)
        let payloadLength = totalSize - start - 8
        guard payloadLength > 0 else { throw ArchiveError.corrupt("gzip payload missing") }
        try handle.seek(toOffset: UInt64(start))
        _ = try ArchiveEngine.inflateStream(from: handle, compressedLength: payloadLength,
                                            expectedSize: 0, to: target, control: control)
    }

    static func decompressToTemp(_ archive: URL, control: ExtractControl) throws -> URL {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("haveit-\(UUID().uuidString).tar")
        try decompress(archive, to: temp, control: control)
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
            let descriptor = handle.readData(ofLength: Int(sectorSize))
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
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: target.path, contents: Data())
            let out = try FileHandle(forWritingTo: target)
            for extent in file.extents {
                try handle.seek(toOffset: UInt64(extent.extent * sectorSize))
                var remaining = extent.size
                while remaining > 0 {
                    try control.check()
                    let wanted = Int(min(Int64(256 * 1024), remaining))
                    let chunk = handle.readData(ofLength: wanted)
                    if chunk.isEmpty {
                        try? out.close()
                        throw ArchiveError.corrupt("unexpected end of ISO image")
                    }
                    try out.write(contentsOf: chunk)
                    remaining -= Int64(chunk.count)
                    copied = ArchiveEngine.saturatingAdd(copied, Int64(chunk.count))
                }
            }
            try? out.close()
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
        let data = handle.readData(ofLength: Int(record.size))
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
