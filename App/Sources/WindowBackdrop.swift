import AppKit
import SwiftUI

/// The wash behind the windows, as chosen in Settings › General › Appearance (`Pref.background`). Each one is made to
/// work in both light and dark mode: a base under everything, and soft glows over it.
enum Backdrop: String, CaseIterable, Identifiable {
    /// Pink top-left, peach top-right, mint bottom-right, lavender bottom-left. The app's own look.
    case pastel
    /// None at all: white in light, deep navy in dark.
    case plain
    /// Sky blue and indigo on a cool white.
    case sky
    /// Sage green and sand on a warm white.
    case sage

    var id: Self { self }

    var title: String {
        switch self {
        case .pastel: String(localized: "Pastel wash")
        case .plain: String(localized: "Plain")
        case .sky: String(localized: "Sky")
        case .sage: String(localized: "Sage")
        }
    }

    /// The one chosen; the pastel wash when nothing is saved.
    static var current: Backdrop { Backdrop(rawValue: UserDefaults.standard.string(forKey: Pref.background) ?? "") ?? .pastel }

    /// One glow: its colour, where it is centred, and how strong it is in light and in dark mode.
    struct Glow {
        var color: Color
        var at: UnitPoint
        var light: Double
        var dark: Double
        func strength(dark: Bool) -> Double { dark ? self.dark : light }
    }

    /// The backdrop's own base, under the glows.
    func base(dark: Bool) -> Color {
        switch self {
        case .pastel: dark ? Color(red: 0.07, green: 0.08, blue: 0.13) : Color(red: 0.95, green: 0.95, blue: 0.98)
        case .plain: dark ? Color(red: 0.07, green: 0.08, blue: 0.13) : .white
        case .sky: dark ? Color(red: 0.07, green: 0.08, blue: 0.13) : Color(red: 0.94, green: 0.96, blue: 0.99)
        case .sage: dark ? Color(red: 0.07, green: 0.08, blue: 0.13) : Color(red: 0.95, green: 0.965, blue: 0.94)
        }
    }

    /// The base other windows and pages sit on (panels, login, sheets): a shade less washed than the backdrop's.
    func windowBase(dark: Bool) -> NSColor {
        let light: (CGFloat, CGFloat, CGFloat)
        let navy: (CGFloat, CGFloat, CGFloat) = (0.105, 0.108, 0.125)
        switch self {
        case .pastel: light = (0.945, 0.947, 0.965)
        case .plain: light = (1, 1, 1)
        case .sky: light = (0.94, 0.955, 0.985)
        case .sage: light = (0.95, 0.96, 0.935)
        }
        let rgb = dark ? navy : light
        return NSColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
    }

    var glows: [Glow] {
        switch self {
        case .pastel:
            [Glow(color: Color(red: 0.97, green: 0.72, blue: 0.79), at: UnitPoint(x: 0.08, y: 0.10), light: 0.38, dark: 0.10),
             Glow(color: Color(red: 1.00, green: 0.84, blue: 0.60), at: UnitPoint(x: 0.92, y: 0.04), light: 0.32, dark: 0.06),
             Glow(color: Color(red: 0.56, green: 0.84, blue: 0.78), at: UnitPoint(x: 0.74, y: 0.98), light: 0.34, dark: 0.10),
             Glow(color: Color(red: 0.73, green: 0.65, blue: 0.95), at: UnitPoint(x: 0.22, y: 0.92), light: 0.34, dark: 0.14),
             Glow(color: Color(red: 0.80, green: 0.89, blue: 0.96), at: UnitPoint(x: 0.55, y: 0.40), light: 0.45, dark: 0.06)]
        case .plain:
            []
        case .sky:
            [Glow(color: Color(red: 0.60, green: 0.79, blue: 1.00), at: UnitPoint(x: 0.08, y: 0.10), light: 0.30, dark: 0.10),
             Glow(color: Color(red: 0.77, green: 0.78, blue: 0.98), at: UnitPoint(x: 0.92, y: 0.06), light: 0.22, dark: 0.08),
             Glow(color: Color(red: 0.68, green: 0.92, blue: 1.00), at: UnitPoint(x: 0.76, y: 0.98), light: 0.26, dark: 0.08)]
        case .sage:
            [Glow(color: Color(red: 0.72, green: 0.88, blue: 0.70), at: UnitPoint(x: 0.08, y: 0.10), light: 0.30, dark: 0.09),
             Glow(color: Color(red: 0.98, green: 0.91, blue: 0.76), at: UnitPoint(x: 0.92, y: 0.06), light: 0.26, dark: 0.07),
             Glow(color: Color(red: 0.74, green: 0.92, blue: 0.88), at: UnitPoint(x: 0.74, y: 0.98), light: 0.22, dark: 0.08)]
        }
    }
}

/// The window's backdrop: the chosen `Backdrop`'s base and soft glows under translucent panels. Dark mode keeps the
/// glows, faint, on deep navy.
struct WindowBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    @AppStorage(Pref.background) private var saved = Backdrop.pastel.rawValue
    @Environment(\.reduceTransparency) private var reduceTransparency

    var body: some View {
        let dark = scheme == .dark
        let backdrop = Backdrop(rawValue: saved) ?? .pastel
        Group {
            if reduceTransparency {
                dark ? Color(red: 0.10, green: 0.105, blue: 0.125) : Color(red: 0.955, green: 0.957, blue: 0.972)
            } else {
                ZStack {
                    backdrop.base(dark: dark)
                    ForEach(Array(backdrop.glows.enumerated()), id: \.offset) { _, glow in
                        self.glow(glow, dark: dark)
                    }
                }
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    private func glow(_ glow: Backdrop.Glow, dark: Bool) -> some View {
        GeometryReader { geo in
            let radius = max(geo.size.width, geo.size.height) * 0.55
            RadialGradient(colors: [glow.color.opacity(glow.strength(dark: dark)), glow.color.opacity(0)],
                           center: glow.at, startRadius: 0, endRadius: radius)
        }
    }
}
