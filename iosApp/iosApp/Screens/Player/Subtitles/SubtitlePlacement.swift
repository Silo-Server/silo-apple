import CoreGraphics
import Foundation

/// Where a viewer placed subtitles: the three position members of
/// ``SubtitleAppearance``. Moving text sets `x` and `y` and leaves the preset,
/// which older apps and picture subtitles still follow.
struct SubtitlePlacement: Equatable {
    static let xRange = -20...20
    static let yRange = 0...100

    let preset: SubtitlePositionPreset
    private(set) var x: Int?
    private(set) var y: Int?

    /// The normal place, which is also what Reset goes back to.
    static let normal = SubtitlePlacement(preset: .bottom, x: nil, y: nil)

    init(preset: SubtitlePositionPreset, x: Int?, y: Int?) {
        self.preset = preset
        self.x = x.map(Self.clampedX)
        self.y = y.map(Self.clampedY)
    }

    static func clampedX(_ value: Int) -> Int { min(max(value, xRange.lowerBound), xRange.upperBound) }
    static func clampedY(_ value: Int) -> Int { min(max(value, yRange.lowerBound), yRange.upperBound) }

    var shift: Int { x ?? 0 }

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

    /// Whether a viewer moved the text away from its normal place.
    var isMoved: Bool { y != nil || shift != 0 || preset != .bottom }

    /// Whether the text is in the upper half of the player.
    var isHigh: Bool { height >= 50 }

    mutating func setHeight(_ value: Int) {
        y = Self.clampedY(value)
    }

    mutating func setShift(_ value: Int) {
        x = Self.clampedX(value)
    }

    /// A shift on its own, where the row already names the axis.
    static func shiftLabel(_ value: Int) -> String {
        (value > 0 ? "+" : "") + LocaleFormat.integer(value)
    }

    var label: LocalizedStringResource { label(height: height) }

    /// `height` is where the text is drawn, which a preset does not say.
    func label(height: Int) -> LocalizedStringResource {
        guard isMoved else { return .playerSubtitlesMoveDefaultPlace }
        if shift < 0 { return .playerSubtitlesMoveValueLeft(height, -shift) }
        if shift > 0 { return .playerSubtitlesMoveValueRight(height, shift) }
        return .playerSubtitlesMoveValueHeight(height)
    }
}

extension SubtitleAppearance {
    var placement: SubtitlePlacement {
        get { SubtitlePlacement(preset: position, x: positionX, y: positionY) }
        set {
            position = newValue.preset
            positionX = newValue.x
            positionY = newValue.y
        }
    }
}

/// The part of the player text may use, and the conversions between a stored
/// placement and points in it.
struct SubtitlePane: Equatable {
    /// Percent of the pane kept clear on each side of a line.
    static let sideMargin: CGFloat = 3

    var rect: CGRect = .zero

    /// The top of a stack placed at height `y`. A stack taller than the pane
    /// starts at the pane's top.
    func top(height y: Int, stackHeight: CGFloat) -> CGFloat {
        rect.minY + (1 - CGFloat(y) / 100) * travel(stackHeight)
    }

    /// The height at which a stack starts nearest to `top`.
    func height(top: CGFloat, stackHeight: CGFloat) -> Int {
        let travel = travel(stackHeight)
        guard travel > 0 else { return 0 }
        return SubtitlePlacement.clampedY(Int((100 * (1 - (top - rect.minY) / travel)).rounded()))
    }

    func center(shift x: Int) -> CGFloat {
        rect.midX + rect.width * CGFloat(x) / 100
    }

    /// The widest line that stays inside the pane when shifted by `x`.
    func lineWidth(shift x: Int) -> CGFloat {
        max(0, 2 * (50 - CGFloat(abs(x)) - Self.sideMargin) / 100 * rect.width)
    }

    private func travel(_ stackHeight: CGFloat) -> CGFloat {
        max(0, rect.height - stackHeight)
    }
}
