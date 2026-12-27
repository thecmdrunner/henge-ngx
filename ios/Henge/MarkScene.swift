import SwiftUI

/// Rove's R, large, on black and electric blue. It fills up while Linux installs, and once Linux is on it grows past
/// the edges of the screen as a window onto the desktop. Drawn only while something changes.
struct MarkScene: View, Animatable {
    /// 0 is an empty R, 1 a solid one.
    var level: Double
    /// How blue the light at the top is.
    var glow: Double
    /// How solid the stem is.
    var cursor: Double
    /// 0 is closed, 1 shows all of what is behind the scene.
    var open: Double

    var animatableData: AnimatablePair<AnimatablePair<Double, Double>, Double> {
        get { AnimatablePair(AnimatablePair(level, glow), open) }
        set { level = newValue.first.first; glow = newValue.first.second; open = newValue.second }
    }

    var body: some View {
        Canvas { context, size in
            let whole = Path(CGRect(origin: .zero, size: size))
            context.fill(whole, with: .color(.black))
            var light = context
            light.opacity = min(max(glow, 0), 1)
            light.fill(whole, with: .linearGradient(
                Gradient(stops: [.init(color: Color(hex: 0x2446FF), location: 0),
                                 .init(color: Color(hex: 0x0A1257), location: 0.5),
                                 .init(color: .black, location: 0.86)]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))

            // Grow about the middle of the stem, so that the stem ends up covering the screen.
            let height = min(size.height * 0.36, size.width * 0.62)
            let rest = height / RoveMark.size.height
            let centre = CGPoint(x: size.width / 2, y: size.height * 0.36)
            let stem = CGPoint(x: RoveMark.stemBox.midX, y: RoveMark.stemBox.midY)
            let full = 2.4 * max(size.width / RoveMark.stemBox.width, size.height / RoveMark.stemBox.height)
            let scale = rest * pow(full / rest, min(max(open, 0), 1))
            let anchor = CGPoint(x: centre.x - (RoveMark.size.width / 2 - stem.x) * rest,
                                 y: centre.y - (RoveMark.size.height / 2 - stem.y) * rest)
            // The stem drifts to the middle of the screen as it grows.
            let place = CGPoint(x: anchor.x + (size.width / 2 - anchor.x) * open,
                                y: anchor.y + (size.height / 2 - anchor.y) * open)
            let move = CGAffineTransform(translationX: place.x, y: place.y).scaledBy(x: scale, y: scale)
                .translatedBy(x: -stem.x, y: -stem.y)
            let bar = RoveMark.stem.applying(move), body = RoveMark.body.applying(move)

            if open > 0 {
                context.blendMode = .clear
                context.fill(bar, with: .color(.black))
                context.fill(body, with: .color(.black))
                context.blendMode = .normal
            }
            // White at first, and then a window.
            let white = 1 - min(1, open / 0.45)
            guard white > 0 else { return }
            context.fill(bar, with: .color(.white.opacity(0.16 * white)))
            context.fill(body, with: .color(.white.opacity(0.16 * white)))
            context.clip(to: Path(CGRect(x: 0, y: centre.y + height / 2 - height * level - (open > 0 ? size.height : 0),
                                         width: size.width, height: size.height * 3)))
            context.fill(bar, with: .color(.white.opacity(cursor * white)))
            context.fill(body, with: .color(.white.opacity(white)))
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// The brand's R (brand/logo/mark-dark.svg): a heavy letter whose stem stands apart under the top bar, like a
/// terminal's cursor.
enum RoveMark {
    static let size = CGSize(width: 206, height: 240)

    static let stemBox = CGRect(x: 0, y: 68, width: 54, height: 172)
    static let stem = Path(stemBox)

    static let body = Path { p in
        p.move(to: .zero)
        p.addLine(to: CGPoint(x: 122, y: 0))
        p.addArc(center: CGPoint(x: 122, y: 79), radius: 79, startAngle: .degrees(-90), endAngle: .degrees(73.83), clockwise: false)
        p.addLine(to: CGPoint(x: 206, y: 240))
        p.addLine(to: CGPoint(x: 142, y: 240))
        p.addLine(to: CGPoint(x: 80, y: 156))
        p.addLine(to: CGPoint(x: 80, y: 104))
        p.addLine(to: CGPoint(x: 122, y: 104))
        p.addArc(center: CGPoint(x: 122, y: 79), radius: 25, startAngle: .degrees(90), endAngle: .degrees(-90), clockwise: true)
        p.addLine(to: CGPoint(x: 0, y: 54))
        p.closeSubpath()
    }
}
