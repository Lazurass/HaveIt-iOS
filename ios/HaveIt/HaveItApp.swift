import SwiftUI

@main
struct HaveItApp: App {
    init() { HaveLog.install() }

    @AppStorage("haveitAppColor") private var appColorRaw = AppColor.green.rawValue
    @AppStorage("haveitAppearance") private var appearanceRaw = Appearance.liquidGlass.rawValue
    @StateObject private var recents = RecentStore()
    @State private var incomingArchive: URL?
    @State private var openError: String?

    var body: some Scene {
        WindowGroup {
            ContentView(incomingArchive: $incomingArchive)
                .environmentObject(recents)
                .environment(\.haveAccent,
                             (AppColor(rawValue: appColorRaw) ?? .green).color)
                .environment(\.haveAppearance,
                             Appearance(rawValue: appearanceRaw) ?? .liquidGlass)
                .preferredColorScheme(
                    (Appearance(rawValue: appearanceRaw) ?? .liquidGlass).colorScheme)
                .onOpenURL { url in
                    // Copy off the main thread: a big archive copied inline
                    // freezes the UI and trips the watchdog (looks like a crash).
                    Task.detached(priority: .userInitiated) {
                        do {
                            let imported = try AppDirs.preparePickedArchive(url)
                            await MainActor.run { incomingArchive = imported }
                        } catch {
                            HaveLog.log("open-in import FAILED \(url.lastPathComponent): \(error.localizedDescription)")
                            await MainActor.run {
                                openError = "Couldn't open \(url.lastPathComponent): \(error.localizedDescription)"
                            }
                        }
                    }
                }
                .alert("HaveIt", isPresented: .constant(openError != nil)) {
                    Button("OK") { openError = nil }
                } message: {
                    Text(openError ?? "")
                }
        }
    }
}
