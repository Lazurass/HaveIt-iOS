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
    static func importToInbox(_ url: URL) throws -> URL {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if url.path.hasPrefix(inbox.path + "/") { return url }
        var dest = inbox.appendingPathComponent(url.lastPathComponent)
        if FileManager.default.fileExists(atPath: dest.path),
           ArchiveEngine.fileSize(dest) == ArchiveEngine.fileSize(url) {
            return dest
        }
        var counter = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            let base = (url.lastPathComponent as NSString).deletingPathExtension
            let ext = (url.lastPathComponent as NSString).pathExtension
            dest = inbox.appendingPathComponent(
                ext.isEmpty ? "\(base)-\(counter)" : "\(base)-\(counter).\(ext)")
            counter += 1
        }
        HaveLog.breadcrumb("import \(url.lastPathComponent) size=\(ArchiveEngine.fileSize(url))")
        try FileManager.default.copyItem(at: url, to: dest)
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
        recents = decoded.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func add(_ url: URL, format: String) {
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

    func start(_ label: String) {
        control = ExtractControl()
        running = true
        fraction = nil
        self.label = label
        resultMessage = nil
        errorMessage = nil
    }
    func update(fraction: Double?, label: String) {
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
        } else {
            errorMessage = error.localizedDescription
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
