import Foundation

// Feature 4 — Doctor: scan an archive, test integrity, recover what's
// readable from damaged archives, report exactly what's dead.

struct DoctorReport {
    var format: String
    var healthy: Bool
    var lines: [String]
    var recoveredEntries: [ArchiveEntry]
}

enum Doctor {
    static func diagnose(_ archive: URL, password: String?,
                         control: ExtractControl,
                         progress: @escaping ArchiveEngine.Progress) -> DoctorReport {
        let format: ArchiveFormat
        do {
            format = try ArchiveEngine.detectFormat(archive)
        } catch {
            return DoctorReport(format: "Unknown", healthy: false,
                                lines: ["✗ \(error.localizedDescription)"],
                                recoveredEntries: [])
        }
        switch format {
        case .zip:
            return diagnoseZip(archive, password: password,
                               control: control, progress: progress)
        case .sevenZ, .xz, .tarXz:
            do {
                progress(nil, "Doctor · testing \(format.rawValue)")
                let ok = try SevenZipEngine.test(archive, format: format, password: password)
                let entries = (try? ArchiveEngine.list(archive, password: password).entries) ?? []
                return DoctorReport(
                    format: format.rawValue, healthy: ok,
                    lines: [ok
                        ? "✓ Integrity test passed — \(entries.count) entries readable."
                        : "✗ Integrity test FAILED — archive is damaged. Try extracting; readable files may still come out."],
                    recoveredEntries: entries)
            } catch {
                return DoctorReport(format: format.rawValue, healthy: false,
                                    lines: ["✗ \(error.localizedDescription)"],
                                    recoveredEntries: [])
            }
        default:
            do {
                progress(nil, "Doctor · scanning \(format.rawValue)")
                let entries = try ArchiveEngine.list(archive, password: password).entries
                // Read-verify: extract to a temp folder and count successes.
                let temp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("haveit-doctor-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: temp) }
                let count = try ArchiveEngine.extract(
                    archive, selected: nil, into: temp, password: password,
                    control: control, progress: progress)
                return DoctorReport(
                    format: format.rawValue, healthy: true,
                    lines: ["✓ \(count) of \(entries.filter { !$0.isDirectory }.count) files read and verified."],
                    recoveredEntries: entries)
            } catch {
                return DoctorReport(format: format.rawValue, healthy: false,
                                    lines: ["✗ \(error.localizedDescription)"],
                                    recoveredEntries: [])
            }
        }
    }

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
        progress(nil, "Doctor · scanning local headers")
        let scanned = (try? ZipEngine.scanLocalHeaders(archive)) ?? []
        lines.append("• Local-header scan found \(scanned.count) entries.")

        // Verify each central entry by extracting to temp and checking CRC
        // (ZipEngine.extractEntry already verifies CRC and throws on mismatch).
        let entriesToVerify = centralOK ? centralEntries : scanned
        var good: [ArchiveEntry] = []
        var dead: [String] = []
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("haveit-doctor-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        for (index, entry) in entriesToVerify.enumerated() {
            if control.cancelled { break }
            progress(Double(index) / Double(max(1, entriesToVerify.count)),
                     "Doctor · \(entry.name)")
            if entry.isDirectory || entry.isSymlink {
                good.append(entry.archiveEntry)
                continue
            }
            guard let target = ArchiveEngine.safeDestination(entryPath: entry.name,
                                                             in: temp) else {
                dead.append("\(entry.name) — unsafe path, refused")
                continue
            }
            do {
                let handle = try FileHandle(forReadingFrom: archive)
                try ZipEngine.extractEntry(entry, handle: handle, to: target,
                                           password: password, control: control)
                try? handle.close()
                good.append(entry.archiveEntry)
            } catch {
                dead.append("\(entry.name) — \(error.localizedDescription)")
            }
            try? FileManager.default.removeItem(at: target)
        }
        let fileEntries = entriesToVerify.filter { !$0.isDirectory }
        lines.append("✓ \(good.filter { !$0.isDirectory }.count) of \(fileEntries.count) files verified (CRC).")
        for line in dead.prefix(20) { lines.append("✗ Dead: \(line)") }
        if dead.count > 20 { lines.append("✗ …and \(dead.count - 20) more dead files.") }
        if !centralOK, !good.isEmpty {
            lines.append("Recovered entry list rebuilt from local headers — extract the good files from Peek.")
        }
        return DoctorReport(format: "ZIP",
                            healthy: centralOK && dead.isEmpty,
                            lines: lines, recoveredEntries: good)
    }

    /// Extract Doctor-recovered ZIP entries (from a rebuilt local-header list).
    static func extractRecoveredZip(_ archive: URL, into destination: URL,
                                    password: String?, control: ExtractControl,
                                    progress: @escaping ArchiveEngine.Progress) throws -> Int {
        let scanned = try ZipEngine.scanLocalHeaders(archive)
        var count = 0
        for entry in scanned where !entry.isDirectory && !entry.isSymlink {
            try control.check()
            guard let target = ArchiveEngine.safeDestination(entryPath: entry.name,
                                                             in: destination) else { continue }
            do {
                let handle = try FileHandle(forReadingFrom: archive)
                try ZipEngine.extractEntry(entry, handle: handle, to: target,
                                           password: password, control: control)
                try? handle.close()
                count += 1
                progress(Double(count) / Double(max(1, scanned.count)),
                         "Recover · \(entry.name)")
            } catch {
                continue // dead file, already reported by diagnose
            }
        }
        progress(1, "Done")
        return count
    }
}
