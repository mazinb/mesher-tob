import SwiftUI
import UIKit

/// Monochrome, high-contrast palette in the spirit of Grok's app. Every colour
/// adapts: dark mode is a true-black canvas with off-white type; light mode flips
/// it to a white canvas with near-black type.
enum Theme {
    static let background = Color(light: 0xFFFFFF, dark: 0x000000)
    static let surface = Color(light: 0xF3F3F3, dark: 0x141414)
    static let surfaceRaised = Color(light: 0xE8E8E8, dark: 0x1F1F1F)
    static let stroke = Color(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.08, darkAlpha: 0.10)
    static let strokeStrong = Color(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.16, darkAlpha: 0.18)
    static let textPrimary = Color(light: 0x0A0A0A, dark: 0xF5F5F5)
    static let textSecondary = Color(light: 0x666666, dark: 0x9A9A9A)
    static let textTertiary = Color(light: 0x9E9E9E, dark: 0x5E5E5E)
    /// Text/icons drawn on a `textPrimary` fill (the send button, primary pills).
    static let onPrimary = Color(light: 0xFFFFFF, dark: 0x000000)
    static let userBubble = Color(light: 0xEDEDED, dark: 0x262626)
    static let codeBackground = Color(light: 0xF7F7F7, dark: 0x0E0E0E)
    static let danger = Color(light: 0xE5372E, dark: 0xFF5A52)
    static let success = Color(light: 0x1FAF60, dark: 0x3DDC84)
    static let warning = Color(light: 0xD68C14, dark: 0xF2B23A)

    static let drawerWidth: CGFloat = 300
    static let maxContentWidth: CGFloat = 760
}

/// The person's appearance choice (Settings → Appearance).
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

extension Color {
    /// A colour that resolves per light / dark appearance.
    init(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) {
        self.init(uiColor: UIColor { traits in
            let dk = traits.userInterfaceStyle == .dark
            let v = dk ? dark : light
            return UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                           blue: CGFloat(v & 0xFF) / 255, alpha: dk ? darkAlpha : lightAlpha)
        })
    }

    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: alpha)
    }
}

enum Haptics {
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func soft() { UIImpactFeedbackGenerator(style: .soft).impactOccurred() }
    static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    static func warning() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
}

/// The Hermes mark: a stylised winged-H drawn as vector paths so it stays
/// crisp at every size and needs no bundled image.
struct HermesMark: View {
    var size: CGFloat = 40
    var color: Color = Theme.textPrimary

    var body: some View {
        Canvas { ctx, sz in
            let w = sz.width, h = sz.height
            let lw = w * 0.085
            var p = Path()
            // Two uprights of the H
            p.move(to: CGPoint(x: w * 0.34, y: h * 0.22)); p.addLine(to: CGPoint(x: w * 0.34, y: h * 0.80))
            p.move(to: CGPoint(x: w * 0.66, y: h * 0.22)); p.addLine(to: CGPoint(x: w * 0.66, y: h * 0.80))
            // Crossbar
            p.move(to: CGPoint(x: w * 0.34, y: h * 0.50)); p.addLine(to: CGPoint(x: w * 0.66, y: h * 0.50))
            ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: lw, lineCap: .round))

            // Wings: three feathered strokes either side
            for side in [-1.0, 1.0] {
                for i in 0..<3 {
                    let y = h * (0.26 + Double(i) * 0.10)
                    let x0 = side < 0 ? w * 0.28 : w * 0.72
                    let len = w * (0.20 - Double(i) * 0.045)
                    var f = Path()
                    f.move(to: CGPoint(x: x0, y: y + h * 0.04))
                    f.addQuadCurve(to: CGPoint(x: x0 + side * len, y: y - h * 0.03),
                                   control: CGPoint(x: x0 + side * len * 0.45, y: y + h * 0.03))
                    ctx.stroke(f, with: .color(color.opacity(1 - Double(i) * 0.22)),
                               style: StrokeStyle(lineWidth: lw * 0.62, lineCap: .round))
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel("Hermes")
    }
}

/// Draw the shadow behind the surface only, keeping text and symbols sharp.
private struct FloatingSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    let raised: Bool
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.background {
            ZStack {
                if opaque {
                    shape.fill(Theme.surface)
                } else {
                    shape.fill(.thinMaterial)
                    shape.fill(LinearGradient(
                        colors: [Theme.background.opacity(0.62), Theme.background.opacity(0.25)],
                        startPoint: .top, endPoint: .bottom))
                }
                shape.strokeBorder(Theme.strokeStrong, lineWidth: 0.5)
                shape.inset(by: 0.75).stroke(
                    Color.white.opacity(scheme == .dark ? 0.08 : 0.8), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(raised ? 0.09 : 0), radius: 9, y: 3)
            .allowsHitTesting(false)
        }
    }
}

extension View {
    func floatingSurface<S: InsettableShape>(_ shape: S, raised: Bool = true) -> some View {
        modifier(FloatingSurface(shape: shape, raised: raised))
    }

    func workspaceBar() -> some View {
        toolbarBackground(.thinMaterial, for: .navigationBar)
    }
}
