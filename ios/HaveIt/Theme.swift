import SwiftUI

enum AppColor: String, CaseIterable, Identifiable {
    case green, blue, orange, pink
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    var color: Color {
        switch self {
        case .green: return Color(red: 0xA3 / 255, green: 0xE6 / 255, blue: 0x35 / 255)
        case .blue: return Color(red: 0.22, green: 0.74, blue: 0.97)
        case .orange: return Color(red: 0.98, green: 0.57, blue: 0.24)
        case .pink: return Color(red: 0.96, green: 0.45, blue: 0.71)
        }
    }
}

enum Appearance: String, CaseIterable, Identifiable {
    case liquidGlass, dark, light
    var id: String { rawValue }
    var label: String {
        switch self {
        case .liquidGlass: return "Liquid Glass"
        case .dark: return "Dark"
        case .light: return "Light"
        }
    }
    var colorScheme: ColorScheme { self == .light ? .light : .dark }
    var glassEnabled: Bool { self == .liquidGlass }
}

private struct AccentKey: EnvironmentKey {
    static let defaultValue: Color = AppColor.green.color
}
private struct AppearanceKey: EnvironmentKey {
    static let defaultValue: Appearance = .liquidGlass
}
extension EnvironmentValues {
    var haveAccent: Color {
        get { self[AccentKey.self] }
        set { self[AccentKey.self] = newValue }
    }
    var haveAppearance: Appearance {
        get { self[AppearanceKey.self] }
        set { self[AppearanceKey.self] = newValue }
    }
}

/// Real Liquid Glass on iOS 26+, frosted/solid fallback below. Used only
/// on header cards, hero and tab bar — never per-row (scroll lag).
private struct GlassModifier<S: Shape>: ViewModifier {
    let shape: S
    var tint: Color? = nil
    @Environment(\.haveAppearance) private var appearance

    @ViewBuilder
    func body(content: Content) -> some View {
        if appearance.glassEnabled {
            if #available(iOS 26.0, *) {
                content
                    .glassEffect(tint.map { Glass.regular.tint($0) } ?? .regular,
                                 in: shape)
                    .overlay {
                        shape.stroke(
                            LinearGradient(
                                colors: [.white.opacity(0.5), .white.opacity(0.08),
                                         .white.opacity(0.25)],
                                startPoint: .topLeading, endPoint: .bottomTrailing),
                            lineWidth: 1)
                        .allowsHitTesting(false)
                    }
                    .shadow(color: .black.opacity(0.28), radius: 18, x: 0, y: 8)
            } else {
                content
                    .background(.ultraThinMaterial, in: shape)
                    .overlay {
                        shape.stroke(Color.primary.opacity(0.14), lineWidth: 1)
                            .allowsHitTesting(false)
                    }
            }
        } else {
            content
                .background(Color(.secondarySystemBackground), in: shape)
                .overlay {
                    shape.stroke(Color.primary.opacity(0.08), lineWidth: 1)
                        .allowsHitTesting(false)
                }
        }
    }
}

/// Cheap solid/translucent card for rows and grid cells (no blur pass).
private struct CardModifier<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.haveAppearance) private var appearance

    func body(content: Content) -> some View {
        content
            .background(fill, in: shape)
            .overlay {
                shape.stroke(
                    LinearGradient(
                        colors: [.white.opacity(appearance.glassEnabled ? 0.4 : 0.14),
                                 .white.opacity(0.05),
                                 .white.opacity(appearance.glassEnabled ? 0.16 : 0.06)],
                        startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 1)
                .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(appearance.glassEnabled ? 0.2 : 0.08),
                    radius: 10, x: 0, y: 5)
    }

    private var fill: AnyShapeStyle {
        if appearance.glassEnabled {
            return AnyShapeStyle(LinearGradient(
                colors: [Color.white.opacity(0.13), Color.white.opacity(0.05)],
                startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        return AnyShapeStyle(Color(.secondarySystemBackground).opacity(0.75))
    }
}

extension View {
    func haveGlass(cornerRadius: CGFloat = 26, tint: Color? = nil) -> some View {
        modifier(GlassModifier(
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            tint: tint))
    }
    func haveCard(cornerRadius: CGFloat = 19) -> some View {
        modifier(CardModifier(
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)))
    }
}

/// Coloured glow backdrop for the glass to refract.
struct Backdrop: View {
    @Environment(\.haveAccent) private var accent
    @Environment(\.haveAppearance) private var appearance
    var body: some View {
        ZStack {
            Color(.systemBackground)
            if appearance.glassEnabled {
                Circle()
                    .fill(accent.opacity(0.32))
                    .frame(width: 340, height: 340)
                    .blur(radius: 90)
                    .offset(x: 150, y: -320)
                Circle()
                    .fill(accent.opacity(0.2))
                    .frame(width: 280, height: 280)
                    .blur(radius: 90)
                    .offset(x: -160, y: 340)
            }
        }
        .ignoresSafeArea()
    }
}

struct LogoMark: View {
    var size: CGFloat = 42
    var body: some View {
        Image("Logo")
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
    }
}

struct HeaderView: View {
    @Environment(\.haveAccent) private var accent
    var body: some View {
        HStack(spacing: 10) {
            LogoMark()
            VStack(alignment: .leading, spacing: 1) {
                (Text("Have").foregroundStyle(.primary)
                    + Text("It").foregroundStyle(accent))
                    .font(.system(size: 25, weight: .black))
                Text("EXTRACT EVERYTHING")
                    .font(.system(size: 10, weight: .bold))
                    .tracking(1.4)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 4)
    }
}

func byteString(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

/// True when a fileImporter failure is just the user cancelling the
/// picker (CocoaError.userCancelled / NSUserCancelledError 3072).
/// Cancelling is not an error and must never surface an alert.
func isPickerCancel(_ error: Error) -> Bool {
    if let cocoa = error as? CocoaError, cocoa.code == .userCancelled {
        return true
    }
    let nsError = error as NSError
    return nsError.domain == NSCocoaErrorDomain && nsError.code == 3072
}

/// Present a chained sheet/alert after the current dismissal finishes.
/// Presenting in the same tick as a dismiss silently drops the new
/// presentation, so chained presentations wait 0.45s.
func haveDelayed(_ action: @escaping () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: action)
}

/// True for HaveIt's own imported copy in Inbox. Only that copy may be
/// consumed/deleted (Storage Saver, delete-after-extract); archives
/// opened from Library or elsewhere must be imported first.
func haveIsInInbox(_ url: URL) -> Bool {
    url.standardizedFileURL.path.hasPrefix(
        AppDirs.inbox.standardizedFileURL.path + "/")
}
