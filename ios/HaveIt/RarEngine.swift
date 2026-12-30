import Foundation
import UnrarKit

// RAR / RAR5 via UnrarKit (UnRAR engine). Listing, selective extraction
// (extractData per file, CRC-verified), password support.

enum RarEngine {
    private static func open(_ archive: URL, password: String?) throws -> URKArchive {
        let rar: URKArchive
        do {
            rar = try URKArchive(url: archive)
        } catch {
            throw ArchiveError.corrupt(
                "UnRAR could not open this file (\(error.localizedDescription))")
        }
        if let password, !password.isEmpty { rar.password = password }
        return rar
    }

    static func list(_ archive: URL, password: String?) throws -> [ArchiveEntry] {
        let rar = try open(archive, password: password)
        let infos: [URKFileInfo]
        do {
            infos = try rar.listFileInfo()
        } catch {
            if rar.isPasswordProtected(), password == nil {
                throw ArchiveError.encrypted
            }
            throw ArchiveError.corrupt(
                "could not list RAR contents (\(error.localizedDescription))")
        }
        return infos.map {
            ArchiveEntry(path: $0.filename, size: $0.uncompressedSize,
                         compressedSize: $0.compressedSize,
                         isDirectory: $0.isDirectory,
                         encrypted: $0.isEncryptedWithPassword,
                         crc32: ($0.value(forKey: "CRC") as? NSNumber)?.uint32Value ?? 0)
        }
    }

    static func extract(_ archive: URL, selected: Set<String>?, into destination: URL,
                        password: String?, control: ExtractControl,
                        progress: @escaping ArchiveEngine.Progress) throws -> Int {
        let rar = try open(archive, password: password)
        if rar.isPasswordProtected() {
            guard let password, !password.isEmpty else { throw ArchiveError.encrypted }
            if !rar.validatePassword() { throw ArchiveError.wrongPassword }
        }
        let infos: [URKFileInfo]
        do {
            infos = try rar.listFileInfo()
        } catch {
            throw ArchiveError.corrupt(
                "could not list RAR contents (\(error.localizedDescription))")
        }
        let wanted = infos.filter {
            !$0.isDirectory && ArchiveEngine.isSelected($0.filename, in: selected)
        }
        // Zip-slip pre-check before extracting anything.
        for info in wanted
        where ArchiveEngine.safeDestination(entryPath: info.filename, in: destination) == nil {
            throw ArchiveError.unsupported(
                "RAR contains an unsafe path (\(info.filename)); extraction refused.")
        }
        if selected == nil {
            // Whole archive: use UnRAR's streaming extractor.
            let nsProgress = Progress(totalUnitCount: 100)
            rar.progress = nsProgress
            let observation = nsProgress.observe(\.fractionCompleted) { observed, _ in
                if control.cancelled {
                    observed.cancel()
                } else {
                    progress(observed.fractionCompleted, "RAR · \(archive.lastPathComponent)")
                }
            }
            defer { observation.invalidate() }
            do {
                try rar.extractFiles(to: destination.path, overwrite: true)
            } catch {
                if control.cancelled { throw ArchiveError.cancelled }
                throw ArchiveError.corrupt(
                    "UnRAR extraction failed — archive may be damaged (\(error.localizedDescription))")
            }
            progress(1, "Done")
            return wanted.count
        }
        var count = 0
        for (index, info) in wanted.enumerated() {
            try control.check()
            progress(Double(index) / Double(max(1, wanted.count)), "RAR · \(info.filename)")
            guard let target = ArchiveEngine.safeDestination(entryPath: info.filename,
                                                             in: destination) else { continue }
            // extractData loads the whole file into memory — refuse
            // entries big enough to jetsam the app, say so honestly.
            guard info.uncompressedSize <= 512 * 1024 * 1024 else {
                throw ArchiveError.unsupported(
                    "\(info.filename) is over 512 MB; selective RAR extract would load it into memory. Use Extract all instead (streams).")
            }
            let data: Data
            do {
                data = try rar.extractData(info)
            } catch {
                throw ArchiveError.corrupt(
                    "could not extract \(info.filename) (\(error.localizedDescription))")
            }
            let expectedCRC = (info.value(forKey: "CRC") as? NSNumber)?.uint32Value ?? 0
            if expectedCRC != 0, CRC32.checksum(data: data) != expectedCRC {
                throw ArchiveError.corrupt("CRC mismatch for \(info.filename)")
            }
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: target)
            count += 1
        }
        progress(1, "Done")
        return count
    }
}
