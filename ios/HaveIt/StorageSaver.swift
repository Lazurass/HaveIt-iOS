import Foundation

// Feature 1 — Storage Saver (Lazura's idea): extract a local archive while
// cleaning the already-extracted parts of the archive behind it, so peak
// storage never doubles.
//
// ZIP implementation (real, not a label): entries are extracted in
// local-header order from the app-owned copy of the archive. After each
// batch, the still-unextracted remainder of the file is shifted left
// IN PLACE over the cleaned region (same file, chunked copy, no second
// file) and the archive is truncated to its new smaller size. Remaining
// entry offsets are adjusted in memory. Peak usage stays close to
// max(archive, extracted-so-far + remaining-archive) instead of
// archive + fully-extracted. The archive copy is consumed/destroyed —
// the UI confirms with the user before starting.
//
// Other formats can't be cleaned behind safely (solid compression /
// central structures), so Storage Saver falls back to extract + delete
// archive afterwards, and the UI labels it exactly that way.

enum StorageSaver {
    static func extractZipCleaningBehind(_ archive: URL, into destination: URL,
                                         password: String?, control: ExtractControl,
                                         progress: @escaping ArchiveEngine.Progress) throws -> Int {
        try FileManager.default.createDirectory(at: destination,
                                                withIntermediateDirectories: true)
        var entries = try ZipEngine.entries(archive)
            .sorted { $0.localHeaderOffset < $1.localHeaderOffset }
        let totalUncompressed = max(1, ArchiveEngine.saturatingSum(
            entries.map { $0.uncompressedSize }))
        var extractedBytes: Int64 = 0
        var fileCount = 0
        let batchThreshold = max(Int64(8 * 1024 * 1024),
                                 ArchiveEngine.fileSize(archive) / 8)
        // Offset in the current (shrinking) file where unextracted data starts.
        var frontier: Int64 = entries.first?.localHeaderOffset ?? 0
        var cleanedSinceShift: Int64 = 0
        var index = 0

        // Nothing extractable (empty archive, only symlinks/unsafe
        // paths/directories): create any folders, but never delete the
        // archive — the user would lose it for zero extracted files.
        let extractableFiles = entries.filter {
            !$0.isDirectory && !$0.isSymlink
                && ArchiveEngine.safeDestination(entryPath: $0.name,
                                                 in: destination) != nil
        }
        guard !extractableFiles.isEmpty else {
            for entry in entries where entry.isDirectory {
                if let target = ArchiveEngine.safeDestination(
                    entryPath: entry.name, in: destination) {
                    try? FileManager.default.createDirectory(
                        at: target, withIntermediateDirectories: true)
                }
            }
            HaveLog.log("storage saver: no extractable files in \(archive.lastPathComponent); archive kept")
            progress(1, "Done — nothing extractable, archive kept")
            return 0
        }

        do {
        while index < entries.count {
            try control.check()
            // Extract one batch.
            while index < entries.count, cleanedSinceShift < batchThreshold {
                let entry = entries[index]
                progress(Double(extractedBytes) / Double(totalUncompressed),
                         "Storage Saver · \(entry.name)")
                if !entry.isSymlink,
                   let target = ArchiveEngine.safeDestination(entryPath: entry.name,
                                                              in: destination) {
                    if entry.isDirectory {
                        try FileManager.default.createDirectory(
                            at: target, withIntermediateDirectories: true)
                    } else {
                        let handle = try FileHandle(forReadingFrom: archive)
                        defer { try? handle.close() }
                        try ZipEngine.extractEntry(entry, handle: handle, to: target,
                                                   password: password, control: control)
                        fileCount += 1
                    }
                }
                extractedBytes = ArchiveEngine.saturatingAdd(
                    extractedBytes, entry.uncompressedSize)
                index += 1
                let boundary = index < entries.count
                    ? entries[index].localHeaderOffset
                    : ArchiveEngine.fileSize(archive)
                cleanedSinceShift = boundary - frontier
            }
            // Clean behind: shift the unextracted remainder left over the
            // extracted region, in place, then truncate.
            let fileSize = ArchiveEngine.fileSize(archive)
            let boundary = index < entries.count
                ? entries[index].localHeaderOffset : fileSize
            let shift = boundary - frontier
            if shift > 0, shift <= fileSize, frontier >= 0 {
                try shiftFileLeft(archive, from: boundary, to: frontier, control: control)
                let handle = try FileHandle(forWritingTo: archive)
                defer { try? handle.close() }
                try handle.truncate(atOffset: UInt64(fileSize - shift))
                for j in index..<entries.count {
                    entries[j].localHeaderOffset -= shift
                }
                progress(Double(extractedBytes) / Double(totalUncompressed),
                         "Storage Saver · cleaned \(ByteCountFormatter.string(fromByteCount: shift, countStyle: .file)) behind")
            }
            cleanedSinceShift = 0
        }
        } catch {
            // The archive is partially consumed at this point; log
            // exactly how far it got so the loss is never silent.
            HaveLog.log("storage saver failed on \(archive.lastPathComponent) after extracting \(fileCount) file(s); \(ArchiveEngine.fileSize(archive)) bytes of the archive remain: \(error.localizedDescription)")
            throw error
        }
        // Archive fully consumed — delete it only if files came out.
        if fileCount > 0 {
            try? FileManager.default.removeItem(at: archive)
        } else {
            HaveLog.log("storage saver: 0 files extracted from \(archive.lastPathComponent); archive kept")
        }
        progress(1, "Done")
        return fileCount
    }

    /// Copy bytes [from, EOF) to offset `to` within the same file.
    private static func shiftFileLeft(_ url: URL, from: Int64, to: Int64,
                                      control: ExtractControl) throws {
        guard from > to else { return }
        let size = ArchiveEngine.fileSize(url)
        let read = try FileHandle(forReadingFrom: url)
        defer { try? read.close() }
        let write = try FileHandle(forWritingTo: url)
        defer { try? write.close() }
        var readOffset = from
        var writeOffset = to
        while readOffset < size {
            try control.check()
            try read.seek(toOffset: UInt64(readOffset))
            let chunk = try read.read(upToCount: Int(min(Int64(1 << 20), size - readOffset))) ?? Data()
            if chunk.isEmpty { break }
            try write.seek(toOffset: UInt64(writeOffset))
            try write.write(contentsOf: chunk)
            readOffset += Int64(chunk.count)
            writeOffset += Int64(chunk.count)
        }
        try write.synchronize()
    }
}
