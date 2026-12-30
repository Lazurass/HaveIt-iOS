import Foundation

// AR archives (.a / .ar) and Debian packages (.deb = ar container with
// debian-binary + control.tar.* + data.tar.*). Pure Swift, defensive:
// malformed headers throw, never trap. DEB listing/extraction shows the
// data.tar payload (gz/xz/bz2/plain); zst payload says so honestly.

enum ArEngine {
    struct Member {
        var name: String
        var size: Int64
        var dataOffset: Int64
    }

    static func members(_ archive: URL) throws -> [Member] {
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        let magic = try handle.read(upToCount: 8) ?? Data()
        guard magic == Data("!<arch>\n".utf8) else {
            throw ArchiveError.corrupt("not an ar archive")
        }
        let fileSize = ArchiveEngine.fileSize(archive)
        var offset: Int64 = 8
        var result: [Member] = []
        var stringTable = Data()
        while offset < fileSize, result.count <= 100_000 {
            // Trailing zero/newline padding is fine; a partial header is
            // a truncated archive, not a clean end of members.
            if fileSize - offset < 60 {
                try handle.seek(toOffset: UInt64(offset))
                let tail = try handle.read(upToCount: Int(fileSize - offset)) ?? Data()
                if tail.allSatisfy({ $0 == 0 || $0 == 0x0A }) { break }
                throw ArchiveError.corrupt(
                    "truncated ar member header at byte \(offset) — the archive is incomplete")
            }
            try handle.seek(toOffset: UInt64(offset))
            let header = try handle.read(upToCount: 60) ?? Data()
            guard header.count == 60,
                  header[header.startIndex + 58] == 0x60, // `
                  header[header.startIndex + 59] == 0x0A // \n
            else {
                if header.allSatisfy({ $0 == 0 || $0 == 0x0A }) { break }
                throw ArchiveError.corrupt(
                    "damaged ar member header at byte \(offset) — the archive is incomplete")
            }
            func field(_ start: Int, _ length: Int) -> String {
                let slice = header.subdata(
                    in: (header.startIndex + start)..<(header.startIndex + start + length))
                return String(data: slice, encoding: .ascii)?
                    .trimmingCharacters(in: .whitespaces) ?? ""
            }
            var name = field(0, 16)
            guard let size = Int64(field(48, 10)), size >= 0,
                  offset + 60 + size <= fileSize else {
                throw ArchiveError.corrupt("ar member size out of bounds")
            }
            var dataOffset = offset + 60
            var dataSize = size
            if name == "//" {
                // GNU long-name string table.
                try handle.seek(toOffset: UInt64(dataOffset))
                stringTable = try handle.read(
                    upToCount: Int(min(size, 16 * 1024 * 1024))) ?? Data()
            } else if name.hasPrefix("#1/"), let nameLength = Int64(name.dropFirst(3)),
                      nameLength > 0, nameLength <= size, nameLength <= 4096 {
                // BSD long name stored at the start of the data.
                try handle.seek(toOffset: UInt64(dataOffset))
                let nameData = try handle.read(upToCount: Int(nameLength)) ?? Data()
                guard nameData.count == Int(nameLength) else {
                    throw ArchiveError.corrupt("truncated ar member name")
                }
                name = String(data: nameData, encoding: .utf8)?
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0")) ?? name
                dataOffset += nameLength
                dataSize -= nameLength
            } else if name.hasPrefix("/"), let tableOffset = Int(name.dropFirst()),
                      tableOffset >= 0, tableOffset < stringTable.count {
                let tail = stringTable.subdata(
                    in: (stringTable.startIndex + tableOffset)..<stringTable.endIndex)
                let end = tail.firstIndex(of: UInt8(ascii: "/"))
                    ?? tail.firstIndex(of: UInt8(ascii: "\n")) ?? tail.endIndex
                name = String(data: tail[tail.startIndex..<end], encoding: .utf8) ?? name
            } else if name.hasSuffix("/") {
                name = String(name.dropLast())
            }
            if name != "//", name != "/" {
                result.append(Member(name: name, size: dataSize, dataOffset: dataOffset))
            }
            offset += 60 + size + (size % 2)
        }
        guard !result.isEmpty else {
            throw ArchiveError.corrupt("no members found in ar archive")
        }
        return result
    }

    static func list(_ archive: URL) throws -> [ArchiveEntry] {
        try members(archive).map {
            ArchiveEntry(path: $0.name, size: $0.size, compressedSize: $0.size,
                         isDirectory: false, encrypted: false, crc32: 0)
        }
    }

    static func extract(_ archive: URL, selected: Set<String>?,
                        into destination: URL, control: ExtractControl,
                        progress: @escaping ArchiveEngine.Progress) throws -> Int {
        let wanted = try members(archive)
            .filter { ArchiveEngine.isSelected($0.name, in: selected) }
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        var count = 0
        for (index, member) in wanted.enumerated() {
            try control.check()
            progress(Double(index) / Double(max(1, wanted.count)), "AR · \(member.name)")
            guard let target = ArchiveEngine.safeDestination(
                entryPath: member.name, in: destination) else { continue }
            try handle.seek(toOffset: UInt64(member.dataOffset))
            _ = try ArchiveEngine.copyStream(from: handle, length: member.size,
                                             to: target, control: control)
            count += 1
        }
        progress(1, "Done")
        return count
    }

    /// Copy one member out to a temp file (DEB payload handling).
    static func extractMemberToTemp(_ archive: URL, member: Member,
                                    control: ExtractControl) throws -> URL {
        // Member names are untrusted: never let one shape the temp path
        // (../, slashes, absurd length).
        let safeName = String(ArchiveEngine.sanitize(
            (member.name as NSString).lastPathComponent).prefix(100))
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("haveit-\(UUID().uuidString)-\(safeName)")
        do {
            let handle = try FileHandle(forReadingFrom: archive)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(member.dataOffset))
            _ = try ArchiveEngine.copyStream(from: handle, length: member.size,
                                             to: temp, control: control)
            return temp
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }
}

enum DebEngine {
    /// data.tar payload member, or a clear error naming what was found.
    private static func payload(_ archive: URL) throws -> ArEngine.Member {
        let members = try ArEngine.members(archive)
        guard let data = members.first(where: {
            ($0.name as NSString).lastPathComponent.hasPrefix("data.tar")
        }) else {
            throw ArchiveError.corrupt(
                "no data.tar payload in this .deb (found: \(members.map { $0.name }.joined(separator: ", ")))")
        }
        let payloadName = (data.name as NSString).lastPathComponent.lowercased()
        if payloadName.hasSuffix(".zst") {
            throw ArchiveError.unsupported(
                "This .deb uses a Zstandard payload (data.tar.zst), which HaveIt can't decompress yet. The .deb itself is fine.")
        }
        if payloadName.hasSuffix(".lzma") {
            throw ArchiveError.unsupported(
                "This .deb uses an LZMA payload (data.tar.lzma), which HaveIt can't decompress yet. The .deb itself is fine.")
        }
        return data
    }

    /// Payload as a plain .tar temp file (decompressing gz/xz/bz2).
    private static func payloadTar(_ archive: URL,
                                   control: ExtractControl) throws -> URL {
        let member = try payload(archive)
        let raw = try ArEngine.extractMemberToTemp(archive, member: member,
                                                   control: control)
        let lower = (member.name as NSString).lastPathComponent.lowercased()
        do {
            if lower.hasSuffix(".gz") {
                let tar = try GzipEngine.decompressToTemp(raw, control: control)
                try? FileManager.default.removeItem(at: raw)
                return tar
            }
            if lower.hasSuffix(".bz2") {
                let tar = try Bzip2Engine.decompressToTemp(raw, control: control)
                try? FileManager.default.removeItem(at: raw)
                return tar
            }
            if lower.hasSuffix(".xz") {
                let tar = FileManager.default.temporaryDirectory
                    .appendingPathComponent("haveit-\(UUID().uuidString).tar")
                do {
                    try SevenZipEngine.decompressXz(raw, to: tar)
                } catch {
                    try? FileManager.default.removeItem(at: tar)
                    throw error
                }
                try? FileManager.default.removeItem(at: raw)
                return tar
            }
            guard lower == "data.tar" else {
                throw ArchiveError.unsupported(
                    "This .deb payload (\(member.name)) uses a compression HaveIt can't decompress yet — supported payloads: data.tar, .gz, .xz, .bz2. The .deb itself is fine.")
            }
            return raw
        } catch {
            try? FileManager.default.removeItem(at: raw)
            throw error
        }
    }

    static func list(_ archive: URL) throws -> [ArchiveEntry] {
        let tar = try payloadTar(archive, control: ExtractControl())
        defer { try? FileManager.default.removeItem(at: tar) }
        return try TarEngine.list(tar)
    }

    static func extract(_ archive: URL, selected: Set<String>?,
                        into destination: URL, control: ExtractControl,
                        progress: @escaping ArchiveEngine.Progress) throws -> Int {
        progress(nil, "DEB · unpacking payload")
        let tar = try payloadTar(archive, control: control)
        defer { try? FileManager.default.removeItem(at: tar) }
        return try TarEngine.extract(tar, selected: selected, into: destination,
                                     control: control, progress: progress)
    }
}
