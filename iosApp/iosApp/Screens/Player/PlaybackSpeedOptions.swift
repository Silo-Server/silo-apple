import Foundation

/// The playback speeds every player offers: the iOS settings sheet, the Mac
/// speed menu and its keyboard steps, and the Apple TV settings pane.
enum PlaybackSpeedOptions {
    static let all: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    /// The listed speed closest to `speed`, so a stored value between steps
    /// still checks a row.
    static func nearest(to speed: Double) -> Double {
        all.min { abs($0 - speed) < abs($1 - speed) } ?? 1.0
    }

    /// The speed one step slower (`offset` -1) or faster (+1) than `current`,
    /// held at the ends of the list.
    static func adjacent(to current: Double, offset: Int) -> Double {
        let index = all.firstIndex(of: nearest(to: current)) ?? 2
        return all[max(0, min(all.count - 1, index + offset))]
    }

    /// "1×", "1.25×", in the app's language.
    static func label(_ speed: Double) -> String {
        LocaleFormat.rate(speed)
    }
}
