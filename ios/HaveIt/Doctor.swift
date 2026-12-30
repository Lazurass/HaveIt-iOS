import Foundation

// Feature 4 — Doctor: scan an archive, test integrity, recover what's
// readable from damaged archives, report exactly what's dead.
//
// v0.3 hardening (Lazura: "Doctor just crashes"): Doctor must NEVER crash
// or freeze on any file. Rules here:
// - No full extraction to temp (disk-fill / jetsam on big archives):
//   ZIP entries verify by streaming through CRC/AES-auth with output
//   discarded; single-stream formats decompress to a discard sink.
// - Every read is capped, every count/size validated, cancel checked in
//   every loop, progress reported, breadcrumbs logged at each stage.
// - Native engines (PLzma/UnRAR) only get files whose magic bytes match,
//   and their errors become report lines, not traps.

struct DoctorReport {
    var format: String
    var healthy: Bool
    var lines: [String]
    var recoveredEntries: [ArchiveEntry]
    var cancelled: Bool = false
}

enum Doctor {
    static func diagnose(_ archive: URL, password: String?,
                         control: ExtractControl,
                         progress: @escaping ArchiveEngine.Progress) -> DoctorReport {
        HaveLog.breadcrumb("doctor start \(archive.lastPathComponent) size=\(ArchiveEngine.fileSize(archive))")
        let format: ArchiveFormat
        do {
            format = try ArchiveEngine.detectFormat(archive)
        } catch {
            HaveLog.log("doctor: unknown format \(archive.lastPathComponent): \(error.localizedDescription)")
            return DoctorReport(format: "Unknown", healthy: false,
                                lines: ["✗ \(error.localizedDescription)",
                                        "Doctor can scan ZIP, 7Z, RAR, TAR, GZ, BZ2, XZ, ISO, DEB and AR archives."],
                                recoveredEntries: [])
        }
        HaveLog.breadcrumb("doctor format=\(format.rawValue)")
        let report: DoctorReport
        switch format {
        case .zip:
            report = diagnoseZip(archive, password: password,
                                 control: control, progress: progress)
        case .sevenZ, .xz, .tarXz:
            report = diagnoseSevenZip(archive, format: format, password: password,
                                      control: control, progress: progress)
        case .rar:
            report = diagnoseRar(archive, password: password,
                                 control: control, progress: progress)
        case .gzip, .bzip2:
            report = diagnoseSingleStream(archive, format: format,
                                          control: control, progress: progress)
        case .tar, .tarGzip, .tarBzip2, .iso, .ar, .deb:
            report = diagnoseListAndVerify(archive, format: format,
                                           password: password,
                                           control: control, progress: progress)
        }
        HaveLog.log("doctor done \(archive.lastPathComponent): healthy=\(report.healthy) cancelled=\(report.cancelled) lines=\(report.lines.count)")
        return report
    }

    private static func cancelledReport(_ format: String,
                                        lines: [String] = ["Doctor cancelled."]) -> DoctorReport {
        DoctorReport(format: format, healthy: false, lines: lines,
                     recoveredEntries: [], cancelled: true)
    }

    // MARK: ZIP — central directory + local-header recovery + CRC verify

    private static func diagnoseZip(_ archive: URL, password: String?,
                                    control: ExtractControl,
                                    progress: @escaping ArchiveEngine.Progress) -> DoctorReport {
        var lines: [String] = []
        var centralEntries: [ZipEntry] = []
        var centralOK = true
        do {
            centralEntries = try ZipEngine.entries(archive)
            lines.append("✓ Central directory readable — \(centralEntries.count) entries.")
        } catch {
            centralOK = false
            lines.append("✗ Central directory damaged/missing: \(error.localizedDescription)")
        }
        if control.cancelled { return cancelledReport("ZIP", lines: lines + ["Doctor cancelled."]) }
        // Only scan local headers when the central directory failed:
        // with a readable directory the scan is slow, and phantom
        // signatures inside embedded files just confuse the report.
        var entriesToVerify = centralEntries
        if !centralOK {
            progress(nil, "Doctor · scanning local headers")
            let scanned = (try? ZipEngine.scanLocalHeaders(
                archive, control: control, progress: progress)) ?? []
            if control.cancelled {
                return cancelledReport("ZIP", lines: lines + ["Doctor cancelled during scan."])
            }
            lines.append("• Local-header scan found \(scanned.count) entries.")
            entriesToVerify = scanned
        }
        var good: [ArchiveEntry] = []
        var dead: [String] = []
        var skippedEncrypted = 0
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: archive)
        } catch {
            return DoctorReport(format: "ZIP", healthy: false,
                                lines: lines + ["✗ Could not open file: \(error.localizedDescription)"],
                                recoveredEntries: [])
        }
        defer { try? handle.close() }
        for (index, entry) in entriesToVerify.enumerated() {
            if control.cancelled {
                lines.append("Doctor cancelled after \(index) of \(entriesToVerify.count) entries.")
                return DoctorReport(format: "ZIP", healthy: false, lines: lines,
                                    recoveredEntries: good, cancelled: true)
            }
            progress(Double(index) / Double(max(1, entriesToVerify.count)),
                     "Doctor · \(entry.name)")
            if entry.isDirectory || entry.isSymlink {
                good.append(entry.archiveEntry)
                continue
            }
            if ArchiveEngine.safeDestination(entryPath: entry.name,
                                             in: AppDirs.documents) == nil {
                dead.append("\(entry.name) — unsafe path, refused")
                continue
            }
            if entry.encrypted, password == nil || password?.isEmpty == true {
                skippedEncrypted += 1
                continue
            }
            do {
                try ZipEngine.verifyEntry(entry, handle: handle,
                                          password: password, control: control)
                good.append(entry.archiveEntry)
            } catch let error as ArchiveError {
                if case .cancelled = error {
                    return DoctorReport(format: "ZIP", healthy: false,
                                        lines: lines + ["Doctor cancelled."],
                                        recoveredEntries: good, cancelled: true)
                }
                // A password problem says nothing about file health:
                // abort the report instead of marking files dead.
                if case .wrongPassword = error {
                    return DoctorReport(
                        format: "ZIP", healthy: false,
                        lines: lines + ["✗ Wrong password — Doctor stopped; no files were marked dead."],
                        recoveredEntries: good)
                }
                if case .encrypted = error {
                    return DoctorReport(
                        format: "ZIP", healthy: false,
                        lines: lines + ["✗ Password-protected — enter the password first, then run Doctor."],
                        recoveredEntries: good)
                }
                dead.append("\(entry.name) — \(error.localizedDescription)")
            } catch {
                dead.append("\(entry.name) — \(error.localizedDescription)")
            }
        }
        let fileEntries = entriesToVerify.filter { !$0.isDirectory }
        let verifiedFiles = good.filter { !$0.isDirectory }.count
        lines.append("✓ \(verifiedFiles) of \(fileEntries.count) files verified (CRC).")
        if skippedEncrypted > 0 {
            lines.append("• \(skippedEncrypted) encrypted file(s) skipped — enter the password and run Doctor again to verify them.")
        }
        for line in dead.prefix(20) { lines.append("✗ Dead: \(line)") }
        if dead.count > 20 { lines.append("✗ …and \(dead.count - 20) more dead files.") }
        if !centralOK, verifiedFiles > 0 {
            lines.append("Recovered entry list rebuilt from local headers — use Extract recovered files below.")
        }
        let healthy = centralOK && dead.isEmpty && skippedEncrypted == 0
        return DoctorReport(format: "ZIP", healthy: healthy,
                            lines: lines, recoveredEntries: good)
    }

    // MARK: 7Z / XZ — native integrity test, cancel checked around it

    private static func diagnoseSevenZip(_ archive: URL, format: ArchiveFormat,
                                         password: String?,
                                         control: ExtractControl,
                                         progress: @escaping ArchiveEngine.Progress) -> DoctorReport {
        do {
            progress(nil, "Doctor · testing \(format.rawValue)")
            HaveLog.breadcrumb("doctor 7z test \(archive.lastPathComponent)")
            let ok = try SevenZipEngine.test(archive, format: format,
                                             password: password,
                                             control: control, progress: progress)
            if control.cancelled { return cancelledReport(format.rawValue) }
            let entries = (try? ArchiveEngine.list(archive, password: password).entries) ?? []
            let total = ArchiveEngine.saturatingSum(entries.map { $0.size })
            return DoctorReport(
                format: format.rawValue, healthy: ok,
                lines: [ok
                    ? "✓ Integrity test passed — \(entries.count) entries, \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)) readable."
                    : "✗ Integrity test FAILED — archive is damaged. Try extracting; readable files may still come out."],
                recoveredEntries: ok ? [] : entries)
        } catch let error as ArchiveError {
            if case .cancelled = error { return cancelledReport(format.rawValue) }
            if case .encrypted = error {
                return DoctorReport(format: format.rawValue, healthy: false,
                                    lines: ["✗ Password-protected — enter the password first, then run Doctor."],
                                    recoveredEntries: [])
            }
            if case .wrongPassword = error {
                return DoctorReport(format: format.rawValue, healthy: false,
                                    lines: ["✗ Wrong password."], recoveredEntries: [])
            }
            return DoctorReport(format: format.rawValue, healthy: false,
                                lines: ["✗ \(error.localizedDescription)"],
                                recoveredEntries: [])
        } catch {
            return DoctorReport(format: format.rawValue, healthy: false,
                                lines: ["✗ \(error.localizedDescription)"],
                                recoveredEntries: [])
        }
    }

    // MARK: RAR — list + bounded per-file verify (extractData is in-memory)

    private static func diagnoseRar(_ archive: URL, password: String?,
                                    control: ExtractControl,
                                    progress: @escaping ArchiveEngine.Progress) -> DoctorReport {
        do {
            progress(nil, "Doctor · scanning RAR")
            let entries = try RarEngine.list(archive, password: password)
            let files = entries.filter {
                !$0.isDirectory && !RarEngine.isMacMetadata($0.path)
            }
            let verifyCap: Int64 = 128 * 1024 * 1024
            var verified = 0
            var skippedBig = 0
            var dead: [String] = []
            for (index, entry) in files.enumerated() {
                if control.cancelled {
                    return cancelledReport("RAR", lines: ["Doctor cancelled after \(index) of \(files.count) files."])
                }
                progress(Double(index) / Double(max(1, files.count)),
                         "Doctor · \(entry.path)")
                if entry.size > verifyCap {
                    skippedBig += 1
                    continue
                }
                do {
                    let temp = try ArchiveEngine.extractSingle(
                        archive, entry: entry, password: password, control: control)
                    try? FileManager.default.removeItem(
                        at: temp.deletingLastPathComponent())
                    verified += 1
                } catch let error as ArchiveError {
                    if case .cancelled = error { return cancelledReport("RAR") }
                    // Password problem, not dead files: abort.
                    if case .wrongPassword = error {
                        return DoctorReport(
                            format: "RAR", healthy: false,
                            lines: ["✗ Wrong password — Doctor stopped; no files were marked dead."],
                            recoveredEntries: [])
                    }
                    if case .encrypted = error {
                        return DoctorReport(
                            format: "RAR", healthy: false,
                            lines: ["✗ Password-protected — enter the password first, then run Doctor."],
                            recoveredEntries: [])
                    }
                    dead.append("\(entry.path) — \(error.localizedDescription)")
                } catch {
                    dead.append("\(entry.path) — \(error.localizedDescription)")
                }
            }
            var lines = ["✓ \(verified) of \(files.count) files read and verified."]
            if skippedBig > 0 {
                lines.append("• \(skippedBig) large file(s) over 128 MB listed but not verify-read (memory safety).")
            }
            for line in dead.prefix(20) { lines.append("✗ Dead: \(line)") }
            return DoctorReport(format: "RAR", healthy: dead.isEmpty,
                                lines: lines,
                                recoveredEntries: dead.isEmpty ? [] : entries)
        } catch let error as ArchiveError {
            if case .encrypted = error {
                return DoctorReport(format: "RAR", healthy: false,
                                    lines: ["✗ Password-protected — enter the password first, then run Doctor."],
                                    recoveredEntries: [])
            }
            if case .wrongPassword = error {
                return DoctorReport(format: "RAR", healthy: false,
                                    lines: ["✗ Wrong password."],
                                    recoveredEntries: [])
            }
            return DoctorReport(format: "RAR", healthy: false,
                                lines: ["✗ \(error.localizedDescription)"],
                                recoveredEntries: [])
        } catch {
            return DoctorReport(format: "RAR", healthy: false,
                                lines: ["✗ \(error.localizedDescription)"],
                                recoveredEntries: [])
        }
    }

    // MARK: GZ / BZ2 — decompress verify, no temp dump for BZ2

    private static func diagnoseSingleStream(_ archive: URL, format: ArchiveFormat,
                                             control: ExtractControl,
                                             progress: @escaping ArchiveEngine.Progress) -> DoctorReport {
        do {
            progress(nil, "Doctor · decompressing \(format.rawValue) (verify only)")
            let bytes: Int64
            if format == .gzip {
                // GzipEngine writes a file; only verify-read when the
                // archive is small enough that a temp copy is safe.
                let size = ArchiveEngine.fileSize(archive)
                guard size < ArchiveEngine.freeSpace() / 4 else {
                    return DoctorReport(
                        format: format.rawValue, healthy: true,
                        lines: ["✓ GZIP header readable. Full verify skipped — archive is large and a temp copy could fill storage. Extract to verify contents."],
                        recoveredEntries: [])
                }
                let temp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("haveit-doctor-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: temp) }
                try GzipEngine.decompress(archive, to: temp, control: control)
                bytes = ArchiveEngine.fileSize(temp)
            } else {
                bytes = try Bzip2Engine.decompress(
                    archive, to: URL(fileURLWithPath: "/dev/null"), control: control)
            }
            if control.cancelled { return cancelledReport(format.rawValue) }
            return DoctorReport(
                format: format.rawValue, healthy: true,
                lines: ["✓ Decompresses cleanly — \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) payload, checksums OK."],
                recoveredEntries: [])
        } catch let error as ArchiveError {
            if case .cancelled = error { return cancelledReport(format.rawValue) }
            return DoctorReport(format: format.rawValue, healthy: false,
                                lines: ["✗ \(error.localizedDescription)"],
                                recoveredEntries: [])
        } catch {
            return DoctorReport(format: format.rawValue, healthy: false,
                                lines: ["✗ \(error.localizedDescription)"],
                                recoveredEntries: [])
        }
    }

    // MARK: TAR family / ISO / AR / DEB — list + bounds verify, no temp dump

    private static func diagnoseListAndVerify(_ archive: URL, format: ArchiveFormat,
                                              password: String?,
                                              control: ExtractControl,
                                              progress: @escaping ArchiveEngine.Progress) -> DoctorReport {
        do {
            progress(nil, "Doctor · scanning \(format.rawValue)")
            let entries = try ArchiveEngine.list(archive, password: password).entries
            if control.cancelled { return cancelledReport(format.rawValue) }
            let files = entries.filter { !$0.isDirectory }
            let total = ArchiveEngine.saturatingSum(files.map { $0.size })
            var lines = ["✓ Index readable — \(files.count) files, \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)) total."]
            let unsafe = files.filter {
                ArchiveEngine.safeDestination(entryPath: $0.path,
                                              in: AppDirs.documents) == nil
            }
            if !unsafe.isEmpty {
                lines.append("✗ \(unsafe.count) entr\(unsafe.count == 1 ? "y has" : "ies have") unsafe paths and will be refused on extract.")
                for entry in unsafe.prefix(10) { lines.append("✗ Unsafe: \(entry.path)") }
            }
            lines.append("• Payload not fully re-read (avoids copying the whole archive); extract to verify file contents.")
            return DoctorReport(format: format.rawValue,
                                healthy: unsafe.isEmpty,
                                lines: lines,
                                recoveredEntries: unsafe.isEmpty ? [] : entries)
        } catch let error as ArchiveError {
            if case .cancelled = error { return cancelledReport(format.rawValue) }
            return DoctorReport(format: format.rawValue, healthy: false,
                                lines: ["✗ \(error.localizedDescription)"],
                                recoveredEntries: [])
        } catch {
            return DoctorReport(format: format.rawValue, healthy: false,
                                lines: ["✗ \(error.localizedDescription)"],
                                recoveredEntries: [])
        }
    }

    /// Extract Doctor-recovered ZIP entries (from a rebuilt local-header list).
    static func extractRecoveredZip(_ archive: URL, into destination: URL,
                                    password: String?,
                                    control: ExtractControl,
                                    progress: @escaping ArchiveEngine.Progress) throws -> Int {
        HaveLog.breadcrumb("doctor recover \(archive.lastPathComponent)")
        let scanned = try ZipEngine.scanLocalHeaders(
            archive, control: control, progress: progress)
        try FileManager.default.createDirectory(at: destination,
                                                withIntermediateDirectories: true)
        var count = 0
        var dead = 0
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        let files = scanned.filter { !$0.isDirectory && !$0.isSymlink }
        for (index, entry) in files.enumerated() {
            try control.check()
            progress(Double(index) / Double(max(1, files.count)),
                     "Recover · \(entry.name)")
            guard let target = ArchiveEngine.safeDestination(entryPath: entry.name,
                                                             in: destination) else {
                dead += 1
                continue
            }
            do {
                try ZipEngine.extractEntry(entry, handle: handle, to: target,
                                           password: password, control: control)
                count += 1
            } catch let error as ArchiveError {
                if case .cancelled = error { throw error }
                if case .wrongPassword = error { throw error }
                if case .encrypted = error { throw error }
                dead += 1
            } catch {
                dead += 1
            }
        }
        HaveLog.log("doctor recover done: \(count) recovered, \(dead) dead")
        progress(1, "Done")
        return count
    }
}
