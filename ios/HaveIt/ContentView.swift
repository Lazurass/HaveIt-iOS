import QuickLook
import SwiftUI
import UniformTypeIdentifiers

enum HaveTab: String, CaseIterable {
    case home, library, settings
    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .library: return "folder.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

struct ContentView: View {
    /// Once per launch, even if ContentView is recreated; the crash
    /// marker itself stays until the logs are viewed/cleared.
    private static var crashAlertShownThisLaunch = false

    @Binding var incomingArchive: URL?
    @State private var tab: HaveTab = .home
    @State private var openedArchive: URL?
    @State private var showingCrashAlert = false
    @AppStorage("haveitShowLogs") private var showLogsFlag = false
    @Environment(\.haveAccent) private var accent

    var body: some View {
        ZStack {
            Backdrop()
            VStack(spacing: 12) {
                HeaderView()
                Group {
                    switch tab {
                    case .home:
                        HomeView(openedArchive: $openedArchive)
                    case .library:
                        LibraryView(openedArchive: $openedArchive)
                    case .settings:
                        SettingsView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                tabBar
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 6)
        }
        .sheet(item: $openedArchive) { url in
            NavigationStack {
                ArchiveDetailView(archive: url)
            }
        }
        .onAppear {
            if HaveLog.crashPending, !Self.crashAlertShownThisLaunch {
                Self.crashAlertShownThisLaunch = true
                showingCrashAlert = true
            }
        }
        .alert("HaveIt crashed last time", isPresented: $showingCrashAlert) {
            Button("View crash logs") {
                showLogsFlag = true
                tab = .settings
            }
            Button("Later", role: .cancel) {}
        } message: {
            Text("The crash was saved to Settings → Crash Logs (and Files → HaveIt → HaveIt-log.txt). Send it to Lazurass so it gets fixed.")
        }
        .onChange(of: incomingArchive) { _, newValue in
            if let newValue {
                openedArchive = newValue
                incomingArchive = nil
            }
        }
    }

    /// Custom icon-only tab bar, in the layout (never overlays content).
    private var tabBar: some View {
        HStack {
            ForEach(HaveTab.allCases, id: \.self) { item in
                Button {
                    tab = item
                } label: {
                    Image(systemName: item.icon)
                        .font(.system(size: 21, weight: .semibold))
                        .frame(width: 72, height: 44)
                        .foregroundStyle(tab == item ? Color.black : Color.secondary)
                        .background(tab == item ? accent : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 19,
                                                         style: .continuous))
                }
                .accessibilityLabel(item.rawValue.capitalized)
                if item != .settings { Spacer() }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .haveGlass(cornerRadius: 28)
    }
}

extension URL: @retroactive Identifiable {
    public var id: String { path }
}

// MARK: - Home

struct HomeView: View {
    @Binding var openedArchive: URL?
    @EnvironmentObject private var recents: RecentStore
    @Environment(\.haveAccent) private var accent
    @State private var pickingArchive = false
    @State private var showingPack = false
    @State private var showingBatch = false
    @State private var showingJoin = false
    @State private var showingChecksum = false
    @State private var errorMessage: String?
    @State private var importing = false

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Hand me an archive.")
                        .font(.system(size: 27, weight: .black))
                    Text("Browse inside first, extract what you want, get it handed straight to you.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button {
                        pickingArchive = true
                    } label: {
                        HStack(spacing: 10) {
                            if importing {
                                ProgressView().tint(.black)
                            }
                            Text(importing ? "Importing…" : "Pick archive")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(accent, in: RoundedRectangle(
                            cornerRadius: 18, style: .continuous))
                        .foregroundStyle(.black)
                    }
                    .disabled(importing)
                    .opacity(importing ? 0.7 : 1)
                    .padding(.top, 6)
                    Button {
                        showingPack = true
                    } label: {
                        Label("Pack It — create an archive", systemImage: "archivebox.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                    }
                    .haveCard(cornerRadius: 18)
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .haveGlass(cornerRadius: 26)

                HStack {
                    Text("TOOLS")
                        .font(.caption.weight(.heavy)).tracking(1.2)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 4)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())],
                          spacing: 9) {
                    toolCard("Batch Extract", "many archives at once",
                             "doc.on.doc.fill") { showingBatch = true }
                    toolCard("Join Parts", ".001 + .002 → one file",
                             "puzzlepiece.fill") { showingJoin = true }
                    toolCard("Checksum", "SHA-256 + MD5",
                             "number.square.fill") { showingChecksum = true }
                    toolCard("Pack It", "create ZIP / 7Z / TAR.GZ",
                             "archivebox.fill") { showingPack = true }
                }
                Text("Inside any archive: Peek preview/share, Storage Saver clean-behind extract, Doctor repair, nested archives, convert format.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)

                HStack {
                    Text("RECENT")
                        .font(.caption.weight(.heavy)).tracking(1.2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !recents.recents.isEmpty {
                        Button("Clear") { recents.clearAll() }
                            .font(.caption.weight(.semibold))
                    }
                }
                .padding(.horizontal, 4)

                if recents.recents.isEmpty {
                    Text("Nothing yet. Pick an archive and it lands here.")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .haveCard()
                } else {
                    ForEach(recents.recents) { recent in
                        Button {
                            openedArchive = recent.url
                        } label: {
                            HStack(spacing: 12) {
                                Text(recent.format)
                                    .font(.caption2.weight(.black))
                                    .frame(width: 46, height: 46)
                                    .background(accent, in: RoundedRectangle(
                                        cornerRadius: 13, style: .continuous))
                                    .foregroundStyle(.black)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(recent.name)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Text(byteString(recent.size))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .foregroundStyle(.secondary)
                            }
                            .padding(13)
                            .haveCard()
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Remove from Recent", role: .destructive) {
                                recents.remove(recent)
                            }
                        }
                    }
                }
            }
            .padding(.bottom, 8)
        }
        .fileImporter(isPresented: $pickingArchive,
                      allowedContentTypes: havePickerTypes,
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                importing = true
                // Copy off the main thread (big archive inline = freeze/watchdog).
                Task.detached(priority: .userInitiated) {
                    do {
                        let imported = try AppDirs.preparePickedArchive(url)
                        await MainActor.run {
                            importing = false
                            openedArchive = imported
                        }
                    } catch {
                        HaveLog.log("pick FAILED \(url.lastPathComponent): \(error.localizedDescription)")
                        await MainActor.run {
                            importing = false
                            errorMessage = ArchiveError.humanMessage(for: error)
                        }
                    }
                }
            case .failure(let error):
                // Cancelling the picker is not an error.
                if !isPickerCancel(error) {
                    HaveLog.log("picker FAILED: \(error.localizedDescription)")
                    errorMessage = "Couldn't pick that file: \(ArchiveError.humanMessage(for: error))"
                }
            }
        }
        .sheet(isPresented: $showingPack) {
            NavigationStack { PackView() }
        }
        .sheet(isPresented: $showingBatch) {
            NavigationStack { BatchView() }
        }
        .sheet(isPresented: $showingJoin) {
            NavigationStack {
                JoinView { joined in openedArchive = joined }
            }
        }
        .sheet(isPresented: $showingChecksum) {
            NavigationStack { ChecksumView() }
        }
        .alert("HaveIt", isPresented: .constant(errorMessage != nil)) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }
}

extension HomeView {
    func toolCard(_ title: String, _ subtitle: String, _ icon: String,
                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(accent)
                Text(title).font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .haveCard(cornerRadius: 18)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Library

struct LibraryView: View {
    @Binding var openedArchive: URL?
    @State private var items: [URL] = []
    @State private var previewURL: URL?
    @State private var search = ""
    @Environment(\.haveAccent) private var accent

    private var filtered: [URL] {
        search.isEmpty ? items
            : items.filter { $0.lastPathComponent.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search extracted files", text: $search)
                    .autocorrectionDisabled()
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .haveCard(cornerRadius: 999)

            ScrollView {
                VStack(spacing: 10) {
                    HStack {
                        Text("EXTRACTED")
                            .font(.caption.weight(.heavy)).tracking(1.2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            reload()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel("Refresh")
                    }
                    .padding(.horizontal, 4)

                    if filtered.isEmpty {
                        Text("Nothing extracted yet. Everything you extract lands here and in Files → HaveIt.")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                            .haveCard()
                    }
                    ForEach(filtered, id: \.path) { url in
                        LibraryRow(url: url, onDelete: reload,
                                   onOpenArchive: { openedArchive = $0 },
                                   onPreview: { previewURL = $0 })
                    }
                }
                .padding(.bottom, 8)
            }
        }
        .onAppear(perform: reload)
        .quickLookPreview($previewURL)
    }

    private func reload() {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: AppDirs.documents, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        items = contents
            .filter { $0.lastPathComponent != "Inbox" }
            .sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
    }
}

struct LibraryRow: View {
    let url: URL
    var onDelete: () -> Void
    var onOpenArchive: (URL) -> Void = { _ in }
    var onPreview: (URL) -> Void = { _ in }
    @Environment(\.haveAccent) private var accent
    @State private var showingContents = false
    @State private var confirmDelete = false
    @State private var deleteError: String?

    private var isArchive: Bool {
        let lower = url.lastPathComponent.lowercased()
        return [".zip", ".7z", ".rar", ".tar", ".tgz", ".tar.gz", ".tar.xz",
                ".tar.bz2", ".xz", ".gz", ".bz2", ".iso", ".ipa", ".apk",
                ".jar", ".epub", ".docx", ".xlsx", ".pptx", ".odt", ".cbz",
                ".deb", ".ar"].contains { lower.hasSuffix($0) }
    }

    private var isDirectory: Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }
    private var detail: String {
        if isDirectory {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil)) ?? []
            return "\(files.count) items"
        }
        return byteString(ArchiveEngine.fileSize(url))
    }

    var body: some View {
        HStack(spacing: 12) {
            // Whole row (badge + name + chevron) is one tap target;
            // only Share/Delete are separate buttons.
            Button {
                if isDirectory {
                    showingContents = true
                } else if isArchive {
                    onOpenArchive(url)
                } else {
                    onPreview(url)
                }
            } label: {
                HStack(spacing: 12) {
                    Text(isDirectory ? "DIR" : (url.pathExtension.uppercased().isEmpty
                                                ? "FILE" : url.pathExtension.uppercased()))
                        .font(.caption2.weight(.black))
                        .frame(width: 46, height: 46)
                        .background(isDirectory ? accent : Color(.tertiarySystemFill),
                                    in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                        .foregroundStyle(isDirectory ? Color.black : Color.primary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(url.lastPathComponent)
                            .font(.subheadline.weight(.semibold)).lineLimit(1)
                            .foregroundStyle(.primary)
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: isDirectory ? "chevron.right"
                          : (isArchive ? "archivebox" : "eye"))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isDirectory ? "Open folder"
                                : (isArchive ? "Open archive" : "Preview"))
            ShareLink(item: url) {
                Image(systemName: "square.and.arrow.up")
            }
            .accessibilityLabel("Share")
            Button(role: .destructive) {
                confirmDelete = true
            } label: {
                Image(systemName: "trash")
            }
            .accessibilityLabel("Delete")
            .alert("Delete \(url.lastPathComponent)?", isPresented: $confirmDelete) {
                Button("Delete", role: .destructive) {
                    do {
                        try FileManager.default.removeItem(at: url)
                        onDelete()
                    } catch {
                        // Delay: this runs inside the confirm alert's
                        // dismissal, same-tick alert would be dropped.
                        let message = "Couldn't delete \(url.lastPathComponent): \(error.localizedDescription)"
                        haveDelayed { deleteError = message }
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            .alert("HaveIt", isPresented: .constant(deleteError != nil)) {
                Button("OK") { deleteError = nil }
            } message: {
                Text(deleteError ?? "")
            }
        }
        .padding(13)
        .haveCard()
        .sheet(isPresented: $showingContents) {
            NavigationStack {
                FolderContentsView(folder: url,
                                   onOpenArchive: onOpenArchive)
            }
        }
    }
}

struct FolderContentsView: View {
    let folder: URL
    var onOpenArchive: (URL) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var items: [URL] = []
    @State private var previewURL: URL?
    @State private var pushedFolder: URL?

    private func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }
    private func isArchive(_ url: URL) -> Bool {
        let lower = url.lastPathComponent.lowercased()
        return [".zip", ".7z", ".rar", ".tar", ".tgz", ".tar.gz", ".tar.xz",
                ".tar.bz2", ".xz", ".gz", ".bz2", ".iso", ".ipa", ".apk",
                ".jar", ".epub", ".docx", ".xlsx", ".pptx", ".odt", ".cbz",
                ".deb", ".ar"].contains { lower.hasSuffix($0) }
    }

    var body: some View {
        List(items, id: \.path) { url in
            HStack {
                // Whole row is one tap target; only Share is separate.
                Button {
                    if isDirectory(url) {
                        pushedFolder = url
                    } else if isArchive(url) {
                        dismiss()
                        haveDelayed { onOpenArchive(url) }
                    } else {
                        previewURL = url
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: isDirectory(url) ? "folder.fill"
                              : (isArchive(url) ? "archivebox.fill" : "doc.fill"))
                        VStack(alignment: .leading) {
                            Text(url.lastPathComponent).lineLimit(1)
                                .foregroundStyle(.primary)
                            Text(isDirectory(url) ? "Folder"
                                 : byteString(ArchiveEngine.fileSize(url)))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if isDirectory(url) {
                            Image(systemName: "chevron.right")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isDirectory(url) ? "Open folder"
                                    : (isArchive(url) ? "Open archive" : "Preview"))
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("Share")
            }
        }
        .navigationTitle(folder.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $pushedFolder) { subfolder in
            FolderContentsView(folder: subfolder,
                               onOpenArchive: onOpenArchive)
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
        .quickLookPreview($previewURL)
        .onAppear {
            items = ((try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil)) ?? [])
                .sorted { $0.lastPathComponent.lowercased()
                    < $1.lastPathComponent.lowercased() }
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject private var recents: RecentStore
    @AppStorage("haveitAppColor") private var appColorRaw = AppColor.green.rawValue
    @AppStorage("haveitAppearance") private var appearanceRaw = Appearance.liquidGlass.rawValue
    @AppStorage("haveitExtractToFolder") private var extractToFolder = false
    @AppStorage("haveitDeleteAfter") private var deleteAfter = false
    @AppStorage("haveitBombWarning") private var bombWarning = true
    @AppStorage("haveitStorageSaverDefault") private var storageSaverDefault = false
    @AppStorage("haveitShowLogs") private var showLogsFlag = false
    @State private var showingLogs = false
    @Environment(\.haveAccent) private var accent

    private let formats: [(String, String, Bool)] = [
        ("ZIP", "AES + ZipCrypto pw", true), ("7Z", "encrypted", true),
        ("RAR", "RAR4 + RAR5", true), ("TAR", "plain tar", true),
        ("TAR.GZ", "tar + gzip", true), ("TAR.BZ2", "tar + bzip2", true),
        ("TAR.XZ", "tar + xz", true), ("ISO", "ISO9660/Joliet", true),
        ("XZ", "lzma2", true), ("GZ", "gzip", true),
        ("BZ2", "bzip2", true), ("DEB", "packages", true),
        ("AR", ".a libraries", true), ("IPA", "apps", true),
        ("APK", "android", true), ("EPUB", "books", true),
        ("DOCX", "zip in disguise", true), ("XLSX", "zip in disguise", true),
        ("PPTX", "zip in disguise", true), ("ODT", "zip in disguise", true),
        ("JAR", "java", true), ("CBZ", "comics", true),
        ("CAB", "not supported", false), ("ZST", "not supported", false),
        ("DMG", "not supported", false), ("MSI", "not supported", false),
    ]
    @State private var inboxSize: Int64 = 0
    @State private var savedPasswordCount = 0
    @State private var confirmClearInbox = false
    @State private var settingsError: String?
    @AppStorage("haveitSavePasswords") private var savePasswords = true

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                sectionTitle("SETTINGS")
                settingRow("App color", AppColor(rawValue: appColorRaw)?.label ?? "Green") {
                    HStack(spacing: 10) {
                        ForEach(AppColor.allCases) { color in
                            Button {
                                appColorRaw = color.rawValue
                            } label: {
                                Circle()
                                    .fill(color.color)
                                    .frame(width: 26, height: 26)
                                    .overlay {
                                        if appColorRaw == color.rawValue {
                                            Circle().stroke(Color.primary, lineWidth: 2.5)
                                        }
                                    }
                            }
                            .accessibilityLabel(color.label)
                        }
                    }
                }
                settingRow("Appearance",
                           Appearance(rawValue: appearanceRaw)?.label ?? "Liquid Glass") {
                    Menu {
                        ForEach(Appearance.allCases) { appearance in
                            Button(appearance.label) { appearanceRaw = appearance.rawValue }
                        }
                    } label: {
                        Image(systemName: "chevron.up.chevron.down")
                    }
                    .accessibilityLabel("Change appearance")
                }
                toggleRow("Extract to Extracted folder",
                          extractToFolder ? "Files → HaveIt → Extracted" : "Files → HaveIt",
                          isOn: $extractToFolder)
                toggleRow("Storage Saver by default",
                          "Clean the archive behind while extracting (ZIP)",
                          isOn: $storageSaverDefault)
                toggleRow("Delete archive after extract", deleteAfter ? "On" : "Off",
                          isOn: $deleteAfter)
                toggleRow("Archive-bomb warning", bombWarning ? "On" : "Off",
                          isOn: $bombWarning)
                toggleRow("Save archive passwords",
                          "Keychain · auto-tried on encrypted archives",
                          isOn: $savePasswords)
                if savedPasswordCount > 0 {
                    settingRow("Saved passwords", "\(savedPasswordCount) in Keychain") {
                        Button("Clear", role: .destructive) {
                            PasswordStore.clearAll()
                            savedPasswordCount = 0
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                }
                settingRow("Free storage",
                           byteString(ArchiveEngine.freeSpace()) + " free") {
                    EmptyView()
                }
                settingRow("Imported copies (Inbox)",
                           byteString(inboxSize) + " · copies of picked archives") {
                    Button("Clear", role: .destructive) {
                        confirmClearInbox = true
                    }
                    .font(.subheadline.weight(.semibold))
                    .disabled(inboxSize == 0)
                }

                sectionTitle("EXTRACTABLE FILES")
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()),
                                    GridItem(.flexible())], spacing: 9) {
                    ForEach(formats, id: \.0) { format in
                        VStack(spacing: 3) {
                            Text(format.0)
                                .font(.subheadline.weight(.black))
                                .foregroundStyle(format.2 ? Color.primary : Color.secondary)
                            Text(format.1)
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .opacity(format.2 ? 1 : 0.55)
                        .haveCard(cornerRadius: 18)
                    }
                }
                Text("Detected by magic bytes, not just the extension. Misnamed file? HaveIt still knows.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)

                sectionTitle("ABOUT")
                Link(destination: URL(string: "https://github.com/Lazurass")!) {
                    HStack(spacing: 12) {
                        AsyncImage(
                            url: URL(string: "https://github.com/Lazurass.png?size=92")
                        ) { phase in
                            switch phase {
                            case .success(let image):
                                image.resizable().scaledToFill()
                            case .failure:
                                // Load failed (offline etc.): initial badge.
                                Text("L")
                                    .font(.headline.weight(.black))
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .background(accent)
                                    .foregroundStyle(.black)
                            case .empty:
                                // Still loading.
                                ProgressView()
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .background(accent.opacity(0.35))
                            @unknown default:
                                Text("L")
                                    .font(.headline.weight(.black))
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .background(accent)
                                    .foregroundStyle(.black)
                            }
                        }
                        .frame(width: 46, height: 46)
                        .clipShape(Circle())
                        .overlay {
                            Circle().stroke(accent, lineWidth: 2)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Lazurass").font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.left.forwardslash.chevron.right")
                                    .font(.caption2)
                                Text("github.com/Lazurass")
                                    .font(.caption)
                            }
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
                    }
                    .padding(13)
                    .haveCard()
                }
                .buttonStyle(.plain)
                Link(destination: URL(string: "https://github.com/Lazurass/HaveIt-iOS")!) {
                    settingRow("HaveIt on GitHub", "Source, releases, issues") {
                        Image(systemName: "arrow.up.right")
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                settingRow("Version", versionString) { EmptyView() }
                sectionTitle("CRASH LOGS")
                Button {
                    showingLogs = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.headline)
                            .frame(width: 46, height: 46)
                            .background(accent, in: RoundedRectangle(
                                cornerRadius: 13, style: .continuous))
                            .foregroundStyle(.black)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Crash Logs").font(.subheadline.weight(.semibold))
                            Text(HaveLog.crashPending
                                 ? "A crash was recorded — tap to view/share"
                                 : "Files → HaveIt → HaveIt-log.txt")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    .padding(13)
                    .haveCard()
                }
                .buttonStyle(.plain)
            }
            .padding(.bottom, 8)
        }
        .onAppear {
            refreshStorage()
            savedPasswordCount = PasswordStore.count
            if showLogsFlag {
                showLogsFlag = false
                haveDelayed { showingLogs = true }
            }
        }
        .sheet(isPresented: $showingLogs) {
            NavigationStack { LogsView() }
        }
        .alert("Clear imported copies?", isPresented: $confirmClearInbox) {
            Button("Clear", role: .destructive) { clearInbox() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes HaveIt's Inbox copies of picked archives (\(byteString(inboxSize))). Extracted files and your originals outside HaveIt are untouched. Recents pointing at cleared copies are removed.")
        }
        .alert("HaveIt", isPresented: .constant(settingsError != nil)) {
            Button("OK") { settingsError = nil }
        } message: {
            Text(settingsError ?? "")
        }
    }

    private var versionString: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"]
            as? String ?? "0.5"
        return "HaveIt v\(version)"
    }

    private func refreshStorage() {
        let inbox = AppDirs.inbox
        Task.detached(priority: .utility) {
            var total: Int64 = 0
            if let enumerator = FileManager.default.enumerator(
                at: inbox, includingPropertiesForKeys: [.fileSizeKey]) {
                for case let file as URL in enumerator {
                    total += ArchiveEngine.fileSize(file)
                }
            }
            let size = total
            await MainActor.run { inboxSize = size }
        }
    }

    private func clearInbox() {
        let inbox = AppDirs.inbox
        Task.detached(priority: .userInitiated) {
            let contents = (try? FileManager.default.contentsOfDirectory(
                at: inbox, includingPropertiesForKeys: nil)) ?? []
            var failures = 0
            for url in contents {
                do {
                    try FileManager.default.removeItem(at: url)
                } catch {
                    failures += 1
                }
            }
            HaveLog.log("cleared inbox copies (failures=\(failures))")
            await MainActor.run {
                // Prune recents that pointed at cleared Inbox copies,
                // then recompute the real remaining size.
                for recent in recents.recents
                where recent.path.hasPrefix(inbox.path + "/") {
                    recents.remove(recent)
                }
                if failures > 0 {
                    settingsError = "\(failures) imported cop\(failures == 1 ? "y" : "ies") couldn't be deleted."
                }
                refreshStorage()
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        HStack {
            Text(title)
                .font(.caption.weight(.heavy)).tracking(1.2)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 4)
        .padding(.top, 8)
    }

    private func settingRow<Accessory: View>(_ title: String, _ subtitle: String,
                                             @ViewBuilder accessory: () -> Accessory) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            accessory()
        }
        .padding(13)
        .haveCard()
    }

    private func toggleRow(_ title: String, _ subtitle: String,
                           isOn: Binding<Bool>) -> some View {
        settingRow(title, subtitle) {
            Toggle("", isOn: isOn)
                .labelsHidden()
                .tint(accent)
        }
    }
}


// MARK: - Crash Logs

struct LogsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var logText = ""
    @State private var loading = true
    @State private var confirmClear = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if loading {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Loading logs…").foregroundStyle(.secondary)
                        }
                        .padding(16)
                    } else {
                        Text(logText.isEmpty ? "No log yet." : logText)
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                            .textSelection(.enabled)
                    }
                    Color.clear
                        .frame(height: 1)
                        .id("logBottom")
                }
            }
            .onChange(of: logText) { _, _ in
                // Newest entries are at the end of the file.
                proxy.scrollTo("logBottom", anchor: .bottom)
            }
        }
        .navigationTitle("Crash Logs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
            }
            ToolbarItemGroup(placement: .confirmationAction) {
                ShareLink(item: HaveLog.logURL) {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("Share log file")
                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    Image(systemName: "trash")
                }
                .accessibilityLabel("Clear logs")
            }
        }
        .alert("Clear logs?", isPresented: $confirmClear) {
            Button("Clear", role: .destructive) {
                HaveLog.clear()
                reload()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes HaveIt-log.txt and the crash marker.")
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        // Async load: a big log file read on the main thread freezes
        // the sheet presentation.
        loading = true
        Task.detached(priority: .userInitiated) {
            let text = HaveLog.readLog()
            await MainActor.run {
                logText = text
                loading = false
                // Viewing the logs acknowledges the crash marker.
                HaveLog.clearCrashMarker()
            }
        }
    }
}
