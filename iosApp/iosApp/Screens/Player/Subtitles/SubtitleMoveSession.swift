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

    let measurement = SubtitleStackMeasurement()
    private let settings: PlayerSettings
    private var dragStart: (top: CGFloat, height: Int, shift: Int)?

    init(settings: PlayerSettings) {
        self.settings = settings
    }

    var placement: SubtitlePlacement { settings.subtitleAppearance.placement }

    /// The stored height, or the one that matches where the text is now.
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
        let start = dragStart ?? (measured.top, measured.height, placement.shift)
        dragStart = start
        let shift = start.shift + Int((translation.width / measured.pane.rect.width * 100).rounded())
        let height = measured.pane.height(top: start.top + translation.height, stackHeight: measured.stackHeight)
        place(
            height: placement.y == nil && height == start.height ? nil : height,
            shift: abs(shift) <= Self.snapDistance ? 0 : shift
        )
    }

    func endDrag() { dragStart = nil }

    func reset() {
        dragStart = nil
        settings.stageSubtitlePlacement(.normal)
    }

    private func place(height: Int?, shift: Int) {
        var next = placement
        if let height { next.setHeight(height) }
        next.setShift(shift)
        settings.stageSubtitlePlacement(next)
    }
}
