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
            if let enumerator = fm.enumerator(
                at: url, includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]) {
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
        return result
    }

    static func pack(picked: [URL], name: String, format: PackFormat,
                     password: String?, splitSize: Int64?, into directory: URL,
                     control: ExtractControl,
                     progress: @escaping ArchiveEngine.Progress) throws -> [URL] {
        let files = collectFiles(from: picked)
        guard !files.isEmpty else {
            throw ArchiveError.unsupported("No files to pack — pick at least one file or folder.")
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
    }

    /// Byte-split into name.zip.001, .002, ... and delete the whole file.
    static func byteSplit(_ file: URL, partSize: Int64,
                          control: ExtractControl) throws -> [URL] {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var parts: [URL] = []
        var index = 1
        while true {
            try control.check()
            let part = file.deletingLastPathComponent().appendingPathComponent(
                String(format: "%@.%03d", file.lastPathComponent, index))
            FileManager.default.createFile(atPath: part.path, contents: Data())
            let out = try FileHandle(forWritingTo: part)
            var remaining = partSize
            var wrote: Int64 = 0
            while remaining > 0 {
                let chunk = handle.readData(ofLength: Int(min(Int64(1 << 20), remaining)))
                if chunk.isEmpty { break }
                try out.write(contentsOf: chunk)
                remaining -= Int64(chunk.count)
                wrote += Int64(chunk.count)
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
        try? FileManager.default.removeItem(at: file)
        return parts
    }
}
