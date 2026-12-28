#if os(tvOS)
import SwiftUI

/// One per parent value. Keep this as a plain let, not State. A new row
/// can supply different actions even when the item IDs are unchanged. The
/// exception is a row whose actions all go through a `TVLatestAction`.
final class TVFocusInputs: Sendable {}

/// The latest action of a rail, for cards that outlive the value it came with.
/// Hold one in State with its `TVFocusInputs`, and set `perform` in the body.
/// Then a page can update around the rail without rebuilding its cards.
@MainActor
final class TVLatestAction {
    var perform: (String) -> Void = { _ in }
}

/// Avoid rebuilding unchanged siblings when focus moves. Include values
/// read by the parent (e.g. locale) in context. Descendants still observe
/// their own bindings, environment and model changes.
///
/// ForEach identifies each card. Compare a snapshot of its highlight
/// since both focus bindings would read the current value.
struct TVFocusContent<Context: Equatable & Sendable, Content: View>: View, Equatable {
    let inputs: TVFocusInputs
    let context: Context
    var isFocused = false
    @ViewBuilder let content: () -> Content

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.inputs === rhs.inputs && lhs.isFocused == rhs.isFocused && lhs.context == rhs.context
    }

    var body: some View { content() }
}
#endif
