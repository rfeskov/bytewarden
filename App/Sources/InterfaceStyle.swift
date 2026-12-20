import AppKit
import Observation
import SwiftUI

/// Whether the app draws its own chrome (the gradient backdrop, glass and shadows, its slim scroller and its drawn
/// lists, the motion on rows) or shows the simple interface: macOS's own lists, scrollers and glass, with nothing
/// layered over them. The full chrome is the app's look; the simple one is for when redrawing it costs frames, on a
/// big vault or an older Mac.
///
/// Settings › General › Appearance switches between them at once, with every window open. `--simple-interface` and
/// `--full-interface` force one (UI tests, snapshots, comparing the two).
@MainActor @Observable
final class InterfaceStyle {
    static let shared = InterfaceStyle()

    /// The user's own choice in Settings (stored under `Pref.simpleInterface`).
    var simple: Bool {
        didSet { UserDefaults.standard.set(simple, forKey: Pref.simpleInterface) }
    }

    /// `--simple-interface` forces it on and `--full-interface` off.
    private let forcedOn = CommandLine.arguments.contains("--simple-interface")
    private let forcedOff = CommandLine.arguments.contains("--full-interface")

    /// Show the simple interface.
    var prefersSimple: Bool { !forcedOff && (forcedOn || simple) }

    private init() {
        simple = UserDefaults.standard.bool(forKey: Pref.simpleInterface)
    }
}

/// A shadow that belongs to the app's own chrome (a selected row, a card, a floating control). Part of the look, not
/// of what's shown, so the simple interface has none of it.
struct ChromeShadow: ViewModifier {
    var color: Color
    var radius: CGFloat
    var x: CGFloat = 0
    var y: CGFloat = 0

    func body(content: Content) -> some View {
        if InterfaceStyle.shared.prefersSimple { content } else { content.shadow(color: color, radius: radius, x: x, y: y) }
    }
}

extension View {
    func chromeShadow(color: Color, radius: CGFloat, x: CGFloat = 0, y: CGFloat = 0) -> some View {
        modifier(ChromeShadow(color: color, radius: radius, x: x, y: y))
    }
}
