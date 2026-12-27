import CoreGraphics
import Foundation

/// How a scheduled channel's logo shows over its picture. The app draws it,
/// so it never changes how a file is delivered. The rules are the server's
/// `docs/tv-api.md`, "On-screen logo".
struct LiveTVOnScreenLogo: Decodable, Hashable, Sendable {
    /// A corner as seen, the same in a right-to-left language.
    enum Corner: String, Decodable, Sendable {
        case topLeft = "top_left", topRight = "top_right"
        case bottomLeft = "bottom_left", bottomRight = "bottom_right"

        var isTop: Bool { self == .topLeft || self == .topRight }
        var isLeft: Bool { self == .topLeft || self == .bottomLeft }
    }

    /// What the corner is of: the video inside the player's bars, or the
    /// whole player.
    enum Anchor: String, Decodable, Sendable { case picture, screen }

    enum Style: String, Decodable, Sendable { case color, white }

    var enabled: Bool
    var corner: Corner
    var anchor: Anchor
    var style: Style
    /// This and both margins are percentages of the anchor's width.
    var widthPercent: Double
    var marginXPercent: Double
    var marginYPercent: Double
    var opacityPercent: Double
    /// Seconds of the program. 0 keeps the logo up.
    var everySeconds: Double
    var showSeconds: Double
    var avoidCredits: Bool
    var showOnTune: Bool

    /// Whether the regular showings have the logo up at `position`, in seconds
    /// of the file. The position alone decides, so every viewer sees the logo
    /// over the same pictures.
    ///
    /// Each period has one showing, due at its start. One due inside a `quiet`
    /// range comes up when that ends, unless its period is over by then.
    /// `quiet` is in order of start.
    func isUp(at position: Double, quiet: [TimeRange] = []) -> Bool {
        guard enabled, position.isFinite, position >= 0, !Self.isQuiet(position, in: quiet) else { return false }
        guard everySeconds > 0 else { return true }
        var start = (position / everySeconds).rounded(.down) * everySeconds
        for range in quiet where range.start <= start && start < range.end { start = range.end }
        return position >= start && position < start + showSeconds
    }

    static func isQuiet(_ position: Double, in quiet: [TimeRange]) -> Bool {
        quiet.contains { $0.start <= position && position < $0.end }
    }

    /// The square the logo is fitted into, against its corner. Nil while a
    /// logo placed in the picture has no picture to be placed in.
    ///
    /// `pictureAspect` is the video's width over its height. `fillsPlayer`
    /// says the video covers the whole player, cropped or stretched.
    func box(in player: CGSize, pictureAspect: CGFloat?, fillsPlayer: Bool) -> CGRect? {
        var area = CGRect(origin: .zero, size: player)
        guard area.width > 0, area.height > 0 else { return nil }
        if anchor == .picture, !fillsPlayer {
            guard let pictureAspect, pictureAspect.isFinite, pictureAspect > 0 else { return nil }
            let width = min(player.width, player.height * pictureAspect)
            let height = width / pictureAspect
            area = CGRect(x: (player.width - width) / 2, y: (player.height - height) / 2, width: width, height: height)
        }
        let percent = area.width / 100
        let side = widthPercent * percent
        let marginX = marginXPercent * percent, marginY = marginYPercent * percent
        return CGRect(
            x: corner.isLeft ? area.minX + marginX : area.maxX - marginX - side,
            y: corner.isTop ? area.minY + marginY : area.maxY - marginY - side,
            width: side, height: side
        )
    }

    /// One percent of the anchor's width, from the box of this logo.
    func percent(of box: CGRect) -> CGFloat { widthPercent > 0 ? box.width / widthPercent : 0 }

    /// How often the logo moves a little, to spare the screen.
    static let shiftSeconds: TimeInterval = 180
    private static let shifts: [CGVector] = [
        (0, 0), (1, 0), (1, 1), (0, 1), (-1, 1), (-1, 0), (-1, -1), (0, -1), (1, -1),
    ].map { CGVector(dx: $0.0, dy: $0.1) }

    /// The step from its place, -1 to 1 each way. By the device's clock: the
    /// position in the file starts over with each program, so on a channel of
    /// short clips the logo would never move.
    static func shift(at date: Date) -> CGVector {
        shifts[Int(max(0, date.timeIntervalSince1970) / shiftSeconds) % shifts.count]
    }
}

extension LiveTVChannel {
    /// The logo to draw over the channel's picture and its image, or nil for
    /// none. `isOn` is the viewer's own setting: some screens keep a trace of
    /// a picture that stays.
    func logoOverPicture(isOn: Bool) -> (logo: LiveTVOnScreenLogo, url: String)? {
        guard isOn, !isLive, let onScreenLogo, onScreenLogo.enabled,
              let onScreenLogoUrl, !onScreenLogoUrl.isEmpty else { return nil }
        return (onScreenLogo, onScreenLogoUrl)
    }
}
