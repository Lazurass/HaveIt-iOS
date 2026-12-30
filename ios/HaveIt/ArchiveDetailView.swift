import QuickLook
import SwiftUI

// Peek (feature 2) + Nested archives (feature 5): browse inside an
// archive, preview/share single files, extract all/selected, Storage
// Saver, Doctor. Tapping an inner archive opens it without extracting
// the outer one (inner entry goes to temp, depth-limited).

struct ArchiveDetailView: View {
    let archive: URL
    var depth: Int = 0

    @EnvironmentObject private var recents: RecentStore
    @Environment(\.haveAccent) private var accent
    @Environment(\.dismiss) private var dismiss
    @AppStorage("haveitExtractToFolder") private var extractToFolder = false
    @AppStorage("haveitDeleteAfter") private var deleteAfter = false
    @AppStorage("haveitBombWarning") private var bombWarning = true
    @AppStorage("haveitStorageSaverDefault") private var storageSaverDefault = false

    @State private var format: ArchiveFormat?
    @State private var entries: [ArchiveEntry] = []
    @State private var loadError: String?
    @State private var search = ""
    @State private var selected: Set<String> = []
    @State private var selecting = false
    @State private var password = ""
    @State private var needsPassword = false
    @State private var showingPasswordPrompt = false
    @State private var passwordPromptMessage =
        "This archive is encrypted. Enter its password to peek inside."
    @State private var previewURL: URL?
    @State private var nestedArchive: URL?
    @State private var confirmStorageSaver = false
    @State private var confirmBomb: (() -> Void)?
    @State private var doctorReport: DoctorReport?
    @State private var showingDoctor = false
    @State private var shareURL: URL?
    @State private var alertMessage: String?
    @State private var loading = true
    @AppStorage("haveitSavePasswords") private var savePasswords = true
    @StateObject private var job = JobState()
    @State private var showingJob = false

    private var filtered: [ArchiveEntry] {
        search.isEmpty ? entries
            : entries.filter { $0.path.localizedCaseInsensitiveContains(search) }
    }
    private var totalSize: Int64 { ArchiveEngine.saturatingSum(entries.map { $0.size }) }
    private var encrypted: Bool { entries.contains { $0.encrypted } }
    /// Visible (filtered) file paths, for select All/None scoping.
    private var filteredFilePaths: Set<String> {
        Set(filtered.filter { !$0.isDirectory }.map { $0.path })
    }
    private var allFilteredSelected: Bool {
        !filteredFilePaths.isEmpty && filteredFilePaths.isSubset(of: selected)
    }

    var body: some View {
        ZStack {
            Backdrop()
            VStack(spacing: 12) {
                header
                if loading, entries.isEmpty, loadError == nil {
                    VStack(spacing: 14) {
                        ProgressView().tint(accent)
                        Text("Opening \(archive.lastPathComponent)…")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
                    Spacer()
                } else if let loadError {
                    errorCard(loadError)
                } else {
                    searchBar
                    entryList
                    actionBar
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .navigationBarHidden(true)
        .onAppear { ScopedAccess.acquire(archive) }
        .onDisappear { ScopedAccess.release(archive) }
        .task { await load() }
        .quickLookPreview($previewURL)
        .sheet(item: $nestedArchive) { url in
            NavigationStack {
                ArchiveDetailView(archive: url, depth: depth + 1)
            }
        }
        .sheet(isPresented: $showingJob) {
            ProgressSheet(job: job)
        }
        .sheet(isPresented: $showingDoctor) {
            doctorSheet
        }
        .sheet(isPresented: Binding(
            get: { shareURL != nil },
            set: { if !$0 { shareURL = nil } })) {
            if let shareURL {
                ActivityView(items: [shareURL])
            }
        }
        .alert("HaveIt", isPresented: .constant(alertMessage != nil)) {
            Button("OK") { alertMessage = nil }
        } message: { Text(alertMessage ?? "") }
        .alert("Password needed", isPresented: $showingPasswordPrompt) {
            SecureField("Archive password", text: $password)
            Button("Open") { Task { await load() } }
                .disabled(password.isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(passwordPromptMessage)
        }
        .alert("Storage Saver", isPresented: $confirmStorageSaver) {
            Button("Extract + clean behind", role: .destructive) {
                runExtract(selected: nil, storageSaver: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(storageSaverWarning)
        }
        .alert("Archive bomb warning", isPresented: .constant(confirmBomb != nil)) {
            Button("Extract anyway", role: .destructive) {
                let action = confirmBomb
                confirmBomb = nil
                action?()
            }
            Button("Cancel", role: .cancel) { confirmBomb = nil }
        } message: {
            Text("This archive expands to \(byteString(totalSize)) from \(byteString(ArchiveEngine.fileSize(archive))). That's a huge expansion ratio — only continue if you trust it.")
        }
    }

    private var storageSaverWarning: String {
        if format == .zip {
            return "HaveIt extracts file-by-file while cleaning the already-extracted parts of its copy of the archive behind it, so storage doesn't double. The archive copy is consumed and deleted. Your original file outside HaveIt is untouched."
        }
        return "Storage Saver cleaning-behind works on ZIP. For \(format?.rawValue ?? "this format") HaveIt extracts, then deletes its copy of the archive. Your original file outside HaveIt is untouched."
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.headline)
                    .frame(width: 40, height: 40)
            }
            .haveCard(cornerRadius: 14)
            .accessibilityLabel("Back")
            VStack(alignment: .leading, spacing: 2) {
                Text(archive.lastPathComponent)
                    .font(.headline).lineLimit(1)
                Text("\(format?.rawValue ?? "…") · \(entries.filter { !$0.isDirectory }.count) files · \(byteString(totalSize))\(depth > 0 ? " · nested level \(depth)" : "")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if needsPassword || encrypted {
                Button {
                    showingPasswordPrompt = true
                } label: {
                    Image(systemName: "key.fill")
                        .font(.headline)
                        .frame(width: 40, height: 40)
                }
                .haveCard(cornerRadius: 14)
                .accessibilityLabel("Enter password")
            }
            Menu {
                Button {
                    runDoctor()
                } label: {
                    Label("Doctor — scan & repair", systemImage: "stethoscope")
                }
                Menu {
                    ForEach(ConvertArchive.Target.allCases) { target in
                        Button("Convert to \(target.rawValue)") {
                            runConvert(target)
                        }
                    }
                } label: {
                    Label("Convert archive", systemImage: "arrow.triangle.2.circlepath")
                }
                Button {
                    runChecksum()
                } label: {
                    Label("Checksum (SHA-256)", systemImage: "number.square")
                }
                Button {
                    haveDelayed { shareURL = archive }
                } label: {
                    Label("Share archive file", systemImage: "square.and.arrow.up")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.headline)
                    .frame(width: 40, height: 40)
            }
            .haveCard(cornerRadius: 14)
            .accessibilityLabel("More actions")
            Button {
                runDoctor()
            } label: {
                Image(systemName: "stethoscope")
                    .font(.headline)
                    .frame(width: 40, height: 40)
            }
            .haveCard(cornerRadius: 14)
            .accessibilityLabel("Doctor — scan and repair")
        }
    }

    @ViewBuilder
    private func errorCard(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle).foregroundStyle(.orange)
            Text(message).multilineTextAlignment(.center)
            if needsPassword {
                Button("Enter password") { showingPasswordPrompt = true }
                    .font(.headline)
                    .padding(.horizontal, 22).padding(.vertical, 12)
                    .background(accent, in: Capsule())
                    .foregroundStyle(.black)
            }
            Button("Run Doctor") { runDoctor() }
                .font(.headline)
        }
        .padding(22)
        .frame(maxWidth: .infinity)
        .haveGlass()
        .padding(.top, 30)
        Spacer()
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search inside archive", text: $search)
                .autocorrectionDisabled()
            if selecting {
                // All/None applies to the filtered (visible) files only;
                // selections outside the current search are kept.
                Button(allFilteredSelected ? "None" : "All") {
                    if allFilteredSelected {
                        selected.subtract(filteredFilePaths)
                    } else {
                        selected.formUnion(filteredFilePaths)
                    }
                }
                .font(.subheadline.weight(.semibold))
                .disabled(filteredFilePaths.isEmpty)
            }
            Button(selecting ? "Done" : "Select") {
                selecting.toggle()
                if !selecting { selected.removeAll() }
            }
            .font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .haveCard(cornerRadius: 999)
    }

    private var entryList: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(filtered) { entry in
                    entryRow(entry)
                }
                if filtered.isEmpty {
                    Text(entries.isEmpty ? "Empty archive." : "No files match.")
                        .foregroundStyle(.secondary)
                        .padding(.top, 30)
                }
            }
            .padding(.bottom, 6)
        }
    }

    private func entryRow(_ entry: ArchiveEntry) -> some View {
        HStack(spacing: 12) {
            if selecting {
                Button {
                    if selected.contains(entry.path) {
                        selected.remove(entry.path)
                    } else {
                        selected.insert(entry.path)
                    }
                } label: {
                    Image(systemName: selected.contains(entry.path)
                          ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected.contains(entry.path)
                                         ? accent : Color.secondary)
                        .font(.title3)
                }
                .accessibilityLabel(selected.contains(entry.path) ? "Deselect" : "Select")
            }
            Image(systemName: entry.isDirectory ? "folder.fill"
                  : (isArchiveName(entry.name) ? "archivebox.fill" : "doc.fill"))
                .foregroundStyle(entry.isDirectory ? accent : Color.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.path).font(.subheadline).lineLimit(1)
                Text(entry.isDirectory ? "Folder"
                     : "\(byteString(entry.size))\(entry.encrypted ? " · encrypted" : "")\(isArchiveName(entry.name) ? " · tap to open inside" : "")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !entry.isDirectory {
                Button {
                    peek(entry)
                } label: {
                    Image(systemName: isArchiveName(entry.name)
                          ? "archivebox" : "eye")
                }
                .accessibilityLabel(isArchiveName(entry.name)
                                    ? "Open nested archive" : "Preview")
                Button {
                    share(entry)
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("Share file")
            }
        }
        .padding(12)
        .haveCard(cornerRadius: 16)
        .contentShape(Rectangle())
        .onTapGesture {
            if selecting {
                if selected.contains(entry.path) {
                    selected.remove(entry.path)
                } else {
                    selected.insert(entry.path)
                }
            } else if !entry.isDirectory {
                peek(entry)
            }
        }
    }

    private var actionBar: some View {
        VStack(spacing: 9) {
            Button {
                if selecting {
                    // Selecting with nothing picked must never fall
                    // through to extract-all (button is disabled too).
                    guard !selected.isEmpty else { return }
                    runExtract(selected: selected, storageSaver: false)
                } else if storageSaverDefault {
                    confirmStorageSaver = true
                } else {
                    runExtract(selected: nil, storageSaver: false)
                }
            } label: {
                Text(selecting
                     ? (selected.isEmpty ? "Select files to extract"
                        : "Extract \(selected.count) selected")
                     : (storageSaverDefault ? "Extract (Storage Saver)" : "Extract all"))
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(selecting && selected.isEmpty ? Color.gray : accent,
                                in: RoundedRectangle(
                                    cornerRadius: 18, style: .continuous))
                    .foregroundStyle(.black)
            }
            .disabled(selecting && selected.isEmpty)
            HStack(spacing: 9) {
                Button {
                    confirmStorageSaver = true
                } label: {
                    Label("Storage Saver", systemImage: "internaldrive")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                }
                .haveCard(cornerRadius: 16)
                // Storage Saver extracts everything; it would ignore the
                // current selection, so it is off while selecting.
                .disabled(selecting)
                .opacity(selecting ? 0.45 : 1)
                Button {
                    runDoctor()
                } label: {
                    Label("Doctor", systemImage: "stethoscope")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                }
                .haveCard(cornerRadius: 16)
            }
        }
    }

    private var doctorSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let report = doctorReport {
                        HStack(spacing: 10) {
                            Image(systemName: report.healthy
                                  ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(report.healthy ? accent : Color.orange)
                                .font(.title2)
                            Text(report.healthy ? "Healthy \(report.format)"
                                 : "Damaged \(report.format)")
                                .font(.headline)
                        }
                        ForEach(Array(report.lines.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.subheadline)
                        }
                        ShareLink(item: report.lines.joined(separator: "\n")) {
                            Label("Share Doctor report", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                        }
                        if !report.healthy, !report.recoveredEntries.isEmpty {
                            Button {
                                showingDoctor = false
                                haveDelayed { runRecover() }
                            } label: {
                                Text("Extract recovered files")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                                    .background(accent, in: RoundedRectangle(
                                        cornerRadius: 16, style: .continuous))
                                    .foregroundStyle(.black)
                            }
                            .padding(.top, 8)
                        }
                    } else {
                        ProgressView()
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("Doctor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingDoctor = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: Actions

    /// A tap while a job runs must never be silent (v0.5: "won't
    /// extract"): log it and re-show the running job sheet.
    private func jobBusy(_ action: String) -> Bool {
        guard job.running else { return false }
        HaveLog.breadcrumb("\(action) tapped while job running: \(job.label)")
        showingJob = true
        return true
    }

    /// Save the current password to Keychain. Call ONLY after it has
    /// actually worked (successful extract or payload verify) — listing
    /// an archive does not prove the password (ZIP entries list fine
    /// with a wrong one), so a merely-typed password is never saved.
    private func saveVerifiedPassword() {
        if savePasswords, !password.isEmpty, encrypted || needsPassword {
            PasswordStore.save(password)
        }
    }

    /// Verify a candidate password against the smallest encrypted file
    /// entry (payload probe to temp, deleted after). Returns true/false,
    /// or nil when inconclusive (no small encrypted entry, or the probe
    /// failed for a non-password reason like corruption).
    private func verifyPassword(_ candidate: String,
                                entries: [ArchiveEntry]) async -> Bool? {
        guard let probe = entries
            .filter({ $0.encrypted && !$0.isDirectory && $0.size > 0 })
            .min(by: { $0.size < $1.size }),
            probe.size <= 64_000_000 else { return nil }
        let url = archive
        do {
            let temp = try await Task.detached(priority: .userInitiated) {
                try ArchiveEngine.extractSingle(url, entry: probe,
                                                password: candidate)
            }.value
            // extractSingle puts the file in its own temp folder.
            try? FileManager.default.removeItem(
                at: temp.deletingLastPathComponent())
            return true
        } catch let error as ArchiveError {
            switch error {
            case .encrypted, .wrongPassword:
                return false
            default:
                return nil
            }
        } catch {
            return nil
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        let url = archive
        var pass = password.isEmpty ? nil : password
        var passProvenByList = false
        do {
            var result: (format: ArchiveFormat, entries: [ArchiveEntry])
            do {
                result = try await Task.detached(priority: .userInitiated) {
                    try ArchiveEngine.list(url, password: pass)
                }.value
            } catch let error as ArchiveError {
                // Listing itself needs the password (7Z/RAR headers):
                // auto-try saved passwords, gated on the setting.
                var recovered: (format: ArchiveFormat, entries: [ArchiveEntry])?
                if pass == nil, savePasswords, case .encrypted = error {
                    for saved in PasswordStore.all() {
                        if let attempt = try? await Task.detached(priority: .userInitiated, operation: {
                            try ArchiveEngine.list(url, password: saved)
                        }).value {
                            recovered = attempt
                            pass = saved
                            password = saved
                            passProvenByList = true
                            HaveLog.log("saved password opened \(url.lastPathComponent)")
                            break
                        }
                    }
                }
                guard let recovered else { throw error }
                result = recovered
            }
            format = result.format
            entries = result.entries
            HaveLog.log("listed \(url.lastPathComponent): \(result.entries.count) entries, total \(ArchiveEngine.saturatingSum(result.entries.map { $0.size })) bytes")
            loadError = nil
            // Entries are encrypted but listing worked without/with a
            // password (ZIP): the password is unproven until a payload
            // probe passes.
            let hasEncrypted = result.entries.contains { $0.encrypted }
            needsPassword = hasEncrypted && pass == nil
            if hasEncrypted, let typed = pass, !passProvenByList {
                let verdict = await verifyPassword(typed, entries: result.entries)
                if verdict == false {
                    // Wrong password: clear it, never save it, re-prompt.
                    password = ""
                    pass = nil
                    needsPassword = true
                    loadError = nil
                    passwordPromptMessage = "Wrong password. Try again."
                } else if verdict == true {
                    saveVerifiedPassword()
                    needsPassword = false
                }
                // Inconclusive probe: keep the password for extract,
                // save it only if that extract succeeds.
            } else if hasEncrypted, pass == nil, savePasswords {
                // No password yet: auto-try saved ones against a payload.
                for saved in PasswordStore.all() {
                    if await verifyPassword(saved, entries: result.entries) == true {
                        password = saved
                        pass = saved
                        needsPassword = false
                        HaveLog.log("saved password verified \(url.lastPathComponent)")
                        break
                    }
                }
            }
            if depth == 0 {
                recents.add(url, format: result.format.rawValue)
            }
            if needsPassword {
                haveDelayed { showingPasswordPrompt = true }
            }
        } catch let error as ArchiveError {
            if case .encrypted = error {
                needsPassword = true
                loadError = "This archive is password-protected."
                haveDelayed { showingPasswordPrompt = true }
            } else if case .wrongPassword = error {
                password = ""
                needsPassword = true
                loadError = "Wrong password."
                passwordPromptMessage = "Wrong password. Try again."
                haveDelayed { showingPasswordPrompt = true }
            } else {
                loadError = error.localizedDescription
            }
            format = try? ArchiveEngine.detectFormat(url)
        } catch {
            HaveLog.log("list FAILED \(url.lastPathComponent): \(error.localizedDescription)")
            loadError = error.localizedDescription
        }
    }

    private func isArchiveName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return [".zip", ".7z", ".rar", ".tar", ".tgz", ".tar.gz", ".tar.xz",
                ".tar.bz2", ".tbz2", ".xz", ".gz", ".bz2", ".iso", ".ipa",
                ".apk", ".jar", ".epub", ".docx", ".xlsx", ".pptx", ".odt",
                ".cbz", ".deb", ".ar"]
            .contains { lower.hasSuffix($0) }
    }

    private func peek(_ entry: ArchiveEntry) {
        guard !jobBusy("peek") else { return }
        if isArchiveName(entry.name) {
            guard depth < 5 else {
                alertMessage = "Nested archive limit reached (5 levels) — extract this one first."
                return
            }
            if bombWarning, entry.size > ArchiveEngine.freeSpace() {
                alertMessage = "Inner archive is bigger than your free space."
                return
            }
        }
        let url = archive
        let pass = password.isEmpty ? nil : password
        job.start("Opening \(entry.name)…")
        showingJob = true
        let control = job.control
        Task {
            do {
                let temp = try await Task.detached(priority: .userInitiated) {
                    try ArchiveEngine.extractSingle(url, entry: entry, password: pass,
                                                    control: control) { fraction, label in
                        Task { @MainActor in job.update(fraction: fraction, label: label) }
                    }
                }.value
                saveVerifiedPassword()
                job.finish(message: entry.name)
                showingJob = false
                haveDelayed {
                    if isArchiveName(entry.name) {
                        nestedArchive = temp
                    } else {
                        previewURL = temp
                    }
                }
            } catch {
                job.fail(error)
            }
        }
    }

    private func share(_ entry: ArchiveEntry) {
        guard !jobBusy("share") else { return }
        let url = archive
        let pass = password.isEmpty ? nil : password
        job.start("Preparing \(entry.name)…")
        showingJob = true
        let control = job.control
        Task {
            do {
                let temp = try await Task.detached(priority: .userInitiated) {
                    try ArchiveEngine.extractSingle(url, entry: entry, password: pass,
                                                    control: control) { fraction, label in
                        Task { @MainActor in job.update(fraction: fraction, label: label) }
                    }
                }.value
                saveVerifiedPassword()
                job.finish(message: entry.name)
                showingJob = false
                haveDelayed { shareURL = temp }
            } catch {
                job.fail(error)
            }
        }
    }

    private func runExtract(selected: Set<String>?, storageSaver: Bool) {
        // Archive-bomb check: expansion ratio > 100x and > 1 GB.
        let archiveSize = max(1, ArchiveEngine.fileSize(archive))
        if bombWarning, selected == nil,
           totalSize > 1_000_000_000, totalSize / archiveSize > 100 {
            confirmBomb = { self.performExtract(selected: selected,
                                                storageSaver: storageSaver) }
            return
        }
        performExtract(selected: selected, storageSaver: storageSaver)
    }

    private func performExtract(selected: Set<String>?, storageSaver: Bool) {
        guard !jobBusy("extract") else { return }
        HaveLog.breadcrumb("extract tapped \(archive.lastPathComponent) selected=\(selected?.count.description ?? "all") storageSaver=\(storageSaver) total=\(totalSize) free=\(ArchiveEngine.freeSpace())")
        let url = archive
        let pass = password.isEmpty ? nil : password
        let destination = ArchiveEngine.dedupedFolder(
            ArchiveEngine.baseName(of: url),
            in: AppDirs.extractRoot(toExtractedFolder: extractToFolder))
        let needed = selected == nil ? totalSize
            : ArchiveEngine.saturatingSum(
                entries.filter { ArchiveEngine.isSelected($0.path, in: selected) }.map { $0.size })
        let free = ArchiveEngine.freeSpace()
        let isZip = format == .zip
        if !storageSaver || !isZip {
            if needed > free {
                job.start("Extracting…")
                showingJob = true
                job.fail(ArchiveError.notEnoughSpace(needed: needed, free: free))
                return
            }
        }
        job.start("Extracting…")
        showingJob = true
        let control = job.control
        let archiveBytes = ArchiveEngine.fileSize(archive)
        let externalLarge = !haveIsInInbox(archive) && archiveBytes > 256 * 1024 * 1024
        // Delete-after on a large in-place archive: extracting in place
        // and keeping the original beats copying 6+ GB just to delete
        // the copy. Storage Saver still needs its own copy (checked).
        let deleteAfterExtract = (deleteAfter && !externalLarge)
            || (storageSaver && !isZip && !externalLarge)
        // Storage Saver / delete-after may only consume HaveIt's own
        // Inbox copy. An archive opened from Library (or a nested temp)
        // is imported to Inbox first; the original is never deleted.
        let needsInboxCopy = storageSaver || deleteAfterExtract
        if storageSaver, externalLarge, archiveBytes > free {
            job.start("Extracting…")
            showingJob = true
            job.fail(ArchiveError.io("Storage Saver needs to copy this \(byteString(archiveBytes)) archive first, but only \(byteString(free)) is free. Use Extract all instead — it reads the archive in place."))
            return
        }
        Task {
            do {
                let (count, workURL) = try await Task.detached(priority: .userInitiated) { () throws -> (Int, URL) in
                    let progress: ArchiveEngine.Progress = { fraction, label in
                        Task { @MainActor in
                            job.update(fraction: fraction, label: label)
                        }
                    }
                    var workURL = url
                    if needsInboxCopy, !haveIsInInbox(url) {
                        workURL = try AppDirs.importToInbox(url)
                    }
                    if storageSaver, isZip, selected == nil {
                        let count = try StorageSaver.extractZipCleaningBehind(
                            workURL, into: destination, password: pass,
                            control: control, progress: progress)
                        return (count, workURL)
                    }
                    let count = try ArchiveEngine.extract(
                        workURL, selected: selected, into: destination,
                        password: pass, control: control, progress: progress)
                    if deleteAfterExtract {
                        try? FileManager.default.removeItem(at: workURL)
                    }
                    return (count, workURL)
                }.value
                HaveLog.log("extract DONE \(url.lastPathComponent): \(count) files -> \(destination.lastPathComponent)")
                saveVerifiedPassword()
                job.finish(message: "\(count) files extracted to \(destination.lastPathComponent)")
                if (storageSaver && isZip) || deleteAfterExtract {
                    // Only the consumed Inbox copy leaves Recents; a
                    // Library original that was imported first stays.
                    recents.remove(RecentArchive(path: workURL.path, name: "",
                                                 size: 0, format: "", date: Date()))
                }
            } catch {
                HaveLog.log("extract FAILED \(url.lastPathComponent): \(error.localizedDescription)")
                // Clean the partial output folder on fail/cancel. Except
                // Storage Saver ZIP: the archive copy was being consumed
                // behind the extract, so the partial files may be the
                // only copy left — keep them.
                if !(storageSaver && isZip) {
                    try? FileManager.default.removeItem(at: destination)
                }
                job.fail(error)
                if let archiveError = error as? ArchiveError {
                    switch archiveError {
                    case .encrypted, .wrongPassword:
                        if case .wrongPassword = archiveError {
                            password = ""
                            passwordPromptMessage = "Wrong password. Try again."
                        }
                        needsPassword = true
                        showingJob = false
                        haveDelayed { showingPasswordPrompt = true }
                    default:
                        break
                    }
                }
            }
        }
    }

    private func runDoctor() {
        guard !jobBusy("doctor") else { return }
        let url = archive
        let pass = password.isEmpty ? nil : password
        job.start("Doctor scanning…")
        showingJob = true
        let control = job.control
        Task {
            let report = await Task.detached(priority: .userInitiated) {
                Doctor.diagnose(url, password: pass, control: control) { fraction, label in
                    Task { @MainActor in job.update(fraction: fraction, label: label) }
                }
            }.value
            doctorReport = report
            if report.cancelled {
                job.fail(ArchiveError.cancelled)
                return
            }
            job.finish(message: "Doctor done")
            showingJob = false
            haveDelayed { showingDoctor = true }
        }
    }

    private func runRecover() {
        guard !jobBusy("recover") else { return }
        let url = archive
        let pass = password.isEmpty ? nil : password
        let destination = ArchiveEngine.dedupedFolder(
            ArchiveEngine.baseName(of: url) + "-recovered",
            in: AppDirs.extractRoot(toExtractedFolder: extractToFolder))
        job.start("Recovering…")
        showingJob = true
        let control = job.control
        Task {
            do {
                let count = try await Task.detached(priority: .userInitiated) { () throws -> Int in
                    let progress: ArchiveEngine.Progress = { fraction, label in
                        Task { @MainActor in job.update(fraction: fraction, label: label) }
                    }
                    if (try? ArchiveEngine.detectFormat(url)) == .zip {
                        return try Doctor.extractRecoveredZip(
                            url, into: destination, password: pass,
                            control: control, progress: progress)
                    }
                    return try ArchiveEngine.extract(
                        url, selected: nil, into: destination, password: pass,
                        control: control, progress: progress)
                }.value
                saveVerifiedPassword()
                job.finish(message: "\(count) files recovered to \(destination.lastPathComponent)")
            } catch {
                try? FileManager.default.removeItem(at: destination)
                job.fail(error)
            }
        }
    }

    private func runConvert(_ target: ConvertArchive.Target) {
        guard !jobBusy("convert") else { return }
        let url = archive
        let pass = password.isEmpty ? nil : password
        job.start("Converting to \(target.rawValue)…")
        showingJob = true
        let control = job.control
        Task {
            do {
                let output = try await Task.detached(priority: .userInitiated) {
                    try ConvertArchive.convert(
                        url, to: target, password: pass,
                        into: AppDirs.extractRoot(toExtractedFolder: extractToFolder),
                        control: control) { fraction, label in
                        Task { @MainActor in job.update(fraction: fraction, label: label) }
                    }
                }.value
                saveVerifiedPassword()
                job.finish(message: "Converted to \(output.lastPathComponent) in Library")
            } catch {
                job.fail(error)
            }
        }
    }

    private func runChecksum() {
        guard !jobBusy("checksum") else { return }
        let url = archive
        job.start("Hashing \(url.lastPathComponent)…")
        showingJob = true
        let control = job.control
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try Checksum.hashes(of: url, control: control)
                }.value
                job.finish(message: "SHA-256 \(result.sha256)")
            } catch {
                job.fail(error)
            }
        }
    }
}
