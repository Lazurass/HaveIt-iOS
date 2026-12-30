import SwiftUI
import UniformTypeIdentifiers

// Pack It (feature 3): create ZIP/7Z/TAR.GZ, password, split into parts.

struct PackView: View {
    @Environment(\.haveAccent) private var accent
    @Environment(\.dismiss) private var dismiss
    @State private var picked: [URL] = []
    @State private var picking = false
    @State private var name = "Archive"
    @State private var format: PackFormat = .zip
    @State private var password = ""
    @State private var splitMB = 0
    @StateObject private var job = JobState()
    @State private var showingJob = false
    @State private var shareURLs: [URL] = []

    private func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    private let splitOptions: [(String, Int)] = [
        ("No split", 0), ("10 MB parts", 10), ("50 MB parts", 50),
        ("100 MB parts", 100), ("500 MB parts", 500), ("1 GB parts", 1024),
    ]

    var body: some View {
        ZStack {
            Backdrop()
            ScrollView {
                VStack(spacing: 14) {
                    HStack {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.headline).frame(width: 40, height: 40)
                        }
                        .haveCard(cornerRadius: 14)
                        .accessibilityLabel("Back")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Pack It").font(.headline)
                            Text("Create an archive").font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }

                    Button {
                        picking = true
                    } label: {
                        Label(picked.isEmpty ? "Pick files or folder"
                              : "\(picked.count) picked — tap to change",
                              systemImage: "doc.badge.plus")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(accent, in: RoundedRectangle(
                                cornerRadius: 18, style: .continuous))
                            .foregroundStyle(.black)
                    }

                    if !picked.isEmpty {
                        VStack(spacing: 8) {
                            HStack {
                                Text("\(picked.count) picked")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Clear") { picked.removeAll() }
                                    .font(.caption.weight(.semibold))
                            }
                            ForEach(picked, id: \.path) { url in
                                HStack {
                                    Image(systemName: isFolder(url)
                                          ? "folder.fill" : "doc.fill")
                                        .foregroundStyle(.secondary)
                                    Text(url.lastPathComponent).lineLimit(1)
                                    Spacer()
                                    Text(isFolder(url) ? "Folder"
                                         : byteString(ArchiveEngine.fileSize(url)))
                                        .font(.caption).foregroundStyle(.secondary)
                                    Button {
                                        picked.removeAll { $0.path == url.path }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.secondary)
                                    }
                                    .accessibilityLabel("Remove \(url.lastPathComponent)")
                                }
                                .padding(12)
                                .haveCard(cornerRadius: 14)
                            }
                        }
                    }

                    VStack(spacing: 12) {
                        HStack {
                            Text("Name").font(.subheadline.weight(.semibold))
                            Spacer()
                            TextField("Archive name", text: $name)
                                .multilineTextAlignment(.trailing)
                                .autocorrectionDisabled()
                        }
                        Divider()
                        HStack {
                            Text("Format").font(.subheadline.weight(.semibold))
                            Spacer()
                            Picker("Format", selection: $format) {
                                ForEach(PackFormat.allCases) { format in
                                    Text(format.rawValue).tag(format)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 190)
                        }
                        Divider()
                        HStack {
                            Text("Password").font(.subheadline.weight(.semibold))
                            Spacer()
                            if format == .tarGzip {
                                Text("TAR.GZ has no password")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else {
                                SecureField("Optional", text: $password)
                                    .multilineTextAlignment(.trailing)
                            }
                        }
                        Divider()
                        HStack {
                            Text("Split").font(.subheadline.weight(.semibold))
                            Spacer()
                            Menu {
                                ForEach(splitOptions, id: \.1) { option in
                                    Button(option.0) { splitMB = option.1 }
                                }
                            } label: {
                                Text(splitOptions.first { $0.1 == splitMB }?.0 ?? "No split")
                            }
                        }
                        if format == .zip, !password.isEmpty {
                            Text("ZIP password uses traditional ZipCrypto — weaker than 7Z AES. Use 7Z for real secrecy.")
                                .font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if splitMB > 0, format != .sevenZ {
                            Text("Split is byte-split (.001, .002…) — join them back with Home → Join Parts.")
                                .font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if splitMB > 0, format == .sevenZ {
                            Text("7Z split is native multivolume (.7z.001…) — HaveIt opens part 1.")
                                .font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(16)
                    .haveCard()

                    Button {
                        runPack()
                    } label: {
                        Text("Pack It")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(picked.isEmpty ? Color.gray : accent,
                                        in: RoundedRectangle(cornerRadius: 18,
                                                             style: .continuous))
                            .foregroundStyle(.black)
                    }
                    .disabled(picked.isEmpty)

                    if !shareURLs.isEmpty {
                        ForEach(shareURLs, id: \.path) { url in
                            HStack {
                                Image(systemName: "archivebox.fill")
                                    .foregroundStyle(accent)
                                Text(url.lastPathComponent).lineLimit(1)
                                Spacer()
                                Text(byteString(ArchiveEngine.fileSize(url)))
                                    .font(.caption).foregroundStyle(.secondary)
                                ShareLink(item: url) {
                                    Image(systemName: "square.and.arrow.up")
                                }
                            }
                            .padding(12)
                            .haveCard(cornerRadius: 14)
                        }
                    }
                }
                .padding(16)
            }
        }
        .navigationBarHidden(true)
        .fileImporter(isPresented: $picking,
                      allowedContentTypes: [.item, .folder],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                job.start("Importing picks…")
                showingJob = true
                Task {
                    let imported = await Task.detached(priority: .userInitiated) {
                        Self.importPicked(urls)
                    }.value
                    picked = imported
                    if let first = imported.first, name == "Archive" {
                        name = ArchiveEngine.baseName(of: first)
                    }
                    if imported.count < urls.count {
                        job.finish(message: "\(imported.count) of \(urls.count) imported — some could not be copied")
                    } else {
                        job.finish(message: "\(imported.count) picked")
                        showingJob = false
                    }
                }
            }
        }
        .sheet(isPresented: $showingJob) {
            ProgressSheet(job: job)
        }
    }

    private static func importPicked(_ urls: [URL]) -> [URL] {
        // Copy into inbox so packing survives picker scope ending.
        var picked = urls.compactMap { url -> URL? in
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: url.path,
                                                      isDirectory: &isDir),
                       isDir.boolValue {
                        return url // folders: read during pack via bookmark-less scope may expire; copy below
                    }
                    return try? AppDirs.importToInbox(url)
                }
                // Folder picks: copy the folder into inbox too.
                picked = picked.map { url in
                    var isDir: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: url.path,
                                                         isDirectory: &isDir),
                          isDir.boolValue,
                          !url.path.hasPrefix(AppDirs.inbox.path + "/") else { return url }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let dest = ArchiveEngine.dedupedFolder(url.lastPathComponent,
                                                           in: AppDirs.inbox)
                    try? FileManager.default.copyItem(at: url, to: dest)
                    return dest
                }
        return picked
    }

    private func runPack() {
        let files = picked
        let packName = name
        let packFormat = format
        let pass = (password.isEmpty || format == .tarGzip) ? nil : password
        let split: Int64? = splitMB > 0 ? Int64(splitMB) * 1024 * 1024 : nil
        job.start("Packing…")
        showingJob = true
        let control = job.control
        Task {
            do {
                let urls = try await Task.detached(priority: .userInitiated) {
                    try PackEngine.pack(picked: files, name: packName,
                                        format: packFormat, password: pass,
                                        splitSize: split, into: AppDirs.documents,
                                        control: control) { fraction, label in
                        Task { @MainActor in
                            job.update(fraction: fraction, label: label)
                        }
                    }
                }.value
                shareURLs = urls
                job.finish(message: urls.count == 1
                           ? "\(urls[0].lastPathComponent) created"
                           : "\(urls.count) parts created")
            } catch {
                job.fail(error)
            }
        }
    }
}
