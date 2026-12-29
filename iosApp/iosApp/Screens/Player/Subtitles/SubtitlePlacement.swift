import SwiftUI

/// Where this device's viewer moved subtitles to: `player.subtitle_place`.
/// The coordinates are measured in ``SubtitlePane/frame``.
struct SubtitlePlace: Equatable {
    static let xRange = -20...20
    static let yRange = 0...100

    /// Shift of the text's centre in percent of the frame's width, positive to
    /// the right in every language.
    var x: Int { didSet { x = Self.clampedX(x) } }
    /// Height of the text, 0 (lowest) to 100 (highest). Nil leaves the height
    /// to the preset.
    var y: Int? { didSet { y = y.map(Self.clampedY) } }

    init(x: Int = 0, y: Int? = nil) {
        self.x = Self.clampedX(x)
        self.y = y.map(Self.clampedY)
    }

    /// Anything that is not a place, `null` included, means not moved.
    init(json: SettingJSONValue) {
        let members = json.objectValue
        self.init(x: members?["positionX"]?.intValue ?? 0, y: members?["positionY"]?.intValue)
    }

    init(jsonString: String?) {
        let json = jsonString.flatMap { try? JSONDecoder().decode(SettingJSONValue.self, from: Data($0.utf8)) }
        self.init(json: json ?? .null)
    }

    /// The stored form, which leaves a shift of 0 out. `null` when not moved;
    /// that is never stored, the row is deleted instead.
    var json: SettingJSONValue {
        guard isMoved else { return .null }
        var members: [String: SettingJSONValue] = [:]
        if x != 0 { members["positionX"] = .int(x) }
        if let y { members["positionY"] = .int(y) }
        return .object(members)
    }

    var jsonString: String {
        (try? JSONEncoder().encode(json)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }

    var isMoved: Bool { y != nil || x != 0 }

    static func clampedX(_ value: Int) -> Int { min(max(value, xRange.lowerBound), xRange.upperBound) }
    static func clampedY(_ value: Int) -> Int { min(max(value, yRange.lowerBound), yRange.upperBound) }
}

/// Where subtitles are drawn: the preset, and this device's place over it.
struct SubtitlePlacement: Equatable {
    let preset: SubtitlePositionPreset
    var place = SubtitlePlace()

    var y: Int? { place.y }
    var shift: Int { place.x }
    var isMoved: Bool { place.isMoved }

    /// The stored height, or about where a preset puts one line of text when
    /// the picture fills the player. ``SubtitleStackMeasurement`` knows better.
    var height: Int {
        if let y { return y }
        switch preset {
        case .bottom: return 9
        case .lowerThird: return 29
        case .top: return 91
        }
    }

    /// Whether the text is in the upper half of the player.
    var isHigh: Bool { height >= 50 }

    /// A shift on its own, where the row already names the axis.
    static func shiftLabel(_ value: Int) -> String {
        (value > 0 ? "+" : "") + LocaleFormat.integer(value)
    }

    var label: LocalizedStringResource {
        guard let y else {
            if shift < 0 { return .playerSubtitlesMoveValueOnlyLeft(-shift) }
            if shift > 0 { return .playerSubtitlesMoveValueOnlyRight(shift) }
            return preset.labelResource
        }
        if shift < 0 { return .playerSubtitlesMoveValueLeft(y, -shift) }
        if shift > 0 { return .playerSubtitlesMoveValueRight(y, shift) }
        return .playerSubtitlesMoveValueHeight(y)
    }
}

/// How the player's surface lies on the screen, in points from its edges.
struct SubtitleInsets: Equatable {
    /// What the screen's housing, overscan or a title bar can cover. Presets
    /// stay out of it, and moved text does at the sides.
    var safe = EdgeInsets()
    /// To the highest and lowest place moved text can go: the screen's own
    /// edges, or a title bar. Negative where the surface ends before them.
    var top: CGFloat = 0
    var bottom: CGFloat = 0
}

/// The parts of the player text may use, and the conversions between a stored
/// place and points in them.
struct SubtitlePane: Equatable {
    /// Percent of the frame kept clear on each side of a line.
    static let sideMargin: CGFloat = 3

    /// Everything the screen's housing, overscan or a title bar leaves free.
    let safe: CGRect
    /// What a place is measured in: as wide as the largest centred 16:9
    /// picture, less what is outside ``safe``, and as high as the screen. It
    /// depends on neither the film's shape nor the zoom.
    let frame: CGRect

    init(player: CGSize, insets: SubtitleInsets = SubtitleInsets()) {
        safe = CGRect(
            x: insets.safe.leading, y: insets.safe.top,
            width: max(0, player.width - insets.safe.leading - insets.safe.trailing),
            height: max(0, player.height - insets.safe.top - insets.safe.bottom)
        )
        let widescreen = Self.widescreen(in: player)
        let left = max(widescreen.minX, safe.minX)
        let right = max(left, min(widescreen.maxX, safe.maxX))
        frame = CGRect(
            x: left, y: insets.top, width: right - left, height: max(0, player.height - insets.top - insets.bottom)
        )
    }

    /// A preview is a wide strip of a picture, so all of it stands in for the
    /// frame.
    init(preview: CGRect) {
        safe = preview
        frame = preview
    }

    /// The largest centred 16:9 picture in the player.
    static func widescreen(in player: CGSize) -> CGRect {
        let width = min(player.width, player.height * 16 / 9)
        let height = width * 9 / 16
        return CGRect(x: (player.width - width) / 2, y: (player.height - height) / 2, width: width, height: height)
    }

    /// The top of a stack placed at height `y`.
    func top(height y: Int, stackHeight: CGFloat) -> CGFloat {
        top(height: CGFloat(y), stackHeight: stackHeight)
    }

    func top(height y: CGFloat, stackHeight: CGFloat) -> CGFloat {
        frame.minY + (1 - y / 100) * travel(stackHeight)
    }

    /// The height at which a stack starts nearest to `top`.
    func height(top: CGFloat, stackHeight: CGFloat) -> Int {
        SubtitlePlace.clampedY(Int(exactHeight(top: top, stackHeight: stackHeight).rounded()))
    }

    func exactHeight(top: CGFloat, stackHeight: CGFloat) -> CGFloat {
        let travel = travel(stackHeight)
        return travel > 0 ? 100 * (1 - (top - frame.minY) / travel) : 0
    }

    /// Where a settings preview draws height `y`. A preset is at one height in
    /// the player and at another in the preview, whose shape and text size
    /// differ. The heights on either side of it are stretched to meet there,
    /// so a step from the preset never jumps.
    static func previewHeight(_ y: Int, playerPreset: Int, previewPreset: CGFloat) -> CGFloat {
        let y = CGFloat(y), player = CGFloat(playerPreset)
        guard player > 0, player < 100, previewPreset > 0, previewPreset < 100 else { return y }
        return y <= player
            ? y * previewPreset / player
            : 100 - (100 - y) * (100 - previewPreset) / (100 - player)
    }

    func center(shift x: Int) -> CGFloat {
        frame.midX + frame.width * CGFloat(x) / 100
    }

    /// The widest line that stays inside the frame when shifted by `x`.
    func lineWidth(shift x: Int) -> CGFloat {
        max(0, 2 * (50 - CGFloat(abs(x)) - Self.sideMargin) / 100 * frame.width)
    }

    /// How far a stack can go up and down.
    func travel(_ stackHeight: CGFloat) -> CGFloat {
        max(0, frame.height - stackHeight)
    }
}
