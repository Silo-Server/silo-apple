import Foundation

/// The playback speeds every player offers: the iOS settings sheet, the Mac
/// speed menu and its keyboard steps, and the Apple TV settings pane.
enum PlaybackSpeedOptions {
    private static let presets: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    /// Settings also restores rates between presets. Show the actual value
    /// and keep the keyboard steps on either side of it.
    static func choices(current: Double, maximum: Double) -> [Double] {
        var options = presets.filter { $0 <= maximum }
        let rate = min(current, maximum)
        if !options.contains(rate) {
            options.insert(rate, at: options.firstIndex { $0 > rate } ?? options.endIndex)
        }
        return options
    }

    /// "1×", "1.25×", in the app's language.
    static func label(_ speed: Double) -> String {
        LocaleFormat.rate(speed)
    }
}
