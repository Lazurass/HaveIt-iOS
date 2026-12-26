import SwiftUI

@main
struct HaveItApp: App {
    @AppStorage("haveitAppColor") private var appColorRaw = AppColor.green.rawValue
    @AppStorage("haveitAppearance") private var appearanceRaw = Appearance.liquidGlass.rawValue
    @StateObject private var recents = RecentStore()
    @State private var incomingArchive: URL?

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
                    if let imported = try? AppDirs.importToInbox(url) {
                        incomingArchive = imported
                    }
                }
        }
    }
}
