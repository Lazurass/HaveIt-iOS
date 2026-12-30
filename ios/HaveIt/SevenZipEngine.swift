import Foundation
import PLzmaSDK

// 7z / XZ / TAR.XZ via PLzmaSDK (LZMA SDK). Password-protected 7z listing
// and extraction, selective extraction, integrity test, and Pack It 7z
// creation with password + native multivolume split.

enum SevenZipEngine {
    private final class ProgressDelegate: PLzmaSDK.DecoderDelegate, PLzmaSDK.EncoderDelegate {
        let control: ExtractControl
        let progress: ArchiveEngine.Progress
        let label: String
        init(control: ExtractControl, label: String,
             progress: @escaping ArchiveEngine.Progress) {
            self.control = control
            self.label = label
            self.progress = progress
        }
        func decoder(decoder: PLzmaSDK.Decoder, path: String, progress: Double) {
            if control.cancelled { try? decoder.abort() }
            self.progress(progress, "\(label) · \(path)")
        }
        func encoder(encoder: PLzmaSDK.Encoder, path: String, progress: Double) {
            if control.cancelled { try? encoder.abort() }
            self.progress(progress, "\(label) · \(path)")
        }
    }

    private static func fileType(_ format: ArchiveFormat) -> PLzmaSDK.FileType {
        format == .sevenZ ? .sevenZ : .xz
    }

    /// macOS metadata (__MACOSX/…, AppleDouble ._* files): excluded
    /// from extraction instead of refusing the whole archive.
    static func isMacMetadata(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        if components.contains("__MACOSX") { return true }
        return components.last?.hasPrefix("._") == true
    }

    private static func hasPassword(_ password: String?) -> Bool {
        password != nil && !(password?.isEmpty ?? true)
    }

    /// Map a PLzma failure to a user-meaningful error. Encrypted items
    /// + no password = encrypted; encrypted items + a password that
    /// failed = wrong password. Anything else is damage — a corrupt
    /// archive must never be reported as password-protected (or the
    /// reverse). When items are unknown (header-encrypted archive
    /// won't even open/list), fall back to the exception text.
    private static func classify(_ error: PLzmaSDK.Exception,
                                 format: ArchiveFormat, password: String?,
                                 encryptedItems: Bool?) -> ArchiveError {
        let mentionsPassword = error.what.lowercased().contains("password")
            || error.reason.lowercased().contains("password")
            || error.what.lowercased().contains("encrypt")
            || error.reason.lowercased().contains("encrypt")
        if encryptedItems == true || (encryptedItems == nil && mentionsPassword) {
            return hasPassword(password) ? .wrongPassword : .encrypted
        }
        return .corrupt(
            "\(format.rawValue) archive is damaged or unsupported (\(error.what))")
    }

    private static func openDecoder(_ archive: URL, format: ArchiveFormat,
                                    password: String?,
                                    delegate: ProgressDelegate? = nil) throws -> PLzmaSDK.Decoder {
        do {
            let stream = try PLzmaSDK.InStream(path: try PLzmaSDK.Path(archive.path))
            let decoder = try PLzmaSDK.Decoder(stream: stream,
                                               fileType: fileType(format),
                                               delegate: delegate)
            if let password, !password.isEmpty {
                try decoder.setPassword(password)
            }
            guard try decoder.open() else {
                throw ArchiveError.corrupt("could not open \(format.rawValue) archive")
            }
            return decoder
        } catch let error as ArchiveError {
            throw error
        } catch let error as PLzmaSDK.Exception {
            throw classify(error, format: format, password: password,
                           encryptedItems: nil)
        }
    }

    private static func items(_ decoder: PLzmaSDK.Decoder, format: ArchiveFormat,
                              password: String?) throws -> [PLzmaSDK.Item] {
        do {
            let array = try decoder.items()
            var result: [PLzmaSDK.Item] = []
            var index: PLzmaSDK.Size = 0
            while index < array.count {
                result.append(try array.item(at: index))
                index += 1
            }
            return result
        } catch let error as PLzmaSDK.Exception {
            throw classify(error, format: format, password: password,
                           encryptedItems: nil)
        }
    }

    static func list(_ archive: URL, format: ArchiveFormat,
                     password: String?) throws -> [ArchiveEntry] {
        if format == .tarXz {
            let temp = try extractXzToTemp(archive, password: password)
            defer { try? FileManager.default.removeItem(at: temp) }
            return try TarEngine.list(temp)
        }
        let decoder = try openDecoder(archive, format: format, password: password)
        return try items(decoder, format: format, password: password).map { item in
            let path = (try? item.path().description) ?? ""
            return ArchiveEntry(path: item.isDir && !path.hasSuffix("/") ? path + "/" : path,
                                size: Int64(clamping: item.size),
                                compressedSize: Int64(clamping: item.packSize),
                                isDirectory: item.isDir,
                                encrypted: item.encrypted,
                                crc32: item.crc32)
        }
    }

    private static func extractXzToTemp(_ archive: URL, password: String?,
                                        delegate: ProgressDelegate? = nil) throws -> URL {
        // Unique temp directory: PLzma names the produced file after the
        // archive (foo.txz may become foo.tar or foo.txz.tar — don't
        // guess), so extract into an empty dir and find what appeared.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("haveit-xz-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let decoder = try openDecoder(archive, format: .xz, password: password,
                                      delegate: delegate)
        let ok: Bool
        do {
            ok = try decoder.extract(to: try PLzmaSDK.Path(dir.path))
        } catch let error as PLzmaSDK.Exception {
            throw classify(error, format: .xz, password: password,
                           encryptedItems: false)
        }
        guard ok else { throw ArchiveError.corrupt("XZ extraction failed") }
        let produced = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isRegularFileKey]))?
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .first
        guard let produced else {
            throw ArchiveError.corrupt("XZ payload not produced")
        }
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("haveit-\(UUID().uuidString).tar")
        try FileManager.default.moveItem(at: produced, to: temp)
        return temp
    }

    static func extract(_ archive: URL, format: ArchiveFormat, selected: Set<String>?,
                        into destination: URL, password: String?,
                        control: ExtractControl,
                        progress: @escaping ArchiveEngine.Progress) throws -> Int {
        if format == .tarXz {
            progress(nil, "TAR.XZ · decompressing")
            let delegate = ProgressDelegate(control: control, label: "TAR.XZ",
                                            progress: progress)
            let temp = try extractXzToTemp(archive, password: password,
                                           delegate: delegate)
            defer { try? FileManager.default.removeItem(at: temp) }
            if control.cancelled { throw ArchiveError.cancelled }
            return try TarEngine.extract(temp, selected: selected, into: destination,
                                         control: control, progress: progress)
        }
        let delegate = ProgressDelegate(control: control, label: format.rawValue,
                                        progress: progress)
        let decoder = try openDecoder(archive, format: format, password: password,
                                      delegate: delegate)
        let all = try items(decoder, format: format, password: password)
        // Exclude macOS metadata from extraction entirely.
        let visible = all.filter {
            !isMacMetadata((try? $0.path().description) ?? "")
        }
        // Zip-slip pre-check on what will actually be extracted.
        for item in visible {
            let path = (try? item.path().description) ?? ""
            if !item.isDir,
               ArchiveEngine.safeDestination(entryPath: path, in: destination) == nil {
                throw ArchiveError.unsupported(
                    "Archive contains an unsafe path (\(path)); extraction refused.")
            }
        }
        let wanted = visible.filter {
            ArchiveEngine.isSelected((try? $0.path().description) ?? "",
                                     in: selected)
        }
        let encryptedWanted = wanted.contains { $0.encrypted }
        if encryptedWanted, !hasPassword(password) {
            throw ArchiveError.encrypted
        }
        guard !wanted.isEmpty else {
            progress(1, "Done")
            return 0
        }
        let ok: Bool
        do {
            // Always extract an explicit item list so metadata stays out
            // even for "extract all".
            let array = try PLzmaSDK.ItemArray(items: wanted)
            ok = try decoder.extract(items: array,
                                     to: try PLzmaSDK.Path(destination.path))
        } catch let error as PLzmaSDK.Exception {
            if control.cancelled { throw ArchiveError.cancelled }
            throw classify(error, format: format, password: password,
                           encryptedItems: encryptedWanted)
        }
        guard ok else {
            if control.cancelled { throw ArchiveError.cancelled }
            if encryptedWanted, hasPassword(password) {
                throw ArchiveError.wrongPassword
            }
            throw ArchiveError.corrupt("\(format.rawValue) extraction failed")
        }
        progress(1, "Done")
        return wanted.filter { !$0.isDir }.count
    }

    /// Decompress a single-stream XZ file to an exact target path
    /// (DEB data.tar.xz payload). PLzma names output after the archive,
    /// so extract to a temp dir and move the produced file into place.
    static func decompressXz(_ archive: URL, to target: URL) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("haveit-xz-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let decoder = try openDecoder(archive, format: .xz, password: nil)
        let ok: Bool
        do {
            ok = try decoder.extract(to: try PLzmaSDK.Path(dir.path))
        } catch let error as PLzmaSDK.Exception {
            throw classify(error, format: .xz, password: nil,
                           encryptedItems: false)
        }
        guard ok else { throw ArchiveError.corrupt("XZ extraction failed") }
        let produced = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil))?.first
        guard let produced else {
            throw ArchiveError.corrupt("XZ payload not produced")
        }
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: produced, to: target)
    }

    /// Doctor integrity test. Returns true when every item verifies.
    /// The delegate aborts the native test when the user cancels.
    static func test(_ archive: URL, format: ArchiveFormat, password: String?,
                     control: ExtractControl = ExtractControl(),
                     progress: @escaping ArchiveEngine.Progress = { _, _ in }) throws -> Bool {
        let delegate = ProgressDelegate(control: control, label: format.rawValue,
                                        progress: progress)
        if format == .tarXz {
            let temp = try extractXzToTemp(archive, password: password,
                                           delegate: delegate)
            defer { try? FileManager.default.removeItem(at: temp) }
            if control.cancelled { throw ArchiveError.cancelled }
            _ = try TarEngine.list(temp)
            return true
        }
        let decoder = try openDecoder(archive, format: format, password: password,
                                      delegate: delegate)
        let all = try items(decoder, format: format, password: password)
        let encryptedItems = all.contains { $0.encrypted }
        if encryptedItems, !hasPassword(password) {
            throw ArchiveError.encrypted
        }
        let ok: Bool
        do {
            ok = try decoder.test()
        } catch let error as PLzmaSDK.Exception {
            if control.cancelled { throw ArchiveError.cancelled }
            throw classify(error, format: format, password: password,
                           encryptedItems: encryptedItems)
        }
        if control.cancelled { throw ArchiveError.cancelled }
        if !ok, encryptedItems, hasPassword(password) {
            throw ArchiveError.wrongPassword
        }
        return ok
    }

    // MARK: Pack It — create 7z (optional password, optional split)

    static func pack7z(files: [(url: URL, archivePath: String)], to output: URL,
                       password: String?, splitSize: Int64?,
                       control: ExtractControl,
                       progress: @escaping ArchiveEngine.Progress) throws -> [URL] {
        guard !files.isEmpty else {
            throw ArchiveError.unsupported("No files to pack — pick at least one file or folder.")
        }
        let splitting = splitSize != nil && (splitSize ?? 0) > 0
        if let splitSize, splitSize > Int64(UInt32.max) {
            // Never silently cap the part size the user asked for.
            throw ArchiveError.unsupported(
                "7Z split size over 4 GB isn't supported — pick a part size of 4 GB or less.")
        }
        let dir = output.deletingLastPathComponent()
        let base = output.deletingPathExtension().lastPathComponent
        func partURLs() -> [URL] {
            let contents = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil)) ?? []
            return contents
                .filter { $0.lastPathComponent.hasPrefix(base + ".7z.") }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        let outputExisted = FileManager.default.fileExists(atPath: output.path)
        if splitting {
            // Delete stale parts from an earlier pack with the same
            // name so only this run's parts are returned.
            for stale in partURLs() {
                try? FileManager.default.removeItem(at: stale)
            }
        }
        let delegate = ProgressDelegate(control: control, label: "Pack 7Z",
                                        progress: progress)
        do {
            let stream: PLzmaSDK.OutStream
            if splitting, let splitSize {
                stream = try PLzmaSDK.OutMultiStream(
                    directoryPath: try PLzmaSDK.Path(dir.path),
                    partName: base, partExtension: "7z",
                    format: .nameExt00x,
                    partSize: PLzmaSDK.Size(splitSize))
            } else {
                stream = try PLzmaSDK.OutStream(path: try PLzmaSDK.Path(output.path))
            }
            let encoder = try PLzmaSDK.Encoder(stream: stream, fileType: .sevenZ,
                                               method: .LZMA2, delegate: delegate)
            if let password, !password.isEmpty {
                try encoder.setPassword(password)
                try encoder.setShouldEncryptContent(true)
                try encoder.setShouldEncryptHeader(true)
            }
            for file in files {
                try control.check()
                try encoder.add(path: try PLzmaSDK.Path(file.url.path),
                                mode: .default,
                                archivePath: try PLzmaSDK.Path(file.archivePath))
            }
            guard try encoder.open() else {
                throw ArchiveError.corrupt("could not create 7z archive")
            }
            guard try encoder.compress() else {
                if control.cancelled { throw ArchiveError.cancelled }
                throw ArchiveError.corrupt("7z compression failed")
            }
        } catch let error as ArchiveError {
            // No partial output left behind on failure/cancel.
            if splitting {
                for part in partURLs() { try? FileManager.default.removeItem(at: part) }
            } else if !outputExisted {
                try? FileManager.default.removeItem(at: output)
            }
            throw error
        } catch let error as PLzmaSDK.Exception {
            if splitting {
                for part in partURLs() { try? FileManager.default.removeItem(at: part) }
            } else if !outputExisted {
                try? FileManager.default.removeItem(at: output)
            }
            if control.cancelled { throw ArchiveError.cancelled }
            throw ArchiveError.corrupt("7z pack failed: \(error.what) \(error.reason)")
        }
        progress(1, "Done")
        if splitting {
            let parts = partURLs()
            guard !parts.isEmpty else {
                throw ArchiveError.corrupt("7z split produced no parts")
            }
            return parts
        }
        guard FileManager.default.fileExists(atPath: output.path) else {
            throw ArchiveError.corrupt("7z pack produced no archive")
        }
        return [output]
    }
}
