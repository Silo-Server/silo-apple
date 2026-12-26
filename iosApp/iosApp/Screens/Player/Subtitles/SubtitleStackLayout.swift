import SwiftUI

/// Lays the subtitle text a viewer moved out as one stack, both languages
/// sharing one centre line. The secondary is above the primary, or below it
/// for text that started at the top, as it is there before any move.
///
/// The stack is measured at its final line width before it is placed, so a
/// line that wraps never leaves the pane.
struct SubtitleStackLayout: Layout {
    enum Role: Equatable {
        case primary
        case secondary
        /// Drawn around the stack while it is being moved.
        case outline
        /// Drawn at the normal place while the stack is being moved.
        case normalPlace
    }

    struct RoleKey: LayoutValueKey {
        static let defaultValue = Role.primary
    }

    /// Distance between the bottoms of the two languages, as a fraction of
    /// the text area's height. The secondary keeps it between primary cues.
    static let languageSpacing: CGFloat = 0.09
    /// The widest line of centred text, as a fraction of the text area's width.
    static let lineWidth: CGFloat = 0.86
    /// Between a preset's place and the edge, as fractions of the height.
    static let edgeInset: CGFloat = 0.08
    static let lowerThirdInset: CGFloat = 0.27
    /// Points between lifted text and the player chrome under it.
    static let chromeSpacing: CGFloat = 8
    private static let outlineOutset: CGFloat = 6

    let pane: SubtitlePane
    /// The area text without a stored height is laid out in.
    let textRect: CGRect
    let placement: SubtitlePlacement
    /// Text stays above this line while player chrome is up.
    var obstructionTop: CGFloat = .infinity
    /// Low text stays left of this line while a player menu is open.
    var obstructionLeading: CGFloat = .infinity
    /// Where centred text wraps, when not where it does in the player.
    var maxLineWidth: CGFloat?
    var measurement: SubtitleStackMeasurement?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let primary = subviews.filter { $0[RoleKey.self] == .primary }
        let secondary = subviews.filter { $0[RoleKey.self] == .secondary }
        let line = lineSpan
        func heights(_ group: [LayoutSubview]) -> [CGFloat] {
            group.map { $0.sizeThatFits(.init(width: line.width, height: nil)).height }
        }
        let arrangement = arrange(primary: heights(primary), secondary: heights(secondary))
        measurement?.record(.init(
            pane: pane, stackHeight: arrangement.height, top: arrangement.unobstructedTop
        ))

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
            case .normalPlace:
                let size = drawn.isNull ? .zero : drawn.size
                frame = CGRect(
                    x: pane.rect.midX - size.width / 2,
                    y: textRect.maxY - textRect.height * Self.inset(.bottom) - size.height,
                    width: size.width, height: size.height
                )
            }
            let outlined = frame.isNull ? .zero : frame.insetBy(dx: -Self.outlineOutset, dy: -Self.outlineOutset)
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
        let height: CGFloat
        /// Where the stack starts when no player chrome lifts it.
        let unobstructedTop: CGFloat
    }

    /// The vertical place of every cue, given their measured heights.
    func arrange(primary: [CGFloat], secondary: [CGFloat]) -> Arrangement {
        let limit = pane.rect.height
        let spacing = textRect.height * Self.languageSpacing
        let primaryHeight = min(limit, primary.reduce(0, +))
        let secondaryIdeal = secondary.reduce(0, +)
        // Without a secondary there is no slot to keep for the primary.
        let primarySlot = secondary.isEmpty ? primaryHeight : min(limit, max(primaryHeight, spacing))
        let secondaryHeight = min(limit - primarySlot, secondaryIdeal)
        let height = primarySlot + secondaryHeight

        let secondaryBelow = placement.preset == .top
        let free = placement.y.map { pane.top(height: $0, stackHeight: height) } ?? presetTop(stackHeight: height)
        let highest = pane.rect.minY
        let top = max(highest, min(free, obstructionTop - height))
        return Arrangement(
            primary: Self.spans(primary, from: secondaryBelow ? top : top + height - primaryHeight, limit: primaryHeight),
            secondary: Self.spans(secondary, from: secondaryBelow ? top + primarySlot : top, limit: secondaryHeight),
            height: height,
            unobstructedTop: free
        )
    }

    /// Where the legacy preset puts the stack.
    private func presetTop(stackHeight: CGFloat) -> CGFloat {
        let inset = textRect.height * Self.inset(placement.preset)
        let top = placement.preset == .top ? textRect.minY + inset : textRect.maxY - inset - stackHeight
        return max(pane.rect.minY, min(top, pane.rect.maxY - stackHeight))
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
        let center = pane.center(shift: placement.shift)
        // Centred text wraps where it always has.
        let width = min(maxLineWidth ?? textRect.width * Self.lineWidth, pane.lineWidth(shift: placement.shift))
        guard obstructionLeading.isFinite, !placement.isHigh else { return (center, width) }
        let available = max(0, obstructionLeading - pane.rect.minX)
        let fitted = min(width, available)
        return (min(center, obstructionLeading - fitted / 2), fitted)
    }
}

/// What the last layout pass measured, for turning a drag or a step into a
/// placement. SwiftUI may lay out off the main thread, so access is locked.
@Observable
final class SubtitleStackMeasurement: @unchecked Sendable {
    struct Value: Equatable {
        var pane = SubtitlePane()
        var stackHeight: CGFloat = 0
        /// The stack's top without any lift for player chrome.
        var top: CGFloat = 0

        var height: Int { pane.height(top: top, stackHeight: stackHeight) }
    }

    /// The height the text is drawn at, for a view to show. It follows
    /// ``current`` once the layout pass is over.
    @MainActor private(set) var height: Int?

    @ObservationIgnored private let lock = NSLock()
    @ObservationIgnored private var value: Value?

    var current: Value? { lock.withLock { value } }

    func record(_ value: Value) {
        guard current != value else { return }
        lock.withLock { self.value = value }
        Task { @MainActor in
            if height != current?.height { height = current?.height }
        }
    }

    /// The stored height, or the one a preset's text is drawn at.
    @MainActor
    func height(of placement: SubtitlePlacement) -> Int {
        placement.y ?? height ?? placement.height
    }
}

extension EnvironmentValues {
    /// The parts of the player surface that the screen's housing, overscan or
    /// a title bar can cover. Moved subtitles stay out of them.
    @Entry var subtitleSafeInsets = EdgeInsets()
}
