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

/// The parts of the player text may use, and the conversions between a stored
/// place and points in them.
struct SubtitlePane: Equatable {
    /// Percent of the frame kept clear on each side of a line.
    static let sideMargin: CGFloat = 3

    /// Everything the screen's housing, overscan or a title bar leaves free.
    let safe: CGRect
    /// What a place is measured in: the largest centred 16:9 rectangle in the
    /// player, less what is outside ``safe``. It depends on neither the film's
    /// shape nor the zoom, so a place holds when the phone turns.
    let frame: CGRect

    init(player: CGSize, safeInsets: EdgeInsets = EdgeInsets()) {
        safe = CGRect(
            x: safeInsets.leading, y: safeInsets.top,
            width: max(0, player.width - safeInsets.leading - safeInsets.trailing),
            height: max(0, player.height - safeInsets.top - safeInsets.bottom)
        )
        let width = min(player.width, player.height * 16 / 9)
        let height = width * 9 / 16
        let widescreen = CGRect(x: (player.width - width) / 2, y: (player.height - height) / 2, width: width, height: height)
        let visible = widescreen.intersection(safe)
        frame = visible.isNull ? safe : visible
    }

    /// A preview is a wide strip of a picture, so all of it stands in for the
    /// frame.
    init(preview: CGRect) {
        safe = preview
        frame = preview
    }

    /// The vertical room for a stack. One taller than the frame gets as much
    /// more on both sides as it needs and ``safe`` has.
    func room(for stackHeight: CGFloat) -> ClosedRange<CGFloat> {
        let height = min(max(frame.height, stackHeight), safe.height)
        let top = max(safe.minY, min(frame.midY - height / 2, safe.maxY - height))
        return top...(top + height)
    }

    /// The top of a stack placed at height `y`.
    func top(height y: Int, stackHeight: CGFloat) -> CGFloat {
        room(for: stackHeight).lowerBound + (1 - CGFloat(y) / 100) * travel(stackHeight)
    }

    /// The height at which a stack starts nearest to `top`.
    func height(top: CGFloat, stackHeight: CGFloat) -> Int {
        let travel = travel(stackHeight)
        guard travel > 0 else { return 0 }
        let highest = room(for: stackHeight).lowerBound
        return SubtitlePlace.clampedY(Int((100 * (1 - (top - highest) / travel)).rounded()))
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
        let room = room(for: stackHeight)
        return max(0, room.upperBound - room.lowerBound - stackHeight)
    }
}
