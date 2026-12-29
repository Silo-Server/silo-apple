import CoreGraphics
import Foundation

/// Whether the player's Position row can be used, and why not.
enum SubtitleMoveAvailability: Equatable {
    /// Subtitles are off, live captions show, or the server does not store a
    /// place.
    case hidden
    case available
    /// The style comes from the device's caption settings.
    case followsDevice
    case pictureTrack
    case fixedTrack
    case fixedOutput

    var reason: LocalizedStringResource? {
        switch self {
        case .hidden, .available: return nil
        case .followsDevice: return .playerSubtitlesUsingDevice
        case .pictureTrack: return .playerSubtitlesMoveUnavailableImage
        case .fixedTrack: return .playerSubtitlesMoveUnavailableTrack
        case .fixedOutput: return .playerSubtitlesMoveUnavailableOutput
        }
    }
}

/// One visit to the mode that moves subtitles on the picture. Every change
/// shows at once and is saved shortly after the last one.
@MainActor
final class SubtitleMoveSession {
    enum Direction: Hashable { case left, right, up, down }

    /// A drag this close to the middle lands on it.
    static let snapDistance = 2
    /// Points a drag goes along an axis before it changes the place on it, so
    /// a sideways one leaves the height alone and the other way round.
    static let slop: CGFloat = 8

    /// The shortest time between two steps while a key is held.
    static let repeatInterval: TimeInterval = 1 / 15

    let measurement = SubtitleStackMeasurement()
    private let settings: PlayerSettings
    private var dragStart: (measured: SubtitleStackMeasurement.Value, shift: Int)?
    private var dragChangesHeight = false
    private var dragChangesShift = false

    init(settings: PlayerSettings) {
        self.settings = settings
    }

    var placement: SubtitlePlacement { settings.subtitlePlacement }

    var label: LocalizedStringResource { placement.label }

    /// The height a step up or down ends at. Unlike
    /// ``SubtitleStackMeasurement/height(of:)``, which views show, a step from
    /// a stored height does not wait for the layout pass to be over, or a
    /// quick second one would start from the first one's place.
    private func steppedHeight(up: Bool) -> Int? {
        guard var measured = measurement.current else { return nil }
        if let y = placement.y { measured.top = measured.pane.top(height: y, stackHeight: measured.stackHeight) }
        return measured.stepped(up: up)
    }

    func canMove(_ direction: Direction) -> Bool {
        // Views do not see `current` change, so this has them ask again after
        // a layout pass, the first one included.
        _ = measurement.settled
        switch direction {
        case .left: return placement.shift > SubtitlePlace.xRange.lowerBound
        case .right: return placement.shift < SubtitlePlace.xRange.upperBound
        case .down: return steppedHeight(up: false) != nil
        case .up: return steppedHeight(up: true) != nil
        }
    }

    func move(_ direction: Direction) {
        guard canMove(direction) else { return }
        let height = direction == .up ? steppedHeight(up: true) : steppedHeight(up: false)
        settings.updateSubtitlePlace { place in
            switch direction {
            // Sideways, the text keeps whatever sets its height now.
            case .left: place.x -= 1
            case .right: place.x += 1
            case .up, .down: place.y = height
            }
        }
    }

    /// `translation` is the whole distance since the drag began.
    func drag(by translation: CGSize) {
        guard let measured = measurement.current, measured.pane.frame.width > 0 else { return }
        let start = dragStart ?? (measured, placement.shift)
        dragStart = start
        if abs(translation.height) >= Self.slop { dragChangesHeight = true }
        if abs(translation.width) >= Self.slop { dragChangesShift = true }
        guard dragChangesHeight || dragChangesShift else { return }
        let shift = start.shift + Int((translation.width / measured.pane.frame.width * 100).rounded())
        // By the stack as it was, because a line may wrap while it moves.
        let height = start.measured.pane.height(
            top: start.measured.top + translation.height, stackHeight: start.measured.stackHeight
        )
        // A stack that fills the room, from the start or since it wrapped, has
        // one height, which says nothing.
        let hasTravel = start.measured.hasTravel && measured.hasTravel
        settings.updateSubtitlePlace { place in
            if dragChangesHeight, hasTravel { place.y = height }
            if dragChangesShift { place.x = abs(shift) <= Self.snapDistance ? 0 : shift }
        }
    }

    func endDrag() {
        dragStart = nil
        dragChangesHeight = false
        dragChangesShift = false
    }

    func reset() {
        endDrag()
        settings.resetSubtitlePlace()
    }
}
