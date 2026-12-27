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
                        LibraryView()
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
            if HaveLog.crashPending { showingCrashAlert = true }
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
    @State private var errorMessage: String?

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
                        Text("Pick archive")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(accent, in: RoundedRectangle(
                                cornerRadius: 18, style: .continuous))
                            .foregroundStyle(.black)
                    }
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
                    Text("RECENT")
                        .font(.caption.weight(.heavy)).tracking(1.2)
                        .foregroundStyle(.secondary)
                    Spacer()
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
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                // Copy off the main thread (big archive inline = freeze/watchdog).
                Task.detached(priority: .userInitiated) {
                    do {
                        let imported = try AppDirs.importToInbox(url)
                        await MainActor.run { openedArchive = imported }
                    } catch {
                        await MainActor.run {
                            errorMessage = error.localizedDescription
                        }
                    }
                }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .sheet(isPresented: $showingPack) {
            NavigationStack { PackView() }
        }
        .alert("HaveIt", isPresented: .constant(errorMessage != nil)) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }
}

// MARK: - Library

struct LibraryView: View {
    @State private var items: [URL] = []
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
                        LibraryRow(url: url, onDelete: reload)
                    }
                }
                .padding(.bottom, 8)
            }
        }
        .onAppear(perform: reload)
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
    @Environment(\.haveAccent) private var accent
    @State private var showingContents = false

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
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if isDirectory {
                Button {
                    showingContents = true
                } label: {
                    Image(systemName: "chevron.right")
                }
                .accessibilityLabel("Open folder")
            }
            ShareLink(item: url) {
                Image(systemName: "square.and.arrow.up")
            }
            .accessibilityLabel("Share")
            Button(role: .destructive) {
                try? FileManager.default.removeItem(at: url)
                onDelete()
            } label: {
                Image(systemName: "trash")
            }
            .accessibilityLabel("Delete")
        }
        .padding(13)
        .haveCard()
        .sheet(isPresented: $showingContents) {
            NavigationStack {
                FolderContentsView(folder: url)
            }
        }
    }
}

struct FolderContentsView: View {
    let folder: URL
    @Environment(\.dismiss) private var dismiss
    @State private var items: [URL] = []

    var body: some View {
        List(items, id: \.path) { url in
            HStack {
                Image(systemName: ((try? url.resourceValues(
                    forKeys: [.isDirectoryKey]).isDirectory) ?? false)
                    ? "folder.fill" : "doc.fill")
                VStack(alignment: .leading) {
                    Text(url.lastPathComponent).lineLimit(1)
                    Text(byteString(ArchiveEngine.fileSize(url)))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up")
                }
            }
        }
        .navigationTitle(folder.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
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
        ("ZIP", "password too", true), ("7Z", "encrypted", true),
        ("RAR", "RAR5", true), ("TAR", "gz · xz", true),
        ("ISO", "disc images", true), ("XZ", "lzma2", true),
        ("IPA", "apps", true), ("APK", "android", true),
        ("EPUB", "books", true), ("DOCX", "zip in disguise", true),
        ("CAB", "windows", false), ("ZST", "zstandard", false),
        ("BZ2", "bzip2", false), ("DMG", "mac disks", false),
        ("MSI", "installers", false), ("DEB", "packages", false),
    ]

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

                sectionTitle("EXTRACTABLE FILES")
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()),
                                    GridItem(.flexible())], spacing: 9) {
                    ForEach(formats, id: \.0) { format in
                        VStack(spacing: 3) {
                            Text(format.0)
                                .font(.subheadline.weight(.black))
                                .foregroundStyle(format.2 ? Color.primary : Color.secondary)
                            Text(format.2 ? format.1 : "not in v0.2")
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
                        Text("L")
                            .font(.headline.weight(.black))
                            .frame(width: 46, height: 46)
                            .background(accent, in: RoundedRectangle(
                                cornerRadius: 13, style: .continuous))
                            .foregroundStyle(.black)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Lazurass").font(.subheadline.weight(.semibold))
                            Text("github.com/Lazurass")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                    .padding(13)
                    .haveCard()
                }
                .buttonStyle(.plain)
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
                settingRow("Version", "HaveIt v0.2") { EmptyView() }
            }
            .padding(.bottom, 8)
        }
        .onAppear {
            if showLogsFlag {
                showLogsFlag = false
                showingLogs = true
            }
        }
        .sheet(isPresented: $showingLogs) {
            NavigationStack { LogsView() }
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
    @State private var confirmClear = false

    var body: some View {
        ScrollView {
            Text(logText.isEmpty ? "No log yet." : logText)
                .font(.system(.caption, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .textSelection(.enabled)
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
        // Viewing the logs acknowledges the crash marker.
        logText = HaveLog.readLog()
        HaveLog.clearCrashMarker()
    }
}
