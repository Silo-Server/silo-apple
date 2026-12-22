#if os(tvOS)
import SwiftUI

/// Keeps a card as it is while focus moves between other cards.
///
/// A row that binds its cards to one `@FocusState` runs its body on every
/// move, which would rebuild every mounted card with its artwork, badges and
/// menu. Wrapped in this and marked `.equatable()`, only the card losing
/// focus and the card gaining it are rebuilt.
///
/// `inputs` must cover everything else `content` reads from the row,
/// including environment values. Closures can't be compared, so include a
/// `revision` the row creates with itself (`let revision = UUID()`): a parent
/// update makes a new row value, and with it a new revision.
struct TVFocusReuse<Inputs: Equatable, Content: View>: View, Equatable {
    let inputs: Inputs
    let isFocused: Bool
    @ViewBuilder let content: () -> Content

    var body: some View { content() }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isFocused == rhs.isFocused && lhs.inputs == rhs.inputs
    }
}
#endif
