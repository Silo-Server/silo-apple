import SwiftUI

/// Lays out the subtitle text with no place of its own as one stack, both
/// languages sharing one centre line. The secondary is above the primary, or
/// below it for text that starts at the top. Moved or not, the text is laid
/// out the same way, so moving never makes a language jump.
///
/// The stack is measured at its final line width before it is placed, so a
/// line that wraps never leaves the pane.
struct SubtitleStackLayout: Layout {
    enum Role: Equatable {
        case primary
        case secondary
        /// Drawn around the stack while it is being moved.
        case outline
        /// Drawn around the frame the stack can be moved in.
        case frame
    }

    struct RoleKey: LayoutValueKey {
        static let defaultValue = Role.primary
    }

    /// Distance between the bottoms of the two languages, as a fraction of
    /// the text area's height. The secondary keeps it between primary cues.
    static let languageSpacing: CGFloat = 0.09
    /// The widest line of centred text, as a fraction of the width of the text
    /// area, or of the frame once moved.
    static let lineWidth: CGFloat = 0.86
    /// Between a preset's text and the sides, as a fraction of the width.
    static let sideInset: CGFloat = 0.04
    /// Between a preset's place and the edge, as fractions of the height.
    static let edgeInset: CGFloat = 0.08
    static let lowerThirdInset: CGFloat = 0.27
    /// Points between lifted text and the player chrome under it.
    static let chromeSpacing: CGFloat = 8
    private static let outlineOutset: CGFloat = 6

    let pane: SubtitlePane
    /// The area text without a stored height is laid out in.
    let textRect: CGRect
    var placement: SubtitlePlacement
    /// Text stays above this line while player chrome is up.
    var obstructionTop: CGFloat = .infinity
    /// Low text stays left of this line while a player menu is open.
    var obstructionLeading: CGFloat = .infinity
    /// Where centred text wraps, when not where it does in the player.
    var maxLineWidth: CGFloat?
    /// In a settings preview, the height the player has the preset at.
    var playerPresetHeight: Int?
    var measurement: SubtitleStackMeasurement?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let primary = subviews.filter { $0[RoleKey.self] == .primary }
        let secondary = subviews.filter { $0[RoleKey.self] == .secondary }
        let line = lineSpan
        func arranged(by layout: Self) -> Arrangement {
            let width = layout.lineSpan.width
            func heights(_ group: [LayoutSubview]) -> [CGFloat] {
                group.map { $0.sizeThatFits(.init(width: width, height: nil)).height }
            }
            return layout.arrange(primary: heights(primary), secondary: heights(secondary))
        }
        let arrangement = arranged(by: self)
        if let measurement {
            var preset = self, moved = self
            preset.placement.place.y = nil
            moved.placement.place.y = placement.height
            let untouched = arranged(by: preset)
            let stackHeight = arranged(by: moved).movedHeight
            // The first step can wrap the lines anew. The stack then grows or
            // shrinks away from the edge the preset is measured from.
            var presetTop = untouched.unobstructedTop
            if placement.preset != .top { presetTop += untouched.movedHeight - stackHeight }
            measurement.record(.init(
                pane: pane, stackHeight: stackHeight,
                top: placement.y == nil ? presetTop : arrangement.unobstructedTop, presetTop: presetTop
            ))
        }

        var drawn = CGRect.null
        for (subview, span) in zip(secondary + primary, arrangement.secondary + arrangement.primary) {
            let size = subview.sizeThatFits(.init(width: line.width, height: span.height))
            let frame = CGRect(x: line.center - size.width / 2, y: span.minY, width: size.width, height: span.height)
            drawn = drawn.union(frame)
            subview.place(
                at: CGPoint(x: bounds.minX + line.center, y: bounds.minY + span.minY),
                anchor: .top,
                proposal: .init(width: line.width, height: span.height)
            )
        }
        for subview in subviews {
            let frame: CGRect
            switch subview[RoleKey.self] {
            case .primary, .secondary:
                continue
            case .outline:
                frame = drawn
            case .frame:
                subview.place(
                    at: CGPoint(x: bounds.minX + pane.frame.minX, y: bounds.minY + pane.frame.minY),
                    proposal: .init(pane.frame.size)
                )
                continue
            }
            var outlined = frame.isNull ? .zero : frame.insetBy(dx: -Self.outlineOutset, dy: -Self.outlineOutset)
            // At an edge the outline would be cut off.
            let bottom = min(outlined.maxY, pane.frame.maxY)
            outlined.origin.y = max(outlined.minY, pane.frame.minY)
            outlined.size.height = max(0, bottom - outlined.minY)
            subview.place(
                at: CGPoint(x: bounds.minX + outlined.minX, y: bounds.minY + outlined.minY),
                proposal: .init(outlined.size)
            )
        }
    }

    struct Span: Equatable {
        let minY: CGFloat
        let height: CGFloat
        var maxY: CGFloat { minY + height }
    }

    struct Arrangement: Equatable {
        let primary: [Span]
        let secondary: [Span]
        /// The stack's height with all the room moved text has. A preset cuts
        /// it to less.
        let movedHeight: CGFloat
        /// Where the stack starts when no player chrome lifts it.
        let unobstructedTop: CGFloat
    }

    /// The vertical place of every cue, given their measured heights.
    func arrange(primary: [CGFloat], secondary: [CGFloat]) -> Arrangement {
        let room = placement.y == nil ? pane.safe : pane.frame
        let limit = room.height
        let spacing = textRect.height * Self.languageSpacing
        let primaryIdeal = primary.reduce(0, +)
        let primaryHeight = min(limit, primaryIdeal)
        let secondaryIdeal = secondary.reduce(0, +)
        // Without a secondary there is no slot to keep for the primary.
        let primarySlot = secondary.isEmpty ? primaryHeight : min(limit, max(primaryHeight, spacing))
        let secondaryHeight = min(limit - primarySlot, secondaryIdeal)
        let height = primarySlot + secondaryHeight

        let secondaryBelow = placement.preset == .top
        let presetTop = self.presetTop(stackHeight: height)
        let free = placement.y.map { y in
            let shown = playerPresetHeight.map {
                let previewPreset = pane.exactHeight(top: presetTop, stackHeight: height)
                return SubtitlePane.previewHeight(y, playerPreset: $0, previewPreset: previewPreset)
            }
            return pane.top(height: shown ?? CGFloat(y), stackHeight: height)
        } ?? presetTop
        let top = max(room.minY, min(free, obstructionTop - height))
        return Arrangement(
            primary: Self.spans(primary, from: secondaryBelow ? top : top + height - primaryHeight, limit: primaryHeight),
            secondary: Self.spans(secondary, from: secondaryBelow ? top + primarySlot : top, limit: secondaryHeight),
            movedHeight: min(pane.frame.height, max(primaryIdeal, secondary.isEmpty ? 0 : spacing) + secondaryIdeal),
            unobstructedTop: free
        )
    }

    /// Where the preset puts the stack, clear of what covers the screen.
    private func presetTop(stackHeight: CGFloat) -> CGFloat {
        let inset = textRect.height * Self.inset(placement.preset)
        let top = placement.preset == .top ? textRect.minY + inset : textRect.maxY - inset - stackHeight
        return max(pane.safe.minY, min(top, pane.safe.maxY - stackHeight))
    }

    private static func inset(_ preset: SubtitlePositionPreset) -> CGFloat {
        preset == .lowerThird ? lowerThirdInset : edgeInset
    }

    /// `heights` one under the other. What does not fit in `limit` is cut from
    /// the end, where the text truncates.
    private static func spans(_ heights: [CGFloat], from top: CGFloat, limit: CGFloat) -> [Span] {
        var used: CGFloat = 0
        return heights.map { height in
            let span = Span(minY: top + used, height: max(0, min(height, limit - used)))
            used += span.height
            return span
        }
    }

    /// The centre and widest extent of a line, clear of an open menu.
    var lineSpan: (center: CGFloat, width: CGFloat) {
        // Moved text wraps by the frame, whatever the film's shape and zoom.
        let widest = maxLineWidth ?? (placement.isMoved ? pane.frame : textRect).width * Self.lineWidth
        let center = placement.isMoved ? pane.center(shift: placement.shift) : textRect.midX
        let width = placement.isMoved ? min(widest, pane.lineWidth(shift: placement.shift)) : widest
        guard obstructionLeading.isFinite, !placement.isHigh else { return (center, width) }
        guard placement.isMoved else {
            // A preset's text is centred in what the menu leaves of its area.
            let margin = textRect.width * Self.sideInset
            let leading = textRect.minX + margin
            let trailing = max(leading, min(textRect.maxX, obstructionLeading) - margin)
            return ((leading + trailing) / 2, min(width, trailing - leading))
        }
        let available = max(0, obstructionLeading - pane.safe.minX)
        let fitted = min(width, available)
        return (min(center, obstructionLeading - fitted / 2), fitted)
    }
}

/// What the last layout pass measured, for turning a drag or a step into a
/// placement. SwiftUI may lay out off the main thread, so access is locked.
@Observable
final class SubtitleStackMeasurement: @unchecked Sendable {
    struct Value: Equatable {
        var pane = SubtitlePane(player: .zero)
        var stackHeight: CGFloat = 0
        /// The stack's top without any lift for player chrome.
        var top: CGFloat = 0
        /// Where it would be without a stored height.
        var presetTop: CGFloat = 0

        var height: Int { pane.height(top: top, stackHeight: stackHeight) }
        var presetHeight: Int { pane.height(top: presetTop, stackHeight: stackHeight) }
        var hasTravel: Bool { pane.travel(stackHeight) > 0 }

        /// The height one step up (or down) from here; nil when the text cannot
        /// go that way. A preset cuts a stack that does not fit it, so the whole
        /// one can reach below the frame: a step up ends at its edge.
        func stepped(up: Bool) -> Int? {
            guard hasTravel else { return nil }
            if top > pane.top(height: 0, stackHeight: stackHeight) + 0.5 { return up ? 0 : nil }
            let next = height + (up ? 1 : -1)
            return SubtitlePlace.yRange.contains(next) ? next : nil
        }
    }

    /// ``current`` once the layout pass is over, for views to follow.
    @MainActor private(set) var settled: Value?

    @ObservationIgnored private let lock = NSLock()
    @ObservationIgnored private var value: Value?

    var current: Value? { lock.withLock { value } }

    func record(_ value: Value) {
        guard current != value else { return }
        lock.withLock { self.value = value }
        Task { @MainActor in
            if settled != current { settled = current }
        }
    }

    /// The stored height, or the one a preset's text is drawn at.
    @MainActor
    func height(of placement: SubtitlePlacement) -> Int {
        placement.y ?? settled?.height ?? placement.height
    }

    /// The height the preset alone puts the text at.
    @MainActor
    func presetHeight(of placement: SubtitlePlacement) -> Int {
        settled?.presetHeight ?? SubtitlePlacement(preset: placement.preset).height
    }

    /// Whether the text has room to go up or down.
    @MainActor var hasTravel: Bool { settled?.hasTravel ?? true }

    /// The height to store when a control that shows ``height(of:)`` asks for
    /// `value`. Nil when that is what a preset already shows, or the text has
    /// no room to move.
    func height(steppingTo value: Int, from placement: SubtitlePlacement) -> Int? {
        guard let current else { return value }
        guard current.hasTravel else { return nil }
        guard placement.y == nil else { return value }
        switch value - current.height {
        case 0: return nil
        case -1, 1: return current.stepped(up: value > current.height)
        default: return value
        }
    }
}

extension EnvironmentValues {
    @Entry var subtitleInsets = SubtitleInsets()
}
