import SwiftUI
import UIKit

/// Rove's look, from the brand's tokens (github.com/thecmdrunner/rove, brand/tokens.json). The app is always dark.
enum Theme {
    static let base = Color(hex: 0x0B1214)
    static let surface = Color(hex: 0x141E21)
    static let raised = Color(hex: 0x1E2B2F)
    static let text = Color(hex: 0xF3F8F7)
    static let muted = Color(hex: 0xA3B5B7)
    /// What is selected, focused or switched on. The main button is solid `text` instead.
    static let accent = Color(hex: 0x2FD0C0)
    static let danger = Color(hex: 0xFF7F87)

    /// Schibsted Grotesk, growing with the reader's text size.
    static func font(_ size: CGFloat, _ weight: CGFloat = 400, relativeTo style: UIFont.TextStyle = .body) -> Font {
        Font(UIFontMetrics(forTextStyle: style).scaledFont(for: variable("Schibsted Grotesk", size, weight)))
    }

    static func mono(_ size: CGFloat, _ weight: CGFloat = 400) -> Font { Font(variable("Geist Mono", size, weight)) }

    private static func variable(_ family: String, _ size: CGFloat, _ weight: CGFloat) -> UIFont {
        let wght = 0x77676874 // the font's weight axis
        let axis = UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String)
        return UIFont(descriptor: UIFontDescriptor(fontAttributes: [.family: family, axis: [wght: weight]]), size: size)
    }

    /// The brand's curve: quick to answer, soft to land.
    static func ease(_ seconds: Double) -> Animation { .timingCurve(0.2, 0.8, 0.2, 1, duration: seconds) }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// The one action a screen is for: a solid pill.
struct PillButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.font(20, 650, relativeTo: .title3))
            .foregroundStyle(enabled ? Theme.base : Theme.muted)
            .padding(.horizontal, 44)
            .frame(minWidth: 240, minHeight: 64)
            .background(enabled ? Theme.text : Theme.raised, in: Capsule())
            .contentShape(Capsule())
            .hoverEffect(.lift)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(Theme.ease(0.1), value: configuration.isPressed)
    }
}

/// Anything else a screen offers: words, with room for a finger.
struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Theme.font(17, 550))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 20)
            .frame(minHeight: 44)
            .contentShape(Capsule())
            .hoverEffect(.highlight)
            .opacity(configuration.isPressed ? 0.55 : 1)
            .animation(Theme.ease(0.1), value: configuration.isPressed)
    }
}

/// A card that is also a button.
struct CardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(Theme.ease(0.1), value: configuration.isPressed)
    }
}

extension View {
    func card(raised: Bool = false) -> some View {
        background(raised ? Theme.raised : Theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    /// Liquid Glass where iOS has it, for controls floating over a picture.
    @ViewBuilder func glass<S: Shape>(in shape: S) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            glassEffect(.regular.interactive(), in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
        }
        #else
        background(.ultraThinMaterial, in: shape)
        #endif
    }
}

/// Keeps the app's window dark, sheets and alerts included. Linux follows the iPad's own setting, not this one.
struct DarkWindow: UIViewRepresentable {
    final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            window?.overrideUserInterfaceStyle = .dark
        }
    }

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) {}
}

enum ByteText {
    static func string(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useGB, .useMB]
        return formatter.string(fromByteCount: bytes)
    }

    static func string(_ bytes: UInt64) -> String { string(Int64(clamping: bytes)) }
}
