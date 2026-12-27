import SwiftUI
import UniformTypeIdentifiers

// Pack It (feature 3): create ZIP/7z, 7z password, split into parts.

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
                            ForEach(picked, id: \.path) { url in
                                HStack {
                                    Image(systemName: "doc.fill")
                                        .foregroundStyle(.secondary)
                                    Text(url.lastPathComponent).lineLimit(1)
                                    Spacer()
                                    Text(byteString(ArchiveEngine.fileSize(url)))
                                        .font(.caption).foregroundStyle(.secondary)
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
                            .frame(width: 150)
                        }
                        Divider()
                        HStack {
                            Text("Password").font(.subheadline.weight(.semibold))
                            Spacer()
                            if format == .sevenZ {
                                SecureField("Optional", text: $password)
                                    .multilineTextAlignment(.trailing)
                            } else {
                                Text("7Z only in v0.2")
                                    .font(.caption).foregroundStyle(.secondary)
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
                        if splitMB > 0, format == .zip {
                            Text("ZIP split is byte-split (.001, .002…) — join parts with any splitter tool.")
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
                // Copy into inbox so packing survives picker scope ending.
                picked = urls.compactMap { url in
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
                if let first = picked.first, name == "Archive" {
                    name = ArchiveEngine.baseName(of: first)
                }
            }
        }
        .sheet(isPresented: $showingJob) {
            ProgressSheet(job: job)
        }
    }

    private func runPack() {
        let files = picked
        let packName = name
        let packFormat = format
        let pass = password.isEmpty ? nil : password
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
