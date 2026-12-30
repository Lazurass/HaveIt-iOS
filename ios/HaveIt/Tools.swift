import Compression
import CryptoKit
import Foundation
import Security

// v0.3 tools: saved passwords (Keychain), checksum, join split parts,
// batch extract, convert archive, TAR.GZ writer for Pack/Convert.

// MARK: Saved passwords (Keychain)

enum PasswordStore {
    private static let service = "com.lazurass.haveit.passwords"

    static func all() -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else {
            if status != errSecItemNotFound {
                HaveLog.log("Keychain read failed OSStatus=\(status)")
            }
            return []
        }
        if let datas = result as? [Data] {
            return datas.compactMap { String(data: $0, encoding: .utf8) }
        }
        if let items = result as? [[String: Any]] {
            return items.compactMap { item in
                guard let data = item[kSecValueData as String] as? Data else { return nil }
                return String(data: data, encoding: .utf8)
            }
        }
        return []
    }

    /// Returns true when the password is saved (or already was).
    @discardableResult
    static func save(_ password: String) -> Bool {
        guard !password.isEmpty else { return false }
        if all().contains(password) { return true }
        let attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: UUID().uuidString,
            kSecValueData as String: Data(password.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemAdd(attrs as CFDictionary, nil)
        guard status == errSecSuccess else {
            HaveLog.log("Keychain save failed OSStatus=\(status)")
            return false
        }
        HaveLog.log("saved archive password to Keychain (\(all().count) saved)")
        return true
    }

    @discardableResult
    static func clearAll() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            HaveLog.log("Keychain clear failed OSStatus=\(status)")
            return false
        }
        HaveLog.log("cleared saved passwords")
        return true
    }

    static var count: Int { all().count }
}

// MARK: Checksum

enum Checksum {
    static func hashes(of url: URL, control: ExtractControl,
                       progress: ArchiveEngine.Progress? = nil) throws
        -> (sha256: String, md5: String, size: Int64) {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let total = ArchiveEngine.fileSize(url)
            var sha = SHA256()
            var md5 = Insecure.MD5()
            var size: Int64 = 0
            while true {
                try control.check()
                guard let chunk = try handle.read(upToCount: 1 << 20),
                      !chunk.isEmpty else { break }
                sha.update(data: chunk)
                md5.update(data: chunk)
                size += Int64(chunk.count)
                if let progress, total > 0 {
                    progress(min(0.99, Double(size) / Double(total)),
                             "Checksum · \(url.lastPathComponent)")
                }
            }
            try control.check()
            func hex(_ digest: some Sequence<UInt8>) -> String {
                digest.map { String(format: "%02x", $0) }.joined()
            }
            return (hex(sha.finalize()), hex(md5.finalize()), size)
        } catch {
            throw ArchiveError.ioFailure(
                error, context: "Couldn't read \(url.lastPathComponent)")
        }
    }
}

// MARK: Join split parts (.001/.002/...)

enum JoinParts {
    /// Sort parts by numeric suffix, verify the sequence (gaps,
    /// duplicates are surfaced by name), concat stream.
    /// Partial output is deleted on any failure/cancel.
    static func join(parts: [URL], into directory: URL,
                     control: ExtractControl,
                     progress: @escaping ArchiveEngine.Progress) throws -> URL {
        func partNumber(_ url: URL) -> Int? {
            let ext = url.pathExtension
            guard ext.count >= 2, ext.allSatisfy({ $0.isNumber }) else { return nil }
            return Int(ext)
        }
        let sorted = parts.sorted {
            (partNumber($0) ?? Int.max) < (partNumber($1) ?? Int.max)
        }
        guard sorted.count >= 2, sorted.allSatisfy({ partNumber($0) != nil }) else {
            throw ArchiveError.unsupported(
                "Pick the split parts (.001, .002, …) — at least two numbered parts.")
        }
        let numbers = sorted.compactMap(partNumber)
        if Set(numbers).count != numbers.count {
            let duplicate = numbers.first { n in numbers.filter { $0 == n }.count > 1 } ?? 0
            throw ArchiveError.corrupt(
                "Part .\(String(format: "%03d", duplicate)) was picked twice — pick each part once.")
        }
        guard numbers.first == 1 else {
            throw ArchiveError.corrupt(
                "First part (.001) is missing — the earliest part picked is .\(String(format: "%03d", numbers.first ?? 0)).")
        }
        for (index, number) in numbers.enumerated() where number != index + 1 {
            throw ArchiveError.corrupt(
                "Part .\(String(format: "%03d", index + 1)) is missing — the sequence jumps to .\(String(format: "%03d", number)). Pick every part.")
        }
        for part in sorted.dropLast() where ArchiveEngine.fileSize(part) == 0 {
            throw ArchiveError.corrupt(
                "Part \(part.lastPathComponent) is empty — re-download that part.")
        }
        var baseName = sorted[0].deletingPathExtension().lastPathComponent
        if baseName.isEmpty { baseName = "joined" }
        let total = ArchiveEngine.saturatingSum(sorted.map {
            ArchiveEngine.fileSize($0)
        })
        let free = ArchiveEngine.freeSpace()
        if total > free {
            throw ArchiveError.notEnoughSpace(needed: total, free: free)
        }
        do {
            try FileManager.default.createDirectory(at: directory,
                                                    withIntermediateDirectories: true)
        } catch {
            throw ArchiveError.ioFailure(error, context: "Couldn't create the join folder")
        }
        var output = directory.appendingPathComponent(baseName)
        var counter = 1
        while FileManager.default.fileExists(atPath: output.path) {
            let ext = (baseName as NSString).pathExtension
            let stem = (baseName as NSString).deletingPathExtension
            output = directory.appendingPathComponent(
                ext.isEmpty ? "\(stem)-\(counter)" : "\(stem)-\(counter).\(ext)")
            counter += 1
        }
        var createdFile = false
        do {
            guard FileManager.default.createFile(atPath: output.path,
                                                 contents: Data()) else {
                throw ArchiveError.io(
                    "Couldn't create \(output.lastPathComponent) — the folder may be read-only or the storage is full.")
            }
            createdFile = true
            let out = try FileHandle(forWritingTo: output)
            defer { try? out.close() }
            var done: Int64 = 0
            for part in sorted {
                try control.check()
                progress(Double(done) / Double(max(1, total)),
                         "Join · \(part.lastPathComponent)")
                let handle = try FileHandle(forReadingFrom: part)
                defer { try? handle.close() }
                while true {
                    try control.check()
                    guard let chunk = try handle.read(upToCount: 1 << 20),
                          !chunk.isEmpty else { break }
                    try out.write(contentsOf: chunk)
                    done += Int64(chunk.count)
                }
            }
            try out.synchronize()
            HaveLog.log("joined \(sorted.count) parts -> \(output.lastPathComponent) (\(done) bytes)")
            progress(1, "Done")
            return output
        } catch {
            if createdFile { try? FileManager.default.removeItem(at: output) }
            throw ArchiveError.ioFailure(
                error, context: "Couldn't join the parts", needed: total)
        }
    }
}

// MARK: Batch extract

enum BatchExtract {
    struct Result {
        var lines: [String]
        var extracted: Int
        var failed: Int
    }

    /// Archives are imported to the Inbox here (no-op for Inbox files) so
    /// import failures are counted and reported per file instead of being
    /// silently dropped by a caller's compactMap. Each password attempt
    /// gets a fresh destination folder; a failed attempt's partial output
    /// is removed before the next password is tried.
    static func run(archives: [URL], into parent: URL,
                    control: ExtractControl,
                    progress: @escaping ArchiveEngine.Progress) -> Result {
        var lines: [String] = []
        var extracted = 0
        var failed = 0
        let savedPasswords = PasswordStore.all()
        for (index, picked) in archives.enumerated() {
            if control.cancelled {
                lines.append("Cancelled after \(index) of \(archives.count).")
                break
            }
            let base = Double(index) / Double(max(1, archives.count))
            progress(base, "Batch \(index + 1)/\(archives.count) · \(picked.lastPathComponent)")
            let archive: URL
            do {
                archive = try AppDirs.preparePickedArchive(picked)
            } catch {
                failed += 1
                lines.append("✗ \(picked.lastPathComponent) — couldn't import: \(ArchiveError.humanMessage(for: error))")
                continue
            }
            HaveLog.breadcrumb("batch extract \(archive.lastPathComponent)")
            // Try no password, then each saved password.
            var lastError: Error?
            var count: Int?
            var destination: URL?
            for password in [nil] + savedPasswords.map({ Optional($0) }) {
                let attemptDestination = ArchiveEngine.dedupedFolder(
                    ArchiveEngine.baseName(of: archive), in: parent)
                do {
                    count = try ArchiveEngine.extract(
                        archive, selected: nil, into: attemptDestination,
                        password: password, control: control) { fraction, label in
                        let overall = base + (fraction ?? 0)
                            / Double(max(1, archives.count))
                        progress(overall, label)
                    }
                    destination = attemptDestination
                    lastError = nil
                    break
                } catch let error as ArchiveError {
                    lastError = error
                    try? FileManager.default.removeItem(at: attemptDestination)
                    if case .cancelled = error { break }
                    if case .encrypted = error { continue }
                    if case .wrongPassword = error { continue }
                    break
                } catch {
                    lastError = error
                    try? FileManager.default.removeItem(at: attemptDestination)
                    break
                }
            }
            if let count, let destination {
                extracted += 1
                lines.append("✓ \(archive.lastPathComponent) — \(count) files → \(destination.lastPathComponent)")
            } else {
                failed += 1
                lines.append("✗ \(archive.lastPathComponent) — \(lastError.map { ArchiveError.humanMessage(for: $0) } ?? "failed")")
                if let archiveError = lastError as? ArchiveError,
                   case .cancelled = archiveError { break }
            }
        }
        progress(1, "Done")
        return Result(lines: lines, extracted: extracted, failed: failed)
    }
}

// MARK: TAR + GZIP writers (Pack It / Convert)

enum TarWriter {
    static func writeTar(files: [(url: URL, archivePath: String)], to output: URL,
                         control: ExtractControl,
                         progress: @escaping ArchiveEngine.Progress) throws {
        var createdFile = false
        do {
            guard FileManager.default.createFile(atPath: output.path,
                                                 contents: Data()) else {
                throw ArchiveError.io(
                    "Couldn't create \(output.lastPathComponent) — the folder may be read-only or the storage is full.")
            }
            createdFile = true
            let out = try FileHandle(forWritingTo: output)
            defer { try? out.close() }
            let total = max(1, ArchiveEngine.saturatingSum(files.map {
                ArchiveEngine.fileSize($0.url)
            }))
            var done: Int64 = 0
            for file in files {
                try control.check()
                progress(Double(done) / Double(total), "TAR · \(file.archivePath)")
                let size = ArchiveEngine.fileSize(file.url)
                done = ArchiveEngine.saturatingAdd(done, size)
                var name = file.archivePath
                var prefix = ""
                if name.utf8.count > 100 {
                    // ustar prefix split at a slash; fall back to GNU longname.
                    if let slash = name.lastIndex(of: "/"),
                       name[..<slash].utf8.count <= 155,
                       name[name.index(after: slash)...].utf8.count <= 100 {
                        prefix = String(name[..<slash])
                        name = String(name[name.index(after: slash)...])
                    } else {
                        let longName = Data((file.archivePath + "\0").utf8)
                        try out.write(contentsOf: header(name: "././@LongLink",
                                                         size: Int64(longName.count),
                                                         type: UInt8(ascii: "L"), prefix: ""))
                        try out.write(contentsOf: longName)
                        try writePadding(out, size: Int64(longName.count))
                        name = String(file.archivePath.prefix(100))
                    }
                }
                try out.write(contentsOf: header(name: name, size: size,
                                                 type: UInt8(ascii: "0"), prefix: prefix))
                let input = try FileHandle(forReadingFrom: file.url)
                var remaining = size
                while remaining > 0 {
                    try control.check()
                    guard let chunk = try input.read(
                            upToCount: Int(min(Int64(256 * 1024), remaining))),
                          !chunk.isEmpty else {
                        throw ArchiveError.io(
                            "\(file.archivePath) changed size while packing — try again.")
                    }
                    try out.write(contentsOf: chunk)
                    remaining -= Int64(chunk.count)
                }
                try? input.close()
                try writePadding(out, size: size)
            }
            try out.write(contentsOf: Data(count: 1024)) // two zero blocks
            progress(1, "Done")
        } catch {
            if createdFile { try? FileManager.default.removeItem(at: output) }
            throw ArchiveError.ioFailure(error, context: "Couldn't write the TAR archive")
        }
    }

    private static func writePadding(_ out: FileHandle, size: Int64) throws {
        let pad = (512 - (size % 512)) % 512
        if pad > 0 { try out.write(contentsOf: Data(count: Int(pad))) }
    }

    private static func header(name: String, size: Int64, type: UInt8,
                               prefix: String) -> Data {
        var block = Data(count: 512)
        func put(_ string: String, at offset: Int, length: Int) {
            let bytes = Array(string.utf8.prefix(length))
            block.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
        func putOctal(_ value: Int64, at offset: Int, length: Int) {
            let text = String(format: "%0\(length - 1)llo", value)
            put(text, at: offset, length: length - 1)
        }
        put(name, at: 0, length: 100)
        putOctal(0o644, at: 100, length: 8)
        putOctal(0, at: 108, length: 8)
        putOctal(0, at: 116, length: 8)
        putOctal(size, at: 124, length: 12)
        putOctal(0, at: 136, length: 12)
        for i in 148..<156 { block[i] = 0x20 }
        block[156] = type
        put("ustar", at: 257, length: 6)
        put("00", at: 263, length: 2)
        if !prefix.isEmpty { put(prefix, at: 345, length: 155) }
        let checksum = block.reduce(0) { $0 + Int($1) }
        put(String(format: "%06o", checksum), at: 148, length: 6)
        block[154] = 0
        block[155] = 0x20
        return block
    }
}

enum GzipWriter {
    static func gzip(_ source: URL, to output: URL,
                     control: ExtractControl) throws {
        var createdFile = false
        do {
            guard FileManager.default.createFile(atPath: output.path,
                                                 contents: Data()) else {
                throw ArchiveError.io(
                    "Couldn't create \(output.lastPathComponent) — the folder may be read-only or the storage is full.")
            }
            createdFile = true
            let out = try FileHandle(forWritingTo: output)
            defer { try? out.close() }
            try out.write(contentsOf: Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0xFF]))
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            var crc: UInt32 = 0xFFFF_FFFF
            var size: Int64 = 0
            var writeError: Error?
            let filter = try OutputFilter(.compress, using: .zlib) { data in
                guard let data, !data.isEmpty else { return }
                do { try out.write(contentsOf: data) }
                catch { if writeError == nil { writeError = error } }
            }
            while true {
                try control.check()
                if let writeError { throw writeError }
                guard let chunk = try input.read(upToCount: 256 * 1024),
                      !chunk.isEmpty else { break }
                crc = CRC32.update(crc, data: chunk)
                size += Int64(chunk.count)
                try filter.write(chunk)
            }
            try filter.finalize()
            if let writeError { throw writeError }
            var trailer = Data()
            let finalCRC = crc ^ 0xFFFF_FFFF
            for i in 0..<4 { trailer.append(UInt8((finalCRC >> (8 * i)) & 0xFF)) }
            let isize = UInt32(truncatingIfNeeded: size)
            for i in 0..<4 { trailer.append(UInt8((isize >> (8 * i)) & 0xFF)) }
            try out.write(contentsOf: trailer)
        } catch {
            if createdFile { try? FileManager.default.removeItem(at: output) }
            throw ArchiveError.ioFailure(error, context: "Couldn't write the GZIP archive")
        }
    }
}

// MARK: Convert archive (extract to temp, repack)

enum ConvertArchive {
    enum Target: String, CaseIterable, Identifiable {
        case zip = "ZIP"
        case sevenZ = "7Z"
        case tarGzip = "TAR.GZ"
        var id: String { rawValue }
        var ext: String {
            switch self {
            case .zip: return "zip"
            case .sevenZ: return "7z"
            case .tarGzip: return "tar.gz"
            }
        }
    }

    static func convert(_ archive: URL, to target: Target,
                        password: String?, into directory: URL,
                        control: ExtractControl,
                        progress: @escaping ArchiveEngine.Progress) throws -> URL {
        HaveLog.breadcrumb("convert \(archive.lastPathComponent) -> \(target.rawValue)")
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("haveit-convert-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        progress(0.05, "Convert · extracting")
        _ = try ArchiveEngine.extract(archive, selected: nil, into: temp,
                                      password: password, control: control) { fraction, label in
            progress(0.05 + (fraction ?? 0) * 0.45, label)
        }
        let files = PackEngine.collectFiles(from: [temp])
            .map { (url: $0.url, archivePath: String($0.archivePath.dropFirst(
                temp.lastPathComponent.count + 1))) }
        guard !files.isEmpty else {
            throw ArchiveError.corrupt("nothing to convert — archive was empty")
        }
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        let base = ArchiveEngine.baseName(of: archive)
        var output = directory.appendingPathComponent("\(base).\(target.ext)")
        var counter = 1
        while FileManager.default.fileExists(atPath: output.path) {
            output = directory.appendingPathComponent("\(base)-\(counter).\(target.ext)")
            counter += 1
        }
        let packProgress: ArchiveEngine.Progress = { fraction, label in
            progress(0.5 + (fraction ?? 0) * 0.5, label)
        }
        do {
        switch target {
        case .zip:
            try ZipEngine.writeZip(files: files, to: output,
                                   control: control, progress: packProgress)
        case .sevenZ:
            _ = try SevenZipEngine.pack7z(files: files, to: output, password: nil,
                                          splitSize: nil, control: control,
                                          progress: packProgress)
        case .tarGzip:
            let tarTemp = FileManager.default.temporaryDirectory
                .appendingPathComponent("haveit-\(UUID().uuidString).tar")
            defer { try? FileManager.default.removeItem(at: tarTemp) }
            try TarWriter.writeTar(files: files, to: tarTemp,
                                   control: control, progress: packProgress)
            progress(0.9, "Convert · gzipping")
            try GzipWriter.gzip(tarTemp, to: output, control: control)
        }
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
        HaveLog.log("converted \(archive.lastPathComponent) -> \(output.lastPathComponent)")
        progress(1, "Done")
        return output
    }
}
