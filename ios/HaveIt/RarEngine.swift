import Foundation
import UnrarKit

// RAR / RAR5 via UnrarKit (UnRAR engine). Listing, per-file extraction
// (extractData per file; UnRAR verifies CRC internally), password support.

enum RarEngine {
    /// macOS metadata (__MACOSX/…, AppleDouble ._* files): skipped on
    /// extract instead of refusing the whole archive.
    static func isMacMetadata(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        if components.contains("__MACOSX") { return true }
        return components.last?.hasPrefix("._") == true
    }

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

    private static func listInfos(_ rar: URKArchive,
                                  password: String?) throws -> [URKFileInfo] {
        do {
            return try rar.listFileInfo()
        } catch {
            if rar.isPasswordProtected() {
                // No password yet vs a password that didn't work are
                // different prompts in the UI.
                if password == nil || password?.isEmpty == true {
                    throw ArchiveError.encrypted
                }
                throw ArchiveError.wrongPassword
            }
            throw ArchiveError.corrupt(
                "could not list RAR contents (\(error.localizedDescription))")
        }
    }

    static func list(_ archive: URL, password: String?) throws -> [ArchiveEntry] {
        let rar = try open(archive, password: password)
        let infos = try listInfos(rar, password: password)
        return infos.map {
            // No KVC value(forKey: "CRC"): URKFileInfo has no such
            // property, and KVC on a missing key raises an ObjC
            // exception Swift cannot catch. UnRAR verifies CRC during
            // extraction itself, so no manual check is needed either.
            ArchiveEntry(path: $0.filename, size: $0.uncompressedSize,
                         compressedSize: $0.compressedSize,
                         isDirectory: $0.isDirectory,
                         encrypted: $0.isEncryptedWithPassword,
                         crc32: 0)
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
        let infos = try listInfos(rar, password: password)
        // Skip macOS metadata rather than refusing the whole archive
        // (safeDestination rejects AppleDouble paths).
        let wanted = infos.filter {
            !isMacMetadata($0.filename)
                && ArchiveEngine.isSelected($0.filename, in: selected)
        }
        // Zip-slip pre-check before extracting anything.
        for info in wanted
        where ArchiveEngine.safeDestination(entryPath: info.filename, in: destination) == nil {
            throw ArchiveError.unsupported(
                "RAR contains an unsafe path (\(info.filename)); extraction refused.")
        }
        if wanted.contains(where: { $0.isEncryptedWithPassword }),
           password == nil || password?.isEmpty == true {
            throw ArchiveError.encrypted
        }
        // Always extract per file (no whole-archive native path): that
        // keeps progress/cancel/metadata-skip/zip-slip behavior identical
        // for "extract all" and selective extraction.
        let total = max(1, ArchiveEngine.saturatingSum(
            wanted.filter { !$0.isDirectory }.map { $0.uncompressedSize }))
        var done: Int64 = 0
        var count = 0
        for info in wanted {
            try control.check()
            guard let target = ArchiveEngine.safeDestination(entryPath: info.filename,
                                                             in: destination) else { continue }
            if info.isDirectory {
                try FileManager.default.createDirectory(at: target,
                                                        withIntermediateDirectories: true)
                continue
            }
            progress(Double(done) / Double(total), "RAR · \(info.filename)")
            done = ArchiveEngine.saturatingAdd(done, info.uncompressedSize)
            // extractData loads the whole file into memory — refuse
            // entries big enough to jetsam the app, say so honestly.
            guard info.uncompressedSize <= 512 * 1024 * 1024 else {
                throw ArchiveError.unsupported(
                    "\(info.filename) is over 512 MB; RAR extraction would load it into memory, so HaveIt can't extract it safely.")
            }
            let existedBefore = FileManager.default.fileExists(atPath: target.path)
            do {
                let data: Data
                do {
                    data = try rar.extractData(info)
                } catch {
                    if control.cancelled { throw ArchiveError.cancelled }
                    if info.isEncryptedWithPassword {
                        throw (password == nil || password?.isEmpty == true)
                            ? ArchiveError.encrypted
                            : ArchiveError.wrongPassword
                    }
                    throw ArchiveError.corrupt(
                        "could not extract \(info.filename) (\(error.localizedDescription))")
                }
                try control.check()
                try FileManager.default.createDirectory(
                    at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                // Atomic write: a failure never leaves a partial file
                // at the target path.
                try data.write(to: target, options: .atomic)
            } catch {
                // Clean up a partial file we created; never delete a
                // file that was already there before extraction.
                if !existedBefore {
                    try? FileManager.default.removeItem(at: target)
                }
                throw error
            }
            count += 1
        }
        progress(1, "Done")
        return count
    }
}
