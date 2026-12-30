import SwiftUI
import UIKit
import UniformTypeIdentifiers

// v0.3 tools UI: Batch extract, Join split parts, Checksum.
// Entry points live on Home (no new tab, no chips row — approved design).

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController,
                                context: Context) {}
}

struct ToolSheetHeader: View {
    let title: String
    let subtitle: String
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.headline).frame(width: 40, height: 40)
            }
            .haveCard(cornerRadius: 14)
            .accessibilityLabel("Back")
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

// MARK: Batch extract

struct BatchView: View {
    @Environment(\.haveAccent) private var accent
    @AppStorage("haveitExtractToFolder") private var extractToFolder = false
    @State private var picking = false
    @State private var lines: [String] = []
    @State private var errorMessage: String?
    @StateObject private var job = JobState()
    @State private var showingJob = false

    var body: some View {
        ZStack {
            Backdrop()
            ScrollView {
                VStack(spacing: 14) {
                    ToolSheetHeader(title: "Batch Extract",
                                    subtitle: "Pick many archives, extract them all")
                    Button { picking = true } label: {
                        Label("Pick archives", systemImage: "doc.on.doc.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(accent, in: RoundedRectangle(
                                cornerRadius: 18, style: .continuous))
                            .foregroundStyle(.black)
                    }
                    Text("Each archive extracts to its own folder in Files → HaveIt. Saved passwords are tried automatically.")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.subheadline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12).haveCard(cornerRadius: 14)
                    }
                }
                .padding(16)
            }
        }
        .navigationBarHidden(true)
        .fileImporter(isPresented: $picking, allowedContentTypes: havePickerTypes,
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                guard !urls.isEmpty else { return }
                runBatch(urls)
            case .failure(let error):
                if !isPickerCancel(error) {
                    errorMessage = error.localizedDescription
                }
            }
        }
        .sheet(isPresented: $showingJob) { ProgressSheet(job: job) }
        .alert("Batch Extract", isPresented: .constant(errorMessage != nil)) {
            Button("OK") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func runBatch(_ urls: [URL]) {
        job.start("Batch extracting…")
        showingJob = true
        let control = job.control
        let parent = AppDirs.extractRoot(toExtractedFolder: extractToFolder)
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> BatchExtract.Result in
                // Import copies off-main so Storage/Delete never touch
                // originals. Cancel is checked per file during import;
                // BatchExtract also checks per archive and removes the
                // partial folder of a failed/cancelled archive.
                var imported: [URL] = []
                for url in urls {
                    if control.cancelled {
                        return BatchExtract.Result(
                            lines: ["Cancelled during import after \(imported.count) of \(urls.count)."],
                            extracted: 0, failed: 0)
                    }
                    if let copy = try? AppDirs.importToInbox(url) {
                        imported.append(copy)
                    }
                }
                return BatchExtract.run(archives: imported, into: parent,
                                        control: control) { fraction, label in
                    Task { @MainActor in job.update(fraction: fraction, label: label) }
                }
            }.value
            lines = result.lines
            if control.cancelled {
                job.fail(ArchiveError.cancelled)
            } else {
                job.finish(message: "\(result.extracted) extracted, \(result.failed) failed")
            }
        }
    }
}

// MARK: Join split parts

struct JoinView: View {
    var onJoined: (URL) -> Void
    @Environment(\.haveAccent) private var accent
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var errorMessage: String?
    @StateObject private var job = JobState()
    @State private var showingJob = false

    var body: some View {
        ZStack {
            Backdrop()
            VStack(spacing: 14) {
                ToolSheetHeader(title: "Join Split Parts",
                                subtitle: "Merge .001, .002, … back into one file")
                Button { picking = true } label: {
                    Label("Pick all parts", systemImage: "puzzlepiece.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(accent, in: RoundedRectangle(
                            cornerRadius: 18, style: .continuous))
                        .foregroundStyle(.black)
                }
                Text("Select every part at once. HaveIt checks the sequence, joins them in order, then opens the result.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Spacer()
            }
            .padding(16)
        }
        .navigationBarHidden(true)
        .fileImporter(isPresented: $picking, allowedContentTypes: havePickerTypes,
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                guard !urls.isEmpty else { return }
                runJoin(urls)
            case .failure(let error):
                if !isPickerCancel(error) {
                    errorMessage = error.localizedDescription
                }
            }
        }
        .sheet(isPresented: $showingJob) { ProgressSheet(job: job) }
        .alert("Join parts", isPresented: .constant(errorMessage != nil)) {
            Button("OK") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func runJoin(_ urls: [URL]) {
        job.start("Joining parts…")
        showingJob = true
        let control = job.control
        Task {
            do {
                let joined = try await Task.detached(priority: .userInitiated) {
                    // Import copies first, cancel checked per part.
                    var imported: [URL] = []
                    for url in urls {
                        try control.check()
                        if let copy = try? AppDirs.importToInbox(url) {
                            imported.append(copy)
                        }
                    }
                    try control.check()
                    // Snapshot Inbox so a failed/cancelled join removes
                    // exactly the partial joined file it created.
                    let before = Set(((try? FileManager.default
                        .contentsOfDirectory(at: AppDirs.inbox,
                                             includingPropertiesForKeys: nil)) ?? [])
                        .map { $0.path })
                    do {
                        return try JoinParts.join(parts: imported,
                                                  into: AppDirs.inbox,
                                                  control: control) { fraction, label in
                            Task { @MainActor in job.update(fraction: fraction, label: label) }
                        }
                    } catch {
                        let after = (try? FileManager.default
                            .contentsOfDirectory(at: AppDirs.inbox,
                                                 includingPropertiesForKeys: nil)) ?? []
                        for url in after where !before.contains(url.path) {
                            try? FileManager.default.removeItem(at: url)
                        }
                        throw error
                    }
                }.value
                job.finish(message: "\(joined.lastPathComponent) joined")
                showingJob = false
                dismiss()
                // Open the result only after this sheet (and the job
                // sheet) have finished dismissing.
                haveDelayed { onJoined(joined) }
            } catch {
                job.fail(error)
            }
        }
    }
}

// MARK: Checksum

struct ChecksumView: View {
    @Environment(\.haveAccent) private var accent
    @State private var picking = false
    @State private var fileName = ""
    @State private var sha256 = ""
    @State private var md5 = ""
    @State private var size: Int64 = 0
    @State private var copied = ""
    @State private var errorMessage: String?
    @StateObject private var job = JobState()
    @State private var showingJob = false

    var body: some View {
        ZStack {
            Backdrop()
            ScrollView {
                VStack(spacing: 14) {
                    ToolSheetHeader(title: "Checksum",
                                    subtitle: "SHA-256 + MD5 of any file")
                    Button { picking = true } label: {
                        Label("Pick a file", systemImage: "number.square.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(accent, in: RoundedRectangle(
                                cornerRadius: 18, style: .continuous))
                            .foregroundStyle(.black)
                    }
                    if !sha256.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(fileName).font(.headline).lineLimit(1)
                            Text(byteString(size)).font(.caption)
                                .foregroundStyle(.secondary)
                            hashRow("SHA-256", sha256)
                            hashRow("MD5", md5)
                            if !copied.isEmpty {
                                Text("\(copied) copied").font(.caption)
                                    .foregroundStyle(accent)
                            }
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .haveCard()
                    }
                }
                .padding(16)
            }
        }
        .navigationBarHidden(true)
        .fileImporter(isPresented: $picking, allowedContentTypes: havePickerTypes,
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                runChecksum(url)
            case .failure(let error):
                if !isPickerCancel(error) {
                    errorMessage = error.localizedDescription
                }
            }
        }
        .sheet(isPresented: $showingJob) { ProgressSheet(job: job) }
        .alert("Checksum", isPresented: .constant(errorMessage != nil)) {
            Button("OK") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func hashRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label).font(.caption.weight(.heavy)).tracking(1)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = value
                    copied = label
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                        .font(.caption.weight(.semibold))
                }
            }
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
        }
    }

    private func runChecksum(_ url: URL) {
        job.start("Hashing \(url.lastPathComponent)…")
        showingJob = true
        let control = job.control
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return try Checksum.hashes(of: url, control: control)
                }.value
                fileName = url.lastPathComponent
                sha256 = result.sha256
                md5 = result.md5
                size = result.size
                job.finish(message: "Checksum done")
                showingJob = false
            } catch {
                job.fail(error)
            }
        }
    }
}
