import CoreGraphics
import Foundation

/// Whether the player's Position row can be used, and why not.
enum SubtitleMoveAvailability: Equatable {
    /// Subtitles are off, or the server does not store a position.
    case hidden
    case available
    /// The style comes from the device's caption settings.
    case followsDevice
    case fixedTrack
    case fixedOutput

    var reason: LocalizedStringResource? {
        switch self {
        case .hidden, .available: return nil
        case .followsDevice: return .playerSubtitlesUsingDevice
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

    var placement: SubtitlePlacement { settings.subtitleAppearance.placement }

    var label: LocalizedStringResource { placement.label(height: measurement.height(of: placement)) }

    /// The stored height, or the one that matches where the text is now. Unlike
    /// ``SubtitleStackMeasurement/height(of:)``, which views show, it does not
    /// wait for the layout pass to be over, or a quick second step would start
    /// from the first one's place.
    private var currentHeight: Int {
        placement.y ?? measurement.current?.height ?? placement.height
    }

    func canMove(_ direction: Direction) -> Bool {
        switch direction {
        case .left: return placement.shift > SubtitlePlacement.xRange.lowerBound
        case .right: return placement.shift < SubtitlePlacement.xRange.upperBound
        case .down: return placement.y != SubtitlePlacement.yRange.lowerBound
        case .up: return placement.y != SubtitlePlacement.yRange.upperBound
        }
    }

    func move(_ direction: Direction) {
        guard canMove(direction) else { return }
        switch direction {
        // Sideways, the text keeps whatever sets its height now.
        case .left: place(height: placement.y, shift: placement.shift - 1)
        case .right: place(height: placement.y, shift: placement.shift + 1)
        case .up: place(height: currentHeight + 1, shift: placement.shift)
        case .down: place(height: currentHeight - 1, shift: placement.shift)
        }
    }

    /// `translation` is the whole distance since the drag began.
    func drag(by translation: CGSize) {
        guard let measured = measurement.current, measured.pane.rect.width > 0 else { return }
        let start = dragStart ?? (measured, placement.shift)
        dragStart = start
        if abs(translation.height) >= Self.slop { dragChangesHeight = true }
        if abs(translation.width) >= Self.slop { dragChangesShift = true }
        guard dragChangesHeight || dragChangesShift else { return }
        let shift = start.shift + Int((translation.width / measured.pane.rect.width * 100).rounded())
        // By the stack as it was, because a line may wrap while it moves.
        let height = start.measured.pane.height(
            top: start.measured.top + translation.height, stackHeight: start.measured.stackHeight
        )
        place(
            height: dragChangesHeight ? height : placement.y,
            shift: !dragChangesShift ? placement.shift : abs(shift) <= Self.snapDistance ? 0 : shift
        )
    }

    func endDrag() {
        dragStart = nil
        dragChangesHeight = false
        dragChangesShift = false
    }

    func reset() {
        endDrag()
        settings.stageSubtitlePlacement(.normal)
    }

    private func place(height: Int?, shift: Int) {
        var next = placement
        if let height { next.setHeight(height) }
        if shift != next.shift { next.setShift(shift) }
        settings.stageSubtitlePlacement(next)
    }
}
