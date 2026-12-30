import Foundation
import SwiftUI

enum AppDirs {
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }
    static var inbox: URL {
        let dir = documents.appendingPathComponent("Inbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    static func extractRoot(toExtractedFolder: Bool) -> URL {
        if toExtractedFolder {
            let dir = documents.appendingPathComponent("Extracted", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        return documents
    }

    /// Copy a picked/opened file into the app-owned Inbox (writable copy —
    /// Storage Saver consumes this copy, never the user's original).
    /// Reuses an existing Inbox copy only when size AND first/last 64 KB
    /// match (same name + same size alone reused the wrong file before);
    /// copies via a temp file + rename so a crash/full disk never leaves
    /// a truncated archive under the real name.
    static func importToInbox(_ url: URL) throws -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if url.path.hasPrefix(inbox.path + "/") { return url }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ArchiveError.io(
                "That file is no longer there — it may have been moved or deleted. Pick it again.")
        }
        let sourceSize = ArchiveEngine.fileSize(url)
        func sameContent(_ candidate: URL) -> Bool {
            guard ArchiveEngine.fileSize(candidate) == sourceSize else { return false }
            if sourceSize == 0 { return true }
            let sample = Int(min(Int64(64 * 1024), sourceSize))
            guard let headA = try? ArchiveEngine.readBytes(url, offset: 0, count: sample),
                  let headB = try? ArchiveEngine.readBytes(candidate, offset: 0, count: sample),
                  headA == headB,
                  let tailA = try? ArchiveEngine.readBytes(
                      url, offset: UInt64(sourceSize - Int64(sample)), count: sample),
                  let tailB = try? ArchiveEngine.readBytes(
                      candidate, offset: UInt64(sourceSize - Int64(sample)), count: sample)
            else { return false }
            return tailA == tailB
        }
        var dest = inbox.appendingPathComponent(url.lastPathComponent)
        var counter = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            if sameContent(dest) { return dest }
            let base = (url.lastPathComponent as NSString).deletingPathExtension
            let ext = (url.lastPathComponent as NSString).pathExtension
            dest = inbox.appendingPathComponent(
                ext.isEmpty ? "\(base)-\(counter)" : "\(base)-\(counter).\(ext)")
            counter += 1
        }
        let free = ArchiveEngine.freeSpace()
        if sourceSize > free {
            throw ArchiveError.notEnoughSpace(needed: sourceSize, free: free)
        }
        HaveLog.breadcrumb("import \(url.lastPathComponent) size=\(sourceSize)")
        let temp = inbox.appendingPathComponent(
            ".haveit-import-\(UUID().uuidString).tmp")
        do {
            try FileManager.default.copyItem(at: url, to: temp)
            guard ArchiveEngine.fileSize(temp) == sourceSize else {
                throw ArchiveError.io(
                    "Importing \(url.lastPathComponent) didn't finish — the copy is incomplete. Try again.")
            }
            // Same-volume rename: dest appears complete or not at all.
            try FileManager.default.moveItem(at: temp, to: dest)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw ArchiveError.ioFailure(
                error, context: "Couldn't import \(url.lastPathComponent)",
                needed: sourceSize)
        }
        HaveLog.log("imported \(dest.lastPathComponent)")
        return dest
    }
}

struct RecentArchive: Codable, Identifiable {
    var path: String
    var name: String
    var size: Int64
    var format: String
    var date: Date
    var id: String { path }
    var url: URL { URL(fileURLWithPath: path) }
}

@MainActor
final class RecentStore: ObservableObject {
    @Published var recents: [RecentArchive] = []
    private let key = "haveitRecents"

    init() { load() }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([RecentArchive].self, from: data)
        else { return }
        recents = decoded
        if pruneMissing() { save() }
    }

    /// Drop recents whose files are gone. Returns true when anything changed.
    @discardableResult
    private func pruneMissing() -> Bool {
        let before = recents.count
        recents = recents.filter { FileManager.default.fileExists(atPath: $0.path) }
        return recents.count != before
    }

    func add(_ url: URL, format: String) {
        pruneMissing()
        recents.removeAll { $0.path == url.path }
        recents.insert(RecentArchive(path: url.path, name: url.lastPathComponent,
                                     size: ArchiveEngine.fileSize(url),
                                     format: format, date: Date()), at: 0)
        recents = Array(recents.prefix(20))
        save()
    }

    func clearAll() {
        recents.removeAll()
        save()
    }

    func remove(_ recent: RecentArchive) {
        recents.removeAll { $0.path == recent.path }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(recents) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// Shared progress state for extract/pack/doctor jobs.
@MainActor
final class JobState: ObservableObject {
    @Published var running = false
    @Published var fraction: Double?
    @Published var label = ""
    @Published var resultMessage: String?
    @Published var errorMessage: String?
    var control = ExtractControl()
    private var lastUpdateAt = Date.distantPast

    func start(_ label: String) {
        control = ExtractControl()
        lastUpdateAt = .distantPast
        running = true
        fraction = nil
        self.label = label
        resultMessage = nil
        errorMessage = nil
    }
    func update(fraction: Double?, label: String) {
        // Late progress callbacks (queued @MainActor hops) must not
        // resurrect a finished/failed job's UI.
        guard running else { return }
        // Throttle to ~10/s: per-chunk callbacks flood SwiftUI. The final
        // 100% update always lands.
        let now = Date()
        if fraction != 1, now.timeIntervalSince(lastUpdateAt) < 0.1 { return }
        lastUpdateAt = now
        // Clamp: ProgressView/Int() trap on NaN/inf/out-of-range fractions.
        if let fraction, fraction.isFinite {
            self.fraction = min(1, max(0, fraction))
        } else {
            self.fraction = nil
        }
        self.label = label
    }
    func finish(message: String) {
        running = false
        fraction = 1
        resultMessage = message
    }
    func fail(_ error: Error) {
        running = false
        if let archiveError = error as? ArchiveError,
           case .cancelled = archiveError {
            errorMessage = "Cancelled."
            HaveLog.breadcrumb("job cancelled")
        } else {
            // Humanize Cocoa/POSIX errors; breadcrumb keeps the raw detail
            // in the log for diagnosis.
            errorMessage = ArchiveError.humanMessage(for: error)
            HaveLog.breadcrumb(
                "job failed: \(errorMessage ?? "") [\((error as NSError).domain) \((error as NSError).code)]")
        }
    }
    func cancel() { control.cancel() }
}

struct ProgressSheet: View {
    @ObservedObject var job: JobState
    @Environment(\.haveAccent) private var accent
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 18) {
            LogoMark(size: 56)
            if job.running {
                if let fraction = job.fraction {
                    ProgressView(value: fraction)
                        .tint(accent)
                } else {
                    ProgressView().tint(accent)
                }
                if let fraction = job.fraction {
                    Text("\(Int(min(1, max(0, fraction.isFinite ? fraction : 0)) * 100))%")
                        .font(.title3.weight(.black))
                        .foregroundStyle(accent)
                }
                Text(job.label)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Button("Cancel", role: .destructive) { job.cancel() }
                    .font(.headline)
            } else if let message = job.resultMessage {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 44)).foregroundStyle(accent)
                Text(message).font(.headline).multilineTextAlignment(.center)
                Button("Done") { dismiss() }
                    .font(.headline)
                    .padding(.horizontal, 28).padding(.vertical, 12)
                    .background(accent, in: Capsule())
                    .foregroundStyle(.black)
            } else if let message = job.errorMessage {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 44)).foregroundStyle(.orange)
                Text(message).font(.subheadline).multilineTextAlignment(.center)
                Button("OK") { dismiss() }.font(.headline)
            }
        }
        .padding(28)
        .presentationDetents([.medium])
        .interactiveDismissDisabled(job.running)
    }
}
