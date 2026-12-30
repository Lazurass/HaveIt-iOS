import Foundation

// Feature 3 — Pack It: create ZIP or 7z from picked files/folders.
// ZIP: own writer, optional traditional ZipCrypto password (7z AES is stronger),
// optional byte-split into .001/.002 parts (join with any splitter tool
// or `cat`). 7z: PLzmaSDK, optional password (content+header encrypted),
// optional native multivolume split (.7z.001...).

enum PackFormat: String, CaseIterable, Identifiable {
    case zip = "ZIP"
    case sevenZ = "7Z"
    case tarGzip = "TAR.GZ"
    var id: String { rawValue }
    var fileExtension: String {
        switch self {
        case .zip: return "zip"
        case .sevenZ: return "7z"
        case .tarGzip: return "tar.gz"
        }
    }
}

enum PackEngine {
    static func collectFiles(from picked: [URL]) -> [(url: URL, archivePath: String)] {
        var result: [(URL, String)] = []
        let fm = FileManager.default
        for url in picked {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if !isDir.boolValue {
                result.append((url, url.lastPathComponent))
                continue
            }
            let base = url.lastPathComponent
            // Hidden files included: packing a folder must not silently
            // drop dotfiles inside it.
            if let enumerator = fm.enumerator(
                at: url, includingPropertiesForKeys: [.isRegularFileKey],
                options: []) {
                for case let file as URL in enumerator {
                    let values = try? file.resourceValues(forKeys: [.isRegularFileKey])
                    guard values?.isRegularFile == true else { continue }
                    let relative = file.path.hasPrefix(url.path + "/")
                        ? String(file.path.dropFirst(url.path.count + 1))
                        : file.lastPathComponent
                    result.append((file, base + "/" + relative))
                }
            }
        }
        // Duplicate archive paths (same file name picked from different
        // folders) get renamed name-1, name-2, … instead of producing
        // an archive with colliding entries.
        var seen = Set<String>()
        return result.map { url, path in
            guard seen.contains(path) else {
                seen.insert(path)
                return (url: url, archivePath: path)
            }
            let nsPath = path as NSString
            let directory = nsPath.deletingLastPathComponent
            let fileName = nsPath.lastPathComponent as NSString
            let ext = fileName.pathExtension
            let stem = ext.isEmpty ? fileName as String
                : fileName.deletingPathExtension
            var counter = 1
            var candidate: String
            repeat {
                let renamed = ext.isEmpty ? "\(stem)-\(counter)"
                    : "\(stem)-\(counter).\(ext)"
                candidate = directory.isEmpty ? renamed
                    : directory + "/" + renamed
                counter += 1
            } while seen.contains(candidate)
            seen.insert(candidate)
            return (url: url, archivePath: candidate)
        }
    }

    static func pack(picked: [URL], name: String, format: PackFormat,
                     password: String?, splitSize: Int64?, into directory: URL,
                     control: ExtractControl,
                     progress: @escaping ArchiveEngine.Progress) throws -> [URL] {
        let files = collectFiles(from: picked)
        guard !files.isEmpty else {
            if picked.isEmpty {
                throw ArchiveError.unsupported(
                    "No files to pack — pick at least one file or folder.")
            }
            throw ArchiveError.unsupported(
                "Nothing to pack — the picked folder(s) contain no files. Pick a folder with files in it, or pick files directly.")
        }
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        let cleanName = ArchiveEngine.sanitize(name)
        var output = directory.appendingPathComponent(
            "\(cleanName).\(format.fileExtension)")
        var counter = 1
        while FileManager.default.fileExists(atPath: output.path) {
            output = directory.appendingPathComponent(
                "\(cleanName)-\(counter).\(format.fileExtension)")
            counter += 1
        }
        do {
            switch format {
            case .zip:
                try ZipEngine.writeZip(files: files, to: output, password: password,
                                       control: control, progress: progress)
                if let splitSize, splitSize > 0,
                   ArchiveEngine.fileSize(output) > splitSize {
                    return try byteSplit(output, partSize: splitSize, control: control)
                }
                return [output]
            case .sevenZ:
                return try SevenZipEngine.pack7z(files: files, to: output,
                                                 password: password, splitSize: splitSize,
                                                 control: control, progress: progress)
            case .tarGzip:
                let tarTemp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("haveit-\(UUID().uuidString).tar")
                defer { try? FileManager.default.removeItem(at: tarTemp) }
                try TarWriter.writeTar(files: files, to: tarTemp,
                                       control: control, progress: progress)
                progress(0.9, "TAR.GZ · gzipping")
                try GzipWriter.gzip(tarTemp, to: output, control: control)
                if let splitSize, splitSize > 0,
                   ArchiveEngine.fileSize(output) > splitSize {
                    return try byteSplit(output, partSize: splitSize, control: control)
                }
                return [output]
            }
        } catch {
            // Partial output cleanup: output was a fresh name (deduped
            // above), so anything at output / output.NNN is ours.
            try? FileManager.default.removeItem(at: output)
            let contents = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)) ?? []
            for item in contents
            where item.lastPathComponent.hasPrefix(output.lastPathComponent + ".") {
                try? FileManager.default.removeItem(at: item)
            }
            throw error
        }
    }

    /// Byte-split into name.zip.001, .002, ... and delete the whole file.
    static func byteSplit(_ file: URL, partSize: Int64,
                          control: ExtractControl) throws -> [URL] {
        guard partSize > 0 else {
            throw ArchiveError.unsupported("Split size must be greater than zero.")
        }
        let directory = file.deletingLastPathComponent()
        // Delete stale parts from an earlier split of the same name so
        // they can't be mistaken for this run's parts.
        let existing = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        for item in existing
        where item.lastPathComponent.hasPrefix(file.lastPathComponent + ".") {
            let suffix = item.lastPathComponent.dropFirst(
                file.lastPathComponent.count + 1)
            if suffix.count == 3, suffix.allSatisfy({ $0.isNumber }) {
                try? FileManager.default.removeItem(at: item)
            }
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var parts: [URL] = []
        var index = 1
        do {
            while true {
                try control.check()
                let part = directory.appendingPathComponent(
                    String(format: "%@.%03d", file.lastPathComponent, index))
                FileManager.default.createFile(atPath: part.path, contents: Data())
                let out = try FileHandle(forWritingTo: part)
                var remaining = partSize
                var wrote: Int64 = 0
                do {
                    while remaining > 0 {
                        let chunk = try handle.read(
                            upToCount: Int(min(Int64(1 << 20), remaining))) ?? Data()
                        if chunk.isEmpty { break }
                        try out.write(contentsOf: chunk)
                        remaining -= Int64(chunk.count)
                        wrote += Int64(chunk.count)
                    }
                } catch {
                    try? out.close()
                    try? FileManager.default.removeItem(at: part)
                    throw error
                }
                try? out.close()
                if wrote == 0 {
                    try? FileManager.default.removeItem(at: part)
                    break
                }
                parts.append(part)
                index += 1
                if wrote < partSize { break }
            }
        } catch {
            // Failed/cancelled split: remove this run's parts, keep the
            // original whole file.
            for part in parts { try? FileManager.default.removeItem(at: part) }
            throw error
        }
        guard !parts.isEmpty else {
            throw ArchiveError.corrupt("split produced no parts; original file kept")
        }
        try? FileManager.default.removeItem(at: file)
        return parts
    }
}
