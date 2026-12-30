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
            if password == nil || password?.isEmpty == true {
                throw ArchiveError.encrypted
            }
            throw ArchiveError.corrupt("\(format.rawValue): \(error.what) \(error.reason)")
        }
    }

    private static func items(_ decoder: PLzmaSDK.Decoder) throws -> [PLzmaSDK.Item] {
        let array = try decoder.items()
        var result: [PLzmaSDK.Item] = []
        var index: PLzmaSDK.Size = 0
        while index < array.count {
            result.append(try array.item(at: index))
            index += 1
        }
        return result
    }

    static func list(_ archive: URL, format: ArchiveFormat,
                     password: String?) throws -> [ArchiveEntry] {
        if format == .tarXz {
            let temp = try extractXzToTemp(archive, password: password)
            defer { try? FileManager.default.removeItem(at: temp) }
            return try TarEngine.list(temp)
        }
        let decoder = try openDecoder(archive, format: format, password: password)
        return try items(decoder).map { item in
            let path = (try? item.path().description) ?? ""
            return ArchiveEntry(path: item.isDir && !path.hasSuffix("/") ? path + "/" : path,
                                size: Int64(clamping: item.size),
                                compressedSize: Int64(clamping: item.packSize),
                                isDirectory: item.isDir,
                                encrypted: item.encrypted,
                                crc32: item.crc32)
        }
    }

    private static func extractXzToTemp(_ archive: URL, password: String?) throws -> URL {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("haveit-\(UUID().uuidString).tar")
        let dir = temp.deletingLastPathComponent()
        let decoder = try openDecoder(archive, format: .xz, password: password)
        let ok = try decoder.extract(to: try PLzmaSDK.Path(dir.path))
        guard ok else { throw ArchiveError.corrupt("XZ extraction failed") }
        // PLzmaSDK names the single XZ item after the archive (minus .xz);
        // find the produced file and normalize it to our temp name.
        var base = archive.lastPathComponent
        if base.lowercased().hasSuffix(".xz") { base = String(base.dropLast(3)) }
        let produced = dir.appendingPathComponent(base)
        if produced.path != temp.path, FileManager.default.fileExists(atPath: produced.path) {
            try? FileManager.default.removeItem(at: temp)
            try FileManager.default.moveItem(at: produced, to: temp)
        }
        guard FileManager.default.fileExists(atPath: temp.path) else {
            throw ArchiveError.corrupt("XZ payload not produced")
        }
        return temp
    }

    static func extract(_ archive: URL, format: ArchiveFormat, selected: Set<String>?,
                        into destination: URL, password: String?,
                        control: ExtractControl,
                        progress: @escaping ArchiveEngine.Progress) throws -> Int {
        if format == .tarXz {
            progress(nil, "TAR.XZ · decompressing")
            let temp = try extractXzToTemp(archive, password: password)
            defer { try? FileManager.default.removeItem(at: temp) }
            return try TarEngine.extract(temp, selected: selected, into: destination,
                                         control: control, progress: progress)
        }
        let delegate = ProgressDelegate(control: control, label: format.rawValue,
                                        progress: progress)
        let decoder = try openDecoder(archive, format: format, password: password,
                                      delegate: delegate)
        let all = try items(decoder)
        // Zip-slip pre-check.
        for item in all {
            let path = (try? item.path().description) ?? ""
            if !item.isDir,
               ArchiveEngine.safeDestination(entryPath: path, in: destination) == nil {
                throw ArchiveError.unsupported(
                    "Archive contains an unsafe path (\(path)); extraction refused.")
            }
        }
        if all.contains(where: { $0.encrypted }), password == nil || password?.isEmpty == true {
            throw ArchiveError.encrypted
        }
        let ok: Bool
        do {
            if let selected {
                let wanted = all.filter {
                    ArchiveEngine.isSelected((try? $0.path().description) ?? "",
                                             in: selected)
                }
                let array = try PLzmaSDK.ItemArray(items: wanted)
                ok = try decoder.extract(items: array,
                                         to: try PLzmaSDK.Path(destination.path))
                guard ok else {
                    if control.cancelled { throw ArchiveError.cancelled }
                    throw ArchiveError.corrupt("\(format.rawValue) extraction failed")
                }
                progress(1, "Done")
                return wanted.filter { !$0.isDir }.count
            }
            ok = try decoder.extract(to: try PLzmaSDK.Path(destination.path))
        } catch let error as PLzmaSDK.Exception {
            if control.cancelled { throw ArchiveError.cancelled }
            if password != nil, !(password?.isEmpty ?? true) {
                throw ArchiveError.wrongPassword
            }
            throw ArchiveError.corrupt("\(format.rawValue) extraction failed: \(error.what)")
        }
        guard ok else {
            if control.cancelled { throw ArchiveError.cancelled }
            throw ArchiveError.corrupt("\(format.rawValue) extraction failed")
        }
        progress(1, "Done")
        return all.filter { !$0.isDir }.count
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
        let ok = try decoder.extract(to: try PLzmaSDK.Path(dir.path))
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
    static func test(_ archive: URL, format: ArchiveFormat, password: String?) throws -> Bool {
        if format == .tarXz {
            let temp = try extractXzToTemp(archive, password: password)
            defer { try? FileManager.default.removeItem(at: temp) }
            _ = try TarEngine.list(temp)
            return true
        }
        let decoder = try openDecoder(archive, format: format, password: password)
        return try decoder.test()
    }

    // MARK: Pack It — create 7z (optional password, optional split)

    static func pack7z(files: [(url: URL, archivePath: String)], to output: URL,
                       password: String?, splitSize: Int64?,
                       control: ExtractControl,
                       progress: @escaping ArchiveEngine.Progress) throws -> [URL] {
        let delegate = ProgressDelegate(control: control, label: "Pack 7Z",
                                        progress: progress)
        do {
            let stream: PLzmaSDK.OutStream
            if let splitSize, splitSize > 0 {
                let dir = output.deletingLastPathComponent()
                let base = output.deletingPathExtension().lastPathComponent
                stream = try PLzmaSDK.OutMultiStream(
                    directoryPath: try PLzmaSDK.Path(dir.path),
                    partName: base, partExtension: "7z",
                    format: .nameExt00x,
                    partSize: PLzmaSDK.Size(min(splitSize, Int64(UInt32.max))))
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
            throw error
        } catch let error as PLzmaSDK.Exception {
            throw ArchiveError.corrupt("7z pack failed: \(error.what) \(error.reason)")
        }
        progress(1, "Done")
        if let splitSize, splitSize > 0 {
            let dir = output.deletingLastPathComponent()
            let base = output.deletingPathExtension().lastPathComponent
            let contents = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil)) ?? []
            return contents
                .filter { $0.lastPathComponent.hasPrefix(base + ".7z.") }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        return [output]
    }
}
