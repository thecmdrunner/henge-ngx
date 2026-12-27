import SwiftUI

/// Rove's mark at full size: a sun behind the sea. How high the sun stands says how far Linux has come, and when Linux
/// is up the sun opens like a door onto its desktop. Drawn only while something changes.
struct WaveScene: View, Animatable {
    /// 0 is under the water, 0.5 on the horizon, 1 high in the sky.
    var sun: Double
    /// 0 is closed, 1 shows all of what is behind the scene.
    var open: Double
    /// Moves the sea along, in radians.
    var drift: Double = 0

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(sun, open) }
        set { sun = newValue.first; open = newValue.second }
    }

    static let horizon = 0.5

    static func radius(in size: CGSize) -> CGFloat { min(size.width, size.height) * 0.15 }

    /// How far the sun travels from 0 to 1.
    static func travel(in size: CGSize) -> CGFloat { size.height * horizon * 0.62 + radius(in: size) * 1.6 }

    static func sunCentre(_ sun: Double, in size: CGSize) -> CGPoint {
        let under = size.height * horizon + radius(in: size) * 1.6
        return CGPoint(x: size.width / 2, y: under - travel(in: size) * sun)
    }

    var body: some View {
        Canvas { context, size in
            let day = min(max(sun, 0), 1)
            let whole = CGRect(origin: .zero, size: size)
            let centre = Self.sunCentre(sun, in: size)
            let reach = hypot(size.width, size.height)
            let door = max(0, open) * reach * 0.75
            let radius = Self.radius(in: size) + door * 1.12

            context.fill(Path(whole), with: .linearGradient(
                Gradient(colors: [Self.mix(Self.night, Self.deep, day), Self.mix(Self.abyss, Self.tide, day)]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height * Self.horizon * 1.1)))
            for ring in [2.5, 1.7] {
                context.fill(Self.circle(centre, Self.radius(in: size) * ring), with: .color(Self.halo.opacity(0.05 + 0.05 * day)))
            }
            context.fill(Self.circle(centre, Self.radius(in: size)), with: .color(Self.sunColour))

            for (index, wave) in Self.waves.enumerated() {
                context.fill(Self.sea(wave, in: size, drift: drift + day * 1.4, index: index), with: .color(wave.colour))
            }
            guard door > 0 else { return }
            context.fill(Self.circle(centre, radius), with: .color(Self.sunColour))
            context.blendMode = .clear
            context.fill(Self.circle(centre, door), with: .color(.black))
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    // MARK: The sea

    private struct Wave {
        let colour: Color
        /// Where it lies, from the horizon (0) down to the bottom (1).
        let depth: Double
        let height: Double
        let lengths: Double
        let phase: Double
        let speed: Double
    }

    private static let waves = [
        Wave(colour: Color(hex: 0xA5F0DF), depth: 0.00, height: 0.030, lengths: 1.25, phase: 0.4, speed: 0.6),
        Wave(colour: Color(hex: 0x2FD0C0), depth: 0.055, height: 0.034, lengths: 1.05, phase: 2.0, speed: -0.8),
        Wave(colour: Color(hex: 0x0A7F80), depth: 0.13, height: 0.038, lengths: 0.90, phase: 3.9, speed: 1.0),
        Wave(colour: Color(hex: 0x0B4A50), depth: 0.22, height: 0.040, lengths: 0.78, phase: 5.3, speed: -1.2),
        Wave(colour: Color(hex: 0x0D2A2F), depth: 0.32, height: 0.040, lengths: 0.66, phase: 0.9, speed: 1.4),
    ]

    private static func sea(_ wave: Wave, in size: CGSize, drift: Double, index: Int) -> Path {
        let rest = size.height * (horizon + (1 - horizon) * wave.depth)
        let height = size.height * wave.height
        let turn = 2 * Double.pi * wave.lengths / size.width
        return Path { path in
            path.move(to: CGPoint(x: 0, y: size.height))
            for x in stride(from: 0, through: size.width + 6, by: 6) {
                let angle = x * turn + wave.phase + drift * wave.speed
                // A second, shorter wave leans the crests over, like the tilde in the mark.
                path.addLine(to: CGPoint(x: x, y: rest - height * (sin(angle) + 0.28 * sin(2 * angle + 0.9))))
            }
            path.addLine(to: CGPoint(x: size.width + 6, y: size.height))
            path.closeSubpath()
        }
    }

    private static func circle(_ centre: CGPoint, _ radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2))
    }

    // MARK: The sky

    private typealias RGB = (Double, Double, Double)
    private static let sunColour = Color(hex: 0xFF6A3D), halo = Color(hex: 0xA5F0DF)
    private static let night: RGB = (0x0B, 0x12, 0x14), abyss: RGB = (0x0D, 0x2A, 0x2F)
    private static let deep: RGB = (0x0B, 0x4A, 0x50), tide: RGB = (0x0A, 0x7F, 0x80)

    private static func mix(_ a: RGB, _ b: RGB, _ t: Double) -> Color {
        Color(red: (a.0 + (b.0 - a.0) * t) / 255, green: (a.1 + (b.1 - a.1) * t) / 255, blue: (a.2 + (b.2 - a.2) * t) / 255)
    }
}

/// The brand's tilde and sun.
struct RoveMark: View {
    var body: some View {
        Canvas { context, size in
            // logo/mark-dark.svg, whose drawing is 456 wide and 361 high.
            let scale = min(size.width / 456, size.height / 361)
            context.scaleBy(x: scale, y: scale)
            context.fill(Self.wave, with: .color(Theme.text))
            context.fill(Path(ellipseIn: CGRect(x: 250, y: 0, width: 132, height: 132)), with: .color(Color(hex: 0xFF6A3D)))
        }
        .aspectRatio(456 / 361, contentMode: .fit)
        .accessibilityHidden(true)
    }

    private static let wave = Path { p in
        p.move(to: CGPoint(x: 0, y: 221))
        p.addArc(center: CGPoint(x: 140, y: 221), radius: 140, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        p.addArc(center: CGPoint(x: 316, y: 221), radius: 36, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: true)
        p.addLine(to: CGPoint(x: 352, y: 185))
        p.addArc(center: CGPoint(x: 404, y: 185), radius: 52, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: 456, y: 221))
        p.addArc(center: CGPoint(x: 316, y: 221), radius: 140, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
        p.addArc(center: CGPoint(x: 140, y: 221), radius: 36, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: true)
        p.addLine(to: CGPoint(x: 104, y: 257))
        p.addArc(center: CGPoint(x: 52, y: 257), radius: 52, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
        p.closeSubpath()
    }
}
