import SwiftUI

/// What a card keeps while it is on its page: the changes made from its menu,
/// and the ID its artwork zooms from.
@MainActor
final class MediaCardState {
    let personal: MediaCardPersonalState
    /// This card's own artwork, so the detail zooms from the card that was
    /// tapped even when the same title is in two rows.
    let zoomSourceID = UUID()

    init(writes: MediaCardPersonalState.Writes = .live) {
        personal = MediaCardPersonalState(writes: writes)
    }
}

#if !os(tvOS)
/// The state of every card in one list, by title. A lazy grid drops a card
/// that is far off screen and the card's own `@State` with it; a card built
/// again gets the same object back, with a change still being saved or a
/// failure still to be shown. Not observable: a mark on one card must not
/// redraw the others.
@MainActor
final class MediaCardStates {
    private final class Entry {
        let card: MediaCardState
        /// The title's state in the list, which the card's changes replace.
        var userState: MediaItemUserState?
        /// The last `update` whose list had the title.
        var update = 0

        init(card: MediaCardState, userState: MediaItemUserState?) {
            self.card = card
            self.userState = userState
        }
    }

    private var entries: [String: Entry] = [:]
    private var updates = 0
    private let writes: MediaCardPersonalState.Writes

    init(writes: MediaCardPersonalState.Writes = .live) {
        self.writes = writes
    }

    func state(for item: BrowseItem) -> MediaCardState {
        if let entry = entries[item.contentId] { return entry.card }
        let card = MediaCardState(writes: writes)
        entries[item.contentId] = Entry(card: card, userState: item.userState)
        return card
    }

    /// The list changed. A title that came back with another state shows it,
    /// also while its card is dropped. A title that left is forgotten once no
    /// change to it is being saved.
    func update(for items: [BrowseItem]) {
        updates += 1
        var listed = 0
        // A list can hold a title twice; the first one counts.
        for item in items {
            guard let entry = entries[item.contentId], entry.update != updates else { continue }
            entry.update = updates
            listed += 1
            guard entry.userState != item.userState else { continue }
            entry.userState = item.userState
            entry.card.personal.reset()
        }
        guard listed < entries.count else { return }
        entries = entries.filter { $0.value.update == updates || $0.value.card.personal.feedback.isUpdating }
    }
}

extension View {
    /// Keeps `states` in step with the list whose cards use it. Belongs on a
    /// view that stays while the cards come and go.
    func updatesMediaCardStates(_ states: MediaCardStates, for items: [BrowseItem]) -> some View {
        onChange(of: items) { _, items in
            states.update(for: items)
        }
    }
}
#endif
