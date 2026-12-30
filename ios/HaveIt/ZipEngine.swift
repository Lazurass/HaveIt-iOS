import Compression
import Foundation

// ZIP family (ZIP/IPA/APK/JAR/EPUB/DOCX/...): central-directory listing,
// stored/deflate extraction, traditional ZipCrypto passwords, Doctor
// local-header recovery scan, and Pack It ZIP writing.

struct ZipEntry {
    var name: String
    var method: UInt16
    var flags: UInt16
    var crc32: UInt32
    var compressedSize: Int64
    var uncompressedSize: Int64
    var localHeaderOffset: Int64
    var externalAttributes: UInt32
    var aesStrength: Int = 0
    var aesActualMethod: UInt16 = 0
    var isDirectory: Bool { name.hasSuffix("/") }
    var encrypted: Bool { flags & 0x0001 != 0 }
    var isSymlink: Bool { (externalAttributes >> 16) & 0o170000 == 0o120000 }
    var archiveEntry: ArchiveEntry {
        ArchiveEntry(path: name, size: uncompressedSize, compressedSize: compressedSize,
                     isDirectory: isDirectory, encrypted: encrypted, crc32: crc32)
    }
    /// End of this entry's data in the file (local header + name/extra + data).
    func dataEnd(in archive: URL) -> Int64 {
        guard let local = try? ArchiveEngine.readBytes(
            archive, offset: UInt64(max(0, localHeaderOffset)), count: 30),
            local.count == 30 else { return localHeaderOffset }
        return localHeaderOffset + 30 + Int64(local.u16le(26)) + Int64(local.u16le(28))
            + compressedSize
    }
}

enum ZipEngine {
    static func entries(_ archive: URL) throws -> [ZipEntry] {
        let size = ArchiveEngine.fileSize(archive)
        guard size >= 22 else { throw ArchiveError.corrupt("file too small") }
        let tailLength = Int(min(size, 22 + 65536))
        let tail = try ArchiveEngine.readBytes(
            archive, offset: UInt64(size - Int64(tailLength)), count: tailLength)
        var eocdOffset: Int?
        if tail.count >= 22 {
            for i in stride(from: tail.count - 22, through: 0, by: -1)
            where tail.u32le(i) == 0x06054B50 { eocdOffset = i; break }
        }
        guard let eocd = eocdOffset else {
            throw ArchiveError.corrupt("no ZIP central directory found")
        }
        var entryCount = Int(tail.u16le(eocd + 10))
        var directorySize = Int64(tail.u32le(eocd + 12))
        var directoryOffset = Int64(tail.u32le(eocd + 16))
        if entryCount == 0xFFFF || directoryOffset == 0xFFFF_FFFF
            || directorySize == 0xFFFF_FFFF {
            let locatorPos = size - Int64(tailLength) + Int64(eocd) - 20
            guard locatorPos >= 0,
                  let locator = try? ArchiveEngine.readBytes(
                    archive, offset: UInt64(locatorPos), count: 20),
                  locator.count == 20, locator.u32le(0) == 0x07064B50 else {
                throw ArchiveError.corrupt("ZIP64 locator missing")
            }
            let record = try ArchiveEngine.readBytes(
                archive, offset: locator.u64le(8), count: 56)
            guard record.count == 56, record.u32le(0) == 0x06064B50 else {
                throw ArchiveError.corrupt("ZIP64 record missing")
            }
            // Int64(exactly:): a bogus ZIP64 field > Int64.max must be a
            // corrupt-archive error, not an overflow trap (beta-6 crash).
            guard let count64 = Int64(exactly: record.u64le(32)),
                  let size64 = Int64(exactly: record.u64le(40)),
                  let offset64 = Int64(exactly: record.u64le(48)) else {
                throw ArchiveError.corrupt("ZIP64 values out of range")
            }
            entryCount = Int(clamping: count64)
            directorySize = size64
            directoryOffset = offset64
        }
        // Self-extracting / prefixed ZIPs: central offsets are relative to
        // the ZIP start, not the file start. Shift by the prefix length.
        let eocdPosition = size - Int64(tailLength) + Int64(eocd)
        var prefixShift: Int64 = 0
        let expectedDirectoryEnd = ArchiveEngine.saturatingAdd(directoryOffset, directorySize)
        if expectedDirectoryEnd < eocdPosition {
            prefixShift = eocdPosition - expectedDirectoryEnd
            directoryOffset = ArchiveEngine.saturatingAdd(directoryOffset, prefixShift)
        }
        guard entryCount >= 0, entryCount <= 2_000_000 else {
            throw ArchiveError.corrupt("unreasonable entry count \(entryCount)")
        }
        guard directoryOffset >= 0, directorySize >= 0,
              directorySize <= 128 * 1024 * 1024,
              ArchiveEngine.saturatingAdd(directoryOffset, directorySize) <= size else {
            throw ArchiveError.corrupt("central directory out of bounds")
        }
        let directory = try ArchiveEngine.readBytes(
            archive, offset: UInt64(directoryOffset), count: Int(directorySize))
        var entries: [ZipEntry] = []
        var pos = 0
        while pos + 46 <= directory.count, entries.count < entryCount {
            guard directory.u32le(pos) == 0x02014B50 else {
                throw ArchiveError.corrupt("bad central directory entry")
            }
            let flags = directory.u16le(pos + 8)
            let method = directory.u16le(pos + 10)
            let crc = directory.u32le(pos + 16)
            var compressed = Int64(directory.u32le(pos + 20))
            var uncompressed = Int64(directory.u32le(pos + 24))
            let nameLength = Int(directory.u16le(pos + 28))
            let extraLength = Int(directory.u16le(pos + 30))
            let commentLength = Int(directory.u16le(pos + 32))
            let externalAttributes = directory.u32le(pos + 38)
            var localOffset = Int64(directory.u32le(pos + 42))
            let nameStart = pos + 46
            guard nameStart + nameLength + extraLength + commentLength <= directory.count else {
                throw ArchiveError.corrupt("truncated central directory")
            }
            let nameData = directory.subdata(in: nameStart..<(nameStart + nameLength))
            let name = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1) ?? ""
            var aesStrength = 0
            var aesActualMethod: UInt16 = 0
            var extraPos = nameStart + nameLength
            let extraEnd = extraPos + extraLength
            while extraPos + 4 <= extraEnd {
                let fieldID = directory.u16le(extraPos)
                let fieldSize = Int(directory.u16le(extraPos + 2))
                let fieldStart = extraPos + 4
                guard fieldStart + fieldSize <= extraEnd else { break }
                if fieldID == 0x9901, fieldSize >= 7 {
                    // WinZip AES: version(2) "AE"(2) strength(1) method(2)
                    aesStrength = Int(directory[directory.startIndex + fieldStart + 4])
                    aesActualMethod = directory.u16le(fieldStart + 5)
                }
                if fieldID == 0x0001 {
                    var cursor = fieldStart
                    let fieldEnd = fieldStart + fieldSize
                    func zip64Value() -> Int64? {
                        guard cursor + 8 <= fieldEnd,
                              let value = Int64(exactly: directory.u64le(cursor))
                        else { return nil }
                        cursor += 8
                        return value
                    }
                    if uncompressed == 0xFFFF_FFFF {
                        guard let value = zip64Value() else {
                            throw ArchiveError.corrupt("bad ZIP64 extra field")
                        }
                        uncompressed = value
                    }
                    if compressed == 0xFFFF_FFFF {
                        guard let value = zip64Value() else {
                            throw ArchiveError.corrupt("bad ZIP64 extra field")
                        }
                        compressed = value
                    }
                    if localOffset == 0xFFFF_FFFF {
                        guard let value = zip64Value() else {
                            throw ArchiveError.corrupt("bad ZIP64 extra field")
                        }
                        localOffset = value
                    }
                }
                extraPos = fieldStart + fieldSize
            }
            // Validate every untrusted size/offset before it is ever used
            // as a seek target or allocation size.
            guard compressed >= 0, compressed <= size,
                  uncompressed >= 0, uncompressed <= (Int64(1) << 62),
                  localOffset >= 0, localOffset < size else {
                throw ArchiveError.corrupt("entry \(name) has out-of-range sizes/offsets")
            }
            entries.append(ZipEntry(name: name, method: method, flags: flags, crc32: crc,
                                    compressedSize: compressed,
                                    uncompressedSize: uncompressed,
                                    localHeaderOffset: ArchiveEngine.saturatingAdd(
                                        localOffset, prefixShift),
                                    externalAttributes: externalAttributes,
                                    aesStrength: aesStrength,
                                    aesActualMethod: aesActualMethod))
            pos = nameStart + nameLength + extraLength + commentLength
        }
        return entries
    }

    static func extract(_ archive: URL, selected: Set<String>?, into destination: URL,
                        password: String?, control: ExtractControl,
                        progress: @escaping ArchiveEngine.Progress) throws -> Int {
        let all = try entries(archive)
        let wanted = all.filter { ArchiveEngine.isSelected($0.name, in: selected) }
        return try extractEntries(wanted, from: archive, into: destination,
                                  password: password, control: control, progress: progress)
    }

    static func extractEntries(_ wanted: [ZipEntry], from archive: URL,
                               into destination: URL, password: String?,
                               control: ExtractControl,
                               progress: @escaping ArchiveEngine.Progress) throws -> Int {
        let total = max(1, ArchiveEngine.saturatingSum(wanted.map { $0.compressedSize }))
        var done: Int64 = 0
        var fileCount = 0
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        for entry in wanted {
            try control.check()
            progress(Double(done) / Double(total), "ZIP · \(entry.name)")
            HaveLog.breadcrumb("zip extract entry \(entry.name) method=\(entry.method) compressed=\(entry.compressedSize) size=\(entry.uncompressedSize)")
            done = ArchiveEngine.saturatingAdd(done, entry.compressedSize)
            if entry.isSymlink { continue }
            guard let target = ArchiveEngine.safeDestination(entryPath: entry.name,
                                                             in: destination) else { continue }
            if entry.isDirectory {
                try FileManager.default.createDirectory(at: target,
                                                        withIntermediateDirectories: true)
                continue
            }
            try extractEntry(entry, handle: handle, to: target,
                             password: password, control: control)
            fileCount += 1
        }
        progress(1, "Done")
        return fileCount
    }

    /// Extract one entry; verifies CRC-32 when the archive records one.
    static func extractEntry(_ entry: ZipEntry, handle: FileHandle, to target: URL,
                             password: String?, control: ExtractControl) throws {
        do {
            try extractEntryInner(entry, handle: handle, to: target,
                                  password: password, control: control)
        } catch {
            // Cancel/failure: remove the partial file, keep completed ones.
            try? FileManager.default.removeItem(at: target)
            throw error
        }
    }

    /// Stream-verify one entry (CRC / AES auth) without writing it out.
    static func verifyEntry(_ entry: ZipEntry, handle: FileHandle,
                            password: String?,
                            control: ExtractControl) throws {
        try extractEntryInner(entry, handle: handle,
                              to: URL(fileURLWithPath: "/dev/null"),
                              password: password, control: control, discard: true)
    }

    private static func extractEntryInner(_ entry: ZipEntry, handle: FileHandle,
                                          to target: URL, password: String?,
                                          control: ExtractControl,
                                          discard: Bool = false) throws {
        let archiveSize = (try? handle.seekToEnd()) ?? 0
        guard entry.localHeaderOffset >= 0,
              UInt64(entry.localHeaderOffset) < archiveSize,
              entry.compressedSize >= 0, entry.uncompressedSize >= 0 else {
            throw ArchiveError.corrupt("entry \(entry.name) points outside the archive")
        }
        try handle.seek(toOffset: UInt64(entry.localHeaderOffset))
        let local = handle.readData(ofLength: 30)
        guard local.count == 30, local.u32le(0) == 0x04034B50 else {
            throw ArchiveError.corrupt("bad local header for \(entry.name)")
        }
        let nameLength = Int(local.u16le(26))
        let extraLength = Int(local.u16le(28))
        var dataOffset = entry.localHeaderOffset + 30 + Int64(nameLength + extraLength)
        var dataLength = entry.compressedSize
        guard dataOffset >= 0, UInt64(dataOffset) <= archiveSize,
              dataLength >= 0,
              UInt64(dataLength) <= archiveSize - UInt64(dataOffset) else {
            throw ArchiveError.corrupt("entry \(entry.name) data runs past end of archive")
        }

        // AES entries from a local-header scan may lack central extra data:
        // parse the local extra field for 0x9901 too.
        var aesStrength = entry.aesStrength
        var aesActualMethod = entry.aesActualMethod
        if entry.method == 99, aesStrength == 0, extraLength >= 4 {
            try handle.seek(toOffset: UInt64(entry.localHeaderOffset + 30
                                             + Int64(nameLength)))
            let extra = handle.readData(ofLength: extraLength)
            var pos = 0
            while pos + 4 <= extra.count {
                let fieldID = extra.u16le(pos)
                let fieldSize = Int(extra.u16le(pos + 2))
                guard pos + 4 + fieldSize <= extra.count else { break }
                if fieldID == 0x9901, fieldSize >= 7 {
                    aesStrength = Int(extra[extra.startIndex + pos + 4 + 4])
                    aesActualMethod = extra.u16le(pos + 4 + 5)
                }
                pos += 4 + fieldSize
            }
        }

        var transform: ((Data) -> Data)?
        var aesDecryptor: AesZip.Decryptor?
        var aesAuthOffset: Int64 = -1
        let effectiveMethod = entry.method == 99 ? aesActualMethod : entry.method
        if entry.method == 99 {
            guard let saltLength = AesZip.saltLength(strength: aesStrength) else {
                throw ArchiveError.unsupported(
                    "AES-encrypted ZIP with unknown strength \(aesStrength).")
            }
            guard let password, !password.isEmpty else {
                throw ArchiveError.encrypted
            }
            let overhead = Int64(saltLength + 2 + 10)
            guard dataLength > overhead else {
                throw ArchiveError.corrupt("truncated AES entry \(entry.name)")
            }
            try handle.seek(toOffset: UInt64(dataOffset))
            let saltData = handle.readData(ofLength: saltLength + 2)
            guard saltData.count == saltLength + 2 else {
                throw ArchiveError.corrupt("truncated AES salt")
            }
            let salt = [UInt8](saltData.prefix(saltLength))
            let verifier = [UInt8](saltData.suffix(2))
            let keys = try AesZip.deriveKeys(password: password, salt: salt,
                                             strength: aesStrength)
            guard keys.verifier == verifier else {
                throw ArchiveError.wrongPassword
            }
            let decryptor = AesZip.Decryptor(keys: keys)
            aesDecryptor = decryptor
            transform = { (try? decryptor.decrypt($0)) ?? Data() }
            dataOffset += Int64(saltLength + 2)
            dataLength -= overhead
            aesAuthOffset = dataOffset + dataLength
        } else if entry.encrypted {
            guard let password, !password.isEmpty else { throw ArchiveError.encrypted }
            var cipher = ZipCrypto(password: password)
            try handle.seek(toOffset: UInt64(dataOffset))
            let header = handle.readData(ofLength: 12)
            guard header.count == 12 else { throw ArchiveError.corrupt("truncated encryption header") }
            let plain = cipher.decrypt(header)
            // Check byte: high byte of CRC, or of DOS time when bit 3 is set.
            let checkByte = UInt8((entry.crc32 >> 24) & 0xFF)
            let timeByte = UInt8((local.u16le(12) >> 8) & 0xFF)
            guard plain[plain.startIndex + 11] == checkByte
                    || plain[plain.startIndex + 11] == timeByte else {
                throw ArchiveError.wrongPassword
            }
            var mutableCipher = cipher
            transform = { mutableCipher.decrypt($0) }
            dataOffset += 12
            dataLength -= 12
            guard dataLength >= 0 else { throw ArchiveError.corrupt("bad encrypted entry size") }
        }
        try handle.seek(toOffset: UInt64(dataOffset))
        let crc: UInt32
        switch effectiveMethod {
        case 0:
            crc = try ArchiveEngine.copyStream(from: handle, length: dataLength,
                                               to: target, control: control,
                                               transform: transform,
                                               discard: discard)
        case 8:
            crc = try ArchiveEngine.inflateStream(from: handle, compressedLength: dataLength,
                                                  expectedSize: entry.uncompressedSize,
                                                  to: target, control: control,
                                                  transform: transform,
                                                  discard: discard)
        case 12:
            throw ArchiveError.unsupported(
                "ZIP bzip2 compression method isn't supported yet — re-pack as 7Z/ZIP-deflate.")
        case 14:
            throw ArchiveError.unsupported(
                "ZIP LZMA compression method isn't supported yet — re-pack as 7Z/ZIP-deflate.")
        default:
            throw ArchiveError.unsupported(
                "ZIP compression method \(effectiveMethod) isn't supported (stored/deflate, ZipCrypto + AES passwords).")
        }
        if let aesDecryptor, aesAuthOffset >= 0 {
            try handle.seek(toOffset: UInt64(aesAuthOffset))
            let storedAuth = handle.readData(ofLength: 10)
            guard storedAuth.count == 10,
                  [UInt8](storedAuth) == aesDecryptor.authenticationCode() else {
                throw ArchiveError.corrupt(
                    "AES authentication failed for \(entry.name) — wrong password or damaged file")
            }
        }
        if entry.crc32 != 0, crc != entry.crc32 {
            throw ArchiveError.corrupt("CRC mismatch for \(entry.name) — file is damaged")
        }
    }

    // MARK: Doctor — rebuild the entry list from local headers

    /// Scan for local file headers (PK\x03\x04) ignoring the central
    /// directory. Recovers entries when the directory is missing/damaged.
    /// Entries whose sizes live only in a data descriptor (flag bit 3 with
    /// zero sizes in the local header) are reported but marked by size 0;
    /// extraction of those uses the next header as the data boundary only
    /// when the method is stored — deflate streams self-terminate, so we
    /// bound them by the next signature and let inflate verify.
    static func scanLocalHeaders(_ archive: URL,
                                 control: ExtractControl = ExtractControl(),
                                 progress: @escaping ArchiveEngine.Progress = { _, _ in })
        throws -> [ZipEntry] {
        let size = ArchiveEngine.fileSize(archive)
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        var found: [ZipEntry] = []
        var offset: Int64 = 0
        let chunkSize = 1 << 20
        var carry = Data()
        var carryBase: Int64 = 0
        while offset < size {
            try control.check()
            if size > 0 {
                progress(Double(offset) / Double(size), "Doctor · scanning local headers")
            }
            // Cap: a file full of fake PK signatures must not OOM the scan.
            if found.count >= 100_000 { break }
            try handle.seek(toOffset: UInt64(offset))
            let chunk = handle.readData(ofLength: chunkSize)
            if chunk.isEmpty { break }
            let buffer = carry + chunk
            var i = 0
            while i + 30 <= buffer.count {
                if buffer.u32le(i) == 0x04034B50 {
                    let flags = buffer.u16le(i + 6)
                    let method = buffer.u16le(i + 8)
                    let crc = buffer.u32le(i + 14)
                    let compressed = Int64(buffer.u32le(i + 18))
                    let uncompressed = Int64(buffer.u32le(i + 22))
                    let nameLength = Int(buffer.u16le(i + 26))
                    let extraLength = Int(buffer.u16le(i + 28))
                    if nameLength > 0, nameLength < 4096,
                       i + 30 + nameLength <= buffer.count {
                        let nameData = buffer.subdata(in: (i + 30)..<(i + 30 + nameLength))
                        if let name = String(data: nameData, encoding: .utf8),
                           !name.isEmpty,
                           name.unicodeScalars.allSatisfy({ $0.value >= 0x20 }) {
                            found.append(ZipEntry(
                                name: name, method: method, flags: flags, crc32: crc,
                                compressedSize: compressed,
                                uncompressedSize: uncompressed,
                                localHeaderOffset: carryBase + Int64(i),
                                externalAttributes: 0))
                            // Jump past this entry's data when sizes are known.
                            if compressed > 0 {
                                let skip = 30 + nameLength + extraLength
                                    + Int(clamping: compressed)
                                i += max(min(skip, buffer.count), 4)
                                continue
                            }
                        }
                    }
                }
                i += 1
            }
            // Keep a tail so signatures crossing chunk boundaries are seen.
            let keep = min(buffer.count, 64 * 1024)
            carry = buffer.suffix(keep)
            carryBase = offset + Int64(chunk.count) - Int64(keep)
            offset += Int64(chunk.count)
        }
        if found.count > 100_000 { found = Array(found.prefix(100_000)) }
        // De-duplicate by offset, keep order.
        var seen = Set<Int64>()
        return found.filter { seen.insert($0.localHeaderOffset).inserted }
    }

    // MARK: Pack It — write a ZIP (stored/deflate, no password)

    static func writeZip(files: [(url: URL, archivePath: String)], to output: URL,
                         password: String? = nil,
                         control: ExtractControl,
                         progress: @escaping ArchiveEngine.Progress) throws {
        FileManager.default.createFile(atPath: output.path, contents: Data())
        let out = try FileHandle(forWritingTo: output)
        defer { try? out.close() }
        var central = Data()
        var offset: Int64 = 0
        guard files.count <= 65_535 else {
            throw ArchiveError.unsupported("ZIP Pack It supports up to 65,535 files per archive.")
        }
        let total = max(1, ArchiveEngine.saturatingSum(files.map { ArchiveEngine.fileSize($0.url) }))
        var done: Int64 = 0

        func append(_ data: Data) throws {
            try out.write(contentsOf: data)
            offset += Int64(data.count)
        }
        func u16(_ v: UInt16) -> Data { Data([UInt8(v & 0xFF), UInt8(v >> 8)]) }
        func u32(_ v: UInt32) -> Data {
            Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF),
                  UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
        }

        for file in files {
            try control.check()
            progress(Double(done) / Double(total), "Pack · \(file.archivePath)")
            let size = ArchiveEngine.fileSize(file.url)
            guard size >= 0, size <= Int64(UInt32.max),
                  file.archivePath.utf8.count <= 65_535 else {
                throw ArchiveError.unsupported("File too large for ZIP Pack It (4 GB per file max): \(file.archivePath)")
            }
            done = ArchiveEngine.saturatingAdd(done, size)
            // Compress to a temp file first so sizes/CRC are known for headers.
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("haveit-pack-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: temp) }
            let (crc, compressedSize, method) = try compressFile(
                file.url, to: temp, control: control)
            let nameData = Data(file.archivePath.utf8)
            let localOffset = offset
            let encrypted = password != nil && !(password?.isEmpty ?? true)
            let storedCompressed = compressedSize + (encrypted ? 12 : 0)
            let flags: UInt16 = encrypted ? 0x0801 : 0x0800
            var local = Data()
            local += u32(0x04034B50); local += u16(20); local += u16(flags)
            local += u16(method); local += u16(0); local += u16(0x21) // time/date
            guard storedCompressed >= 0, storedCompressed <= Int64(UInt32.max),
                  localOffset <= Int64(UInt32.max) else {
                throw ArchiveError.unsupported("Archive too large for ZIP Pack It (4 GB max).")
            }
            local += u32(crc); local += u32(UInt32(storedCompressed))
            local += u32(UInt32(size)); local += u16(UInt16(nameData.count)); local += u16(0)
            local += nameData
            try append(local)
            let tempHandle = try FileHandle(forReadingFrom: temp)
            if encrypted, let password {
                // Traditional ZipCrypto: 12-byte header (11 random + CRC
                // check byte) then encrypted compressed data.
                var cipher = ZipCrypto(password: password)
                var header = (0..<11).map { _ in UInt8.random(in: 0...255) }
                header.append(UInt8((crc >> 24) & 0xFF))
                try append(cipher.encrypt(Data(header)))
                while true {
                    let chunk = tempHandle.readData(ofLength: 256 * 1024)
                    if chunk.isEmpty { break }
                    try append(cipher.encrypt(chunk))
                }
            } else {
                while true {
                    let chunk = tempHandle.readData(ofLength: 256 * 1024)
                    if chunk.isEmpty { break }
                    try append(chunk)
                }
            }
            try? tempHandle.close()

            var record = Data()
            record += u32(0x02014B50); record += u16(20); record += u16(20)
            record += u16(flags); record += u16(method); record += u16(0); record += u16(0x21)
            record += u32(crc); record += u32(UInt32(storedCompressed)); record += u32(UInt32(size))
            record += u16(UInt16(nameData.count)); record += u16(0); record += u16(0)
            record += u16(0); record += u16(0); record += u32(0); record += u32(UInt32(localOffset))
            record += nameData
            central += record
        }
        let centralOffset = offset
        try append(central)
        var end = Data()
        end += u32(0x06054B50); end += u16(0); end += u16(0)
        end += u16(UInt16(files.count)); end += u16(UInt16(files.count))
        guard central.count <= Int(UInt32.max), centralOffset <= Int64(UInt32.max) else {
            throw ArchiveError.unsupported("Archive too large for ZIP Pack It (4 GB max).")
        }
        end += u32(UInt32(central.count)); end += u32(UInt32(centralOffset)); end += u16(0)
        try append(end)
        progress(1, "Done")
    }

    private static func compressFile(_ source: URL, to temp: URL,
                                     control: ExtractControl) throws -> (UInt32, Int64, UInt16) {
        FileManager.default.createFile(atPath: temp.path, contents: Data())
        let out = try FileHandle(forWritingTo: temp)
        defer { try? out.close() }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        var crc: UInt32 = 0xFFFF_FFFF
        var compressed: Int64 = 0
        var writeError: Error?
        let filter = try OutputFilter(.compress, using: .zlib) { data in
            guard let data, !data.isEmpty else { return }
            do {
                try out.write(contentsOf: data)
                compressed += Int64(data.count)
            } catch { writeError = error }
        }
        while true {
            try control.check()
            let chunk = input.readData(ofLength: 256 * 1024)
            if chunk.isEmpty { break }
            crc = CRC32.update(crc, data: chunk)
            try filter.write(chunk)
        }
        try filter.finalize()
        if let writeError { throw writeError }
        // Incompressible: fall back to stored so the archive never grows.
        let size = ArchiveEngine.fileSize(source)
        if compressed >= size, size > 0 {
            try out.truncate(atOffset: 0)
            try out.seek(toOffset: 0)
            try input.seek(toOffset: 0)
            var copied: Int64 = 0
            while true {
                let chunk = input.readData(ofLength: 256 * 1024)
                if chunk.isEmpty { break }
                try out.write(contentsOf: chunk)
                copied += Int64(chunk.count)
            }
            return (crc ^ 0xFFFF_FFFF, copied, 0)
        }
        return (crc ^ 0xFFFF_FFFF, compressed, 8)
    }
}
