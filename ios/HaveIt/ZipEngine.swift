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
    /// WinZip AES version: 1 = AE-1 (CRC recorded), 2 = AE-2 (CRC field 0).
    var aesVersion: UInt16 = 0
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
        let eocdPosition = size - Int64(tailLength) + Int64(eocd)
        // ZIP64: sentinel fields, or a locator record right before the
        // EOCD (some writers always emit ZIP64 records). The record +
        // locator sit between the central directory and the EOCD, so
        // their size must not be mistaken for a self-extracting prefix.
        var zip64Overhead: Int64 = 0
        let needsZip64 = entryCount == 0xFFFF || directoryOffset == 0xFFFF_FFFF
            || directorySize == 0xFFFF_FFFF
        let locatorPos = eocdPosition - 20
        var locator: Data?
        if locatorPos >= 0,
           let data = try? ArchiveEngine.readBytes(
               archive, offset: UInt64(locatorPos), count: 20),
           data.count == 20, data.u32le(0) == 0x07064B50 {
            locator = data
        }
        if needsZip64, locator == nil {
            throw ArchiveError.corrupt("ZIP64 locator missing")
        }
        if let locator {
            // The record normally sits at the locator's offset, ending
            // exactly where the locator begins. In a prefixed
            // (self-extracting) file that offset is relative to the ZIP
            // start, so fall back to searching the tail for a record
            // signature whose size lands exactly on the locator.
            var recordPos: Int64?
            var record: Data?
            if let stated = Int64(exactly: locator.u64le(8)),
               stated >= 0, stated < locatorPos,
               let data = try? ArchiveEngine.readBytes(
                   archive, offset: UInt64(stated), count: 56),
               data.count == 56, data.u32le(0) == 0x06064B50,
               let total = Int64(exactly: data.u64le(4)), total >= 44,
               stated + total + 12 == locatorPos {
                recordPos = stated
                record = data
            } else {
                var i = eocd - 24
                while i >= 0 {
                    if tail.u32le(i) == 0x06064B50, i + 56 <= tail.count {
                        let pos = size - Int64(tailLength) + Int64(i)
                        if let total = Int64(exactly: tail.u64le(i + 4)),
                           total >= 44, pos + total + 12 == locatorPos {
                            recordPos = pos
                            record = tail.subdata(in: i..<(i + 56))
                            break
                        }
                    }
                    i -= 1
                }
            }
            if let record, let recordPos {
                // Int64(exactly:): a bogus ZIP64 field > Int64.max must
                // be a corrupt-archive error, not an overflow trap.
                guard let count64 = Int64(exactly: record.u64le(32)),
                      let size64 = Int64(exactly: record.u64le(40)),
                      let offset64 = Int64(exactly: record.u64le(48)) else {
                    throw ArchiveError.corrupt("ZIP64 values out of range")
                }
                entryCount = Int(clamping: count64)
                directorySize = size64
                directoryOffset = offset64
                zip64Overhead = eocdPosition - recordPos
            } else if needsZip64 {
                throw ArchiveError.corrupt("ZIP64 record missing")
            }
            // Else: locator-like bytes but no valid record and no
            // sentinel fields — not ZIP64, ignore them.
        }
        // Validate ranges before any offset arithmetic on them.
        guard entryCount >= 0, entryCount <= 2_000_000 else {
            throw ArchiveError.corrupt("unreasonable entry count \(entryCount)")
        }
        if directorySize > 128 * 1024 * 1024 {
            throw ArchiveError.unsupported(
                "This ZIP's central directory is too large to list (\(directorySize) bytes) — too many entries for HaveIt.")
        }
        guard directoryOffset >= 0, directorySize >= 0 else {
            throw ArchiveError.corrupt("central directory out of bounds")
        }
        // Self-extracting / prefixed ZIPs: central offsets are relative
        // to the ZIP start, not the file start. The gap between the
        // directory end and the EOCD (minus any ZIP64 record+locator)
        // is the candidate prefix — but it can also be trailing records
        // (digital signature), so only shift when the central signature
        // validates at the shifted offset.
        var prefixShift: Int64 = 0
        let expectedDirectoryEnd = ArchiveEngine.saturatingAdd(
            directoryOffset, directorySize)
        let gap = eocdPosition - zip64Overhead - expectedDirectoryEnd
        if gap < 0 {
            throw ArchiveError.corrupt(
                "central directory overlaps the end of the archive")
        }
        if gap > 0, directorySize >= 4 {
            func centralSignature(at offset: Int64) -> Bool {
                guard offset >= 0, offset + 4 <= size,
                      let sig = try? ArchiveEngine.readBytes(
                          archive, offset: UInt64(offset), count: 4)
                else { return false }
                return sig.count == 4 && sig.u32le(0) == 0x02014B50
            }
            if centralSignature(at: ArchiveEngine.saturatingAdd(
                directoryOffset, gap)) {
                prefixShift = gap
                directoryOffset = ArchiveEngine.saturatingAdd(
                    directoryOffset, gap)
            } else if !centralSignature(at: directoryOffset) {
                throw ArchiveError.corrupt(
                    "central directory not found at its recorded offset")
            }
        }
        guard ArchiveEngine.saturatingAdd(directoryOffset, directorySize) <= size else {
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
            var aesVersion: UInt16 = 0
            var extraPos = nameStart + nameLength
            let extraEnd = extraPos + extraLength
            while extraPos + 4 <= extraEnd {
                let fieldID = directory.u16le(extraPos)
                let fieldSize = Int(directory.u16le(extraPos + 2))
                let fieldStart = extraPos + 4
                guard fieldStart + fieldSize <= extraEnd else { break }
                if fieldID == 0x9901, fieldSize >= 7 {
                    // WinZip AES: version(2) "AE"(2) strength(1) method(2)
                    aesVersion = directory.u16le(fieldStart)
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
            let shiftedLocalOffset = ArchiveEngine.saturatingAdd(
                localOffset, prefixShift)
            guard compressed >= 0, compressed <= size,
                  uncompressed >= 0, uncompressed <= (Int64(1) << 62),
                  localOffset >= 0, shiftedLocalOffset >= 0,
                  shiftedLocalOffset < size else {
                throw ArchiveError.corrupt("entry \(name) has out-of-range sizes/offsets")
            }
            entries.append(ZipEntry(name: name, method: method, flags: flags, crc32: crc,
                                    compressedSize: compressed,
                                    uncompressedSize: uncompressed,
                                    localHeaderOffset: shiftedLocalOffset,
                                    externalAttributes: externalAttributes,
                                    aesStrength: aesStrength,
                                    aesActualMethod: aesActualMethod,
                                    aesVersion: aesVersion))
            pos = nameStart + nameLength + extraLength + commentLength
        }
        guard entries.count == entryCount else {
            throw ArchiveError.corrupt(
                "central directory lists \(entryCount) entries but only \(entries.count) could be read")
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
            if entry.isSymlink {
                done = ArchiveEngine.saturatingAdd(done, entry.compressedSize)
                continue
            }
            guard let target = ArchiveEngine.safeDestination(entryPath: entry.name,
                                                             in: destination) else { continue }
            if entry.isDirectory {
                try FileManager.default.createDirectory(at: target,
                                                        withIntermediateDirectories: true)
                done = ArchiveEngine.saturatingAdd(done, entry.compressedSize)
                continue
            }
            // Per-chunk progress inside a huge entry: without this the
            // bar froze at the entry start for minutes on a multi-GB
            // file and extract looked dead.
            var entryDone: Int64 = 0
            let entryBase = done
            try extractEntry(entry, handle: handle, to: target,
                             password: password, control: control) { chunk in
                entryDone = ArchiveEngine.saturatingAdd(entryDone, chunk)
                progress(Double(ArchiveEngine.saturatingAdd(entryBase, entryDone))
                         / Double(total), "ZIP · \(entry.name)")
            }
            done = ArchiveEngine.saturatingAdd(done, entry.compressedSize)
            fileCount += 1
        }
        progress(1, "Done")
        return fileCount
    }

    /// Extract one entry; verifies CRC-32 when the archive records one.
    static func extractEntry(_ entry: ZipEntry, handle: FileHandle, to target: URL,
                             password: String?, control: ExtractControl,
                             onChunk: (Int64) -> Void = { _ in }) throws {
        do {
            try extractEntryInner(entry, handle: handle, to: target,
                                  password: password, control: control,
                                  onChunk: onChunk)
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

    /// Read exactly `count` bytes (fewer only at EOF); read(upToCount:)
    /// may legally return short reads.
    private static func readExact(_ handle: FileHandle, count: Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let chunk = try handle.read(upToCount: count - data.count),
                  !chunk.isEmpty else { break }
            data += chunk
        }
        return data
    }

    private static func readExact(_ handle: FileHandle, at offset: Int64,
                                  count: Int) throws -> Data {
        try handle.seek(toOffset: UInt64(offset))
        return try readExact(handle, count: count)
    }

    private static func extractEntryInner(_ entry: ZipEntry, handle: FileHandle,
                                          to target: URL, password: String?,
                                          control: ExtractControl,
                                          discard: Bool = false,
                                          onChunk: (Int64) -> Void = { _ in }) throws {
        let archiveSize = (try? handle.seekToEnd()) ?? 0
        guard entry.localHeaderOffset >= 0,
              UInt64(entry.localHeaderOffset) < archiveSize,
              entry.compressedSize >= 0, entry.uncompressedSize >= 0 else {
            throw ArchiveError.corrupt("entry \(entry.name) points outside the archive")
        }
        try handle.seek(toOffset: UInt64(entry.localHeaderOffset))
        let local = try readExact(handle, count: 30)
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
        var aesVersion = entry.aesVersion
        if entry.method == 99, aesStrength == 0 || aesVersion == 0,
           extraLength >= 4 {
            try handle.seek(toOffset: UInt64(entry.localHeaderOffset + 30
                                             + Int64(nameLength)))
            let extra = try readExact(handle, count: extraLength)
            var pos = 0
            while pos + 4 <= extra.count {
                let fieldID = extra.u16le(pos)
                let fieldSize = Int(extra.u16le(pos + 2))
                guard pos + 4 + fieldSize <= extra.count else { break }
                if fieldID == 0x9901, fieldSize >= 7 {
                    aesVersion = extra.u16le(pos + 4)
                    aesStrength = Int(extra[extra.startIndex + pos + 4 + 4])
                    aesActualMethod = extra.u16le(pos + 4 + 5)
                }
                pos += 4 + fieldSize
            }
        }

        var transform: ((Data) throws -> Data)?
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
            // An empty AES entry is exactly salt + verifier + auth code.
            guard dataLength >= overhead else {
                throw ArchiveError.corrupt("truncated AES entry \(entry.name)")
            }
            try handle.seek(toOffset: UInt64(dataOffset))
            let saltData = try readExact(handle, count: saltLength + 2)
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
            transform = { try decryptor.decrypt($0) }
            dataOffset += Int64(saltLength + 2)
            dataLength -= overhead
            aesAuthOffset = dataOffset + dataLength
        } else if entry.encrypted {
            guard let password, !password.isEmpty else { throw ArchiveError.encrypted }
            var cipher = ZipCrypto(password: password)
            try handle.seek(toOffset: UInt64(dataOffset))
            let header = try readExact(handle, count: 12)
            guard header.count == 12 else { throw ArchiveError.corrupt("truncated encryption header") }
            let plain = cipher.decrypt(header)
            // Check byte: high byte of the DOS mod time (local header
            // offset 10) when flag bit 3 is set (CRC not yet known at
            // write time), otherwise high byte of the CRC. Compare only
            // the correct one — accepting either doubles the chance a
            // wrong password slips through.
            let checkByte = local.u16le(6) & 0x0008 != 0
                ? UInt8((local.u16le(10) >> 8) & 0xFF)
                : UInt8((entry.crc32 >> 24) & 0xFF)
            guard plain[plain.startIndex + 11] == checkByte else {
                throw ArchiveError.wrongPassword
            }
            var mutableCipher = cipher
            transform = { mutableCipher.decrypt($0) }
            dataOffset += 12
            dataLength -= 12
            guard dataLength >= 0 else { throw ArchiveError.corrupt("bad encrypted entry size") }
        }
        if effectiveMethod == 0, dataLength != entry.uncompressedSize {
            throw ArchiveError.corrupt(
                "stored entry \(entry.name) size mismatch (\(dataLength) stored, \(entry.uncompressedSize) declared)")
        }
        try handle.seek(toOffset: UInt64(dataOffset))
        let crc: UInt32
        switch effectiveMethod {
        case 0:
            crc = try ArchiveEngine.copyStream(from: handle, length: dataLength,
                                               to: target, control: control,
                                               transform: transform,
                                               discard: discard, onChunk: onChunk)
        case 8:
            crc = try ArchiveEngine.inflateStream(from: handle, compressedLength: dataLength,
                                                  expectedSize: entry.uncompressedSize,
                                                  to: target, control: control,
                                                  transform: transform,
                                                  discard: discard, onChunk: onChunk)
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
            let storedAuth = try readExact(handle, count: 10)
            guard storedAuth.count == 10,
                  [UInt8](storedAuth) == aesDecryptor.authenticationCode() else {
                throw ArchiveError.corrupt(
                    "AES authentication failed for \(entry.name) — wrong password or damaged file")
            }
        }
        // Verify even when the recorded CRC is 0 (empty/corrupt stored
        // entries) — except WinZip AE-2, whose CRC field is forced to 0
        // regardless of content (AES auth code above covers integrity).
        let isAE2 = entry.method == 99 && aesVersion == 2
        if !isAE2, crc != entry.crc32 {
            throw ArchiveError.corrupt("CRC mismatch for \(entry.name) — file is damaged")
        }
    }

    // MARK: Doctor — rebuild the entry list from local headers

    /// Scan for local file headers (PK\x03\x04) ignoring the central
    /// directory. Recovers entries when the directory is missing/damaged.
    /// Entries whose sizes live only in a data descriptor (flag bit 3
    /// with zero sizes in the local header) are bounded afterwards:
    /// exact CRC/sizes from the descriptor when it validates, else by
    /// the next header offset minus a 12-byte descriptor.
    static func scanLocalHeaders(_ archive: URL,
                                 control: ExtractControl = ExtractControl(),
                                 progress: @escaping ArchiveEngine.Progress = { _, _ in })
        throws -> [ZipEntry] {
        let size = ArchiveEngine.fileSize(archive)
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        var found: [(entry: ZipEntry, dataStart: Int64)] = []
        var offset: Int64 = 0
        let chunkSize = 1 << 20
        var carry = Data()
        var carryBase: Int64 = 0
        // End of the last known entry's data: signatures inside
        // compressed data must not become phantom entries, even across
        // chunk boundaries.
        var skipUntil: Int64 = 0
        while offset < size {
            try control.check()
            if size > 0 {
                progress(Double(offset) / Double(size), "Doctor · scanning local headers")
            }
            // Cap: a file full of fake PK signatures must not OOM the scan.
            if found.count >= 100_000 { break }
            try handle.seek(toOffset: UInt64(offset))
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            let buffer = carry + chunk
            var i = 0
            while i + 30 <= buffer.count {
                let absolute = carryBase + Int64(i)
                if absolute < skipUntil {
                    i += max(1, Int(min(skipUntil - absolute,
                                        Int64(buffer.count - i))))
                    continue
                }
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
                        // Non-UTF-8 names (flag bit 11 clear) fall back
                        // to Latin-1 instead of dropping the entry.
                        let name = String(data: nameData, encoding: .utf8)
                            ?? String(data: nameData, encoding: .isoLatin1) ?? ""
                        if !name.isEmpty,
                           name.unicodeScalars.allSatisfy({ $0.value >= 0x20 }) {
                            let dataStart = absolute + 30
                                + Int64(nameLength + extraLength)
                            found.append((entry: ZipEntry(
                                name: name, method: method, flags: flags, crc32: crc,
                                compressedSize: compressed,
                                uncompressedSize: uncompressed,
                                localHeaderOffset: absolute,
                                externalAttributes: 0),
                                          dataStart: dataStart))
                            if compressed > 0 {
                                skipUntil = max(skipUntil, dataStart + compressed)
                            }
                            if found.count >= 100_000 { break }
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
        // De-duplicate by offset (carry overlap re-sees headers), in order.
        var seen = Set<Int64>()
        var entries = found.filter { seen.insert($0.entry.localHeaderOffset).inserted }
        entries.sort { $0.entry.localHeaderOffset < $1.entry.localHeaderOffset }
        // Bound zero-size bit-3 entries: their data runs to a data
        // descriptor just before the next local header (or EOF/central
        // directory for the last one).
        for index in entries.indices {
            var entry = entries[index].entry
            let dataStart = entries[index].dataStart
            guard entry.flags & 0x0008 != 0, entry.compressedSize == 0,
                  !entry.isDirectory else { continue }
            let nextOffset = index + 1 < entries.count
                ? entries[index + 1].entry.localHeaderOffset : size
            // Search a little past the next header in case it is a
            // phantom signature inside this entry's data; the
            // descriptor only counts if its compressed-size field
            // exactly matches the distance from the data start.
            let searchLimit = index + 2 < entries.count
                ? entries[index + 2].entry.localHeaderOffset : size
            if let descriptor = try findDataDescriptor(
                handle: handle, dataStart: dataStart, limit: searchLimit,
                control: control) {
                entry.crc32 = descriptor.crc
                entry.compressedSize = descriptor.compressed
                entry.uncompressedSize = descriptor.uncompressed
            } else {
                // No signed descriptor: assume a 12-byte unsigned
                // descriptor before the next header.
                let dataEnd = max(dataStart, nextOffset - 12)
                entry.compressedSize = dataEnd - dataStart
                if nextOffset - 12 >= dataStart,
                   let fields = try? readExact(handle, at: nextOffset - 12,
                                               count: 12),
                   fields.count == 12,
                   Int64(fields.u32le(4)) == entry.compressedSize {
                    // Unsigned descriptor fields validate: exact values.
                    entry.crc32 = fields.u32le(0)
                    entry.uncompressedSize = Int64(fields.u32le(8))
                } else if entry.method == 0 {
                    entry.uncompressedSize = max(
                        0, entry.compressedSize - (entry.encrypted ? 12 : 0))
                }
            }
            entries[index].entry = entry
        }
        return entries.map { $0.entry }
    }

    /// Find a signed data descriptor (PK\x07\x08) for a bit-3 entry
    /// whose compressed-size field matches the data length exactly.
    private static func findDataDescriptor(handle: FileHandle, dataStart: Int64,
                                           limit: Int64,
                                           control: ExtractControl)
        throws -> (crc: UInt32, compressed: Int64, uncompressed: Int64)? {
        guard dataStart >= 0, limit >= dataStart + 16 else { return nil }
        var offset = dataStart
        var carry = Data()
        var carryBase = dataStart
        while offset < limit {
            try control.check()
            try handle.seek(toOffset: UInt64(offset))
            let chunk = try handle.read(
                upToCount: Int(min(Int64(1 << 20), limit - offset))) ?? Data()
            if chunk.isEmpty { break }
            let buffer = carry + chunk
            var i = 0
            while i + 16 <= buffer.count {
                if buffer[buffer.startIndex + i] == 0x50,
                   buffer.u32le(i) == 0x08074B50 {
                    let dataLength = carryBase + Int64(i) - dataStart
                    if dataLength >= 0 {
                        if Int64(buffer.u32le(i + 8)) == dataLength {
                            return (crc: buffer.u32le(i + 4),
                                    compressed: dataLength,
                                    uncompressed: Int64(buffer.u32le(i + 12)))
                        }
                        if i + 24 <= buffer.count,
                           Int64(exactly: buffer.u64le(i + 8)) == dataLength,
                           let uncompressed = Int64(exactly: buffer.u64le(i + 16)) {
                            return (crc: buffer.u32le(i + 4),
                                    compressed: dataLength,
                                    uncompressed: uncompressed)
                        }
                    }
                }
                i += 1
            }
            let keep = min(buffer.count, 24)
            carry = buffer.suffix(keep)
            carryBase = offset + Int64(chunk.count) - Int64(keep)
            offset += Int64(chunk.count)
        }
        return nil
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
                    let chunk = try tempHandle.read(upToCount: 256 * 1024) ?? Data()
                    if chunk.isEmpty { break }
                    try append(cipher.encrypt(chunk))
                }
            } else {
                while true {
                    let chunk = try tempHandle.read(upToCount: 256 * 1024) ?? Data()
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
            let chunk = try input.read(upToCount: 256 * 1024) ?? Data()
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
                let chunk = try input.read(upToCount: 256 * 1024) ?? Data()
                if chunk.isEmpty { break }
                try out.write(contentsOf: chunk)
                copied += Int64(chunk.count)
            }
            return (crc ^ 0xFFFF_FFFF, copied, 0)
        }
        return (crc ^ 0xFFFF_FFFF, compressed, 8)
    }
}
