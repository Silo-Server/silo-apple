import SwiftUI

/// Stable action order across Home, catalog grids, and episode rails. Hosts
/// retain platform-specific playback/navigation actions ahead of this group.
struct MediaStateMenuItems: View {
    let isWatched: Bool
    let isFavorite: Bool
    let inWatchlist: Bool
    var isNotInterested = false
    var watchedSubject: String? = nil
    /// A book is finished, not watched.
    var isBook = false
    var isUpdating = false
    var onToggleWatched: (() -> Void)? = nil
    var onToggleFavorite: (() -> Void)? = nil
    var onToggleWatchlist: (() -> Void)? = nil
    /// Movies and series only; see `MediaCardPersonalState.offersNotInterested`.
    var onToggleNotInterested: (() -> Void)? = nil
    /// Opens the personal collection picker for this item.
    var onAddToCollection: (() -> Void)? = nil

    var body: some View {
        Group {
            if let onToggleWatched {
                Button(action: onToggleWatched) {
                    if isBook {
                        Label(finishedTitle, systemImage: isWatched ? "circle" : "checkmark.circle")
                    } else {
                        Label(watchedTitle, systemImage: isWatched ? "circle" : "checkmark.circle")
                    }
                }
            }
            if let onToggleFavorite {
                Button(action: onToggleFavorite) {
                    Label(
                        isFavorite ? "Remove from Favorites" : "Add to Favorites",
                        systemImage: isFavorite ? "heart.slash" : "heart"
                    )
                }
            }
            if let onToggleWatchlist {
                Button(action: onToggleWatchlist) {
                    Label(
                        inWatchlist ? "Remove from Watchlist" : "Add to Watchlist",
                        systemImage: inWatchlist ? "bookmark.slash" : "bookmark"
                    )
                }
            }
            if let onAddToCollection {
                Button(action: onAddToCollection) {
                    Label(.collectionsAddToMenuAction, systemImage: "folder.badge.plus")
                }
            }
            NotInterestedMenuButton(isNotInterested: isNotInterested, action: onToggleNotInterested)
        }
        .disabled(isUpdating)
    }

    #if os(tvOS)
    /// The same actions, in the same order, for the Apple TV card menu. They
    /// stay while a change is being saved; `MediaActionFeedback` ignores a
    /// second one until then.
    func actions(locale: Locale) -> [TVCardMenuAction] {
        func row(
            _ title: LocalizedStringResource, _ image: String, _ action: (() -> Void)?
        ) -> TVCardMenuAction? {
            action.map { TVCardMenuAction(title: AppLanguage.string(title, locale: locale), systemImage: image, action: $0) }
        }
        return [
            row(isBook ? finishedTitle : isWatched ? .detailMoreMarkUnwatched : .detailMoreMarkWatched,
                isWatched ? "circle" : "checkmark.circle", onToggleWatched),
            row(isFavorite ? .detailMoreRemoveFavorite : .detailMoreAddFavorite,
                isFavorite ? "heart.slash" : "heart", onToggleFavorite),
            row(inWatchlist ? .detailWatchlistRemove : .detailWatchlistAdd,
                inWatchlist ? "bookmark.slash" : "bookmark", onToggleWatchlist),
            row(isNotInterested ? .cardMenuShowInRecommendations : .cardMenuNotInterested,
                isNotInterested ? "hand.thumbsup" : "hand.thumbsdown", onToggleNotInterested),
        ].compactMap { $0 }
    }
    #endif

    private var finishedTitle: LocalizedStringResource {
        isWatched ? .detailAudiobookMarkNotFinished : .detailAudiobookMarkFinished
    }

    private var watchedTitle: String {
        let subject = watchedSubject ?? "as"
        return isWatched ? "Mark \(subject) Unwatched" : "Mark \(subject) Watched"
    }
}

extension MediaCardPersonalState {
    /// Menus share the same optimistic state and mutations. A host may offer
    /// its own watched action even when no catalog state is available.
    ///
    /// `title` is the card's identity: a book keeps its favorite, watchlist
    /// and collections, while Finished on a Continue Listening card goes to
    /// the audiobook it shows. `libraryId` is the library the card is in.
    func menuItems(
        title: TitleIdentity?,
        libraryId: Int? = nil,
        userState: MediaItemUserState?,
        offersNotInterested: Bool = true,
        seriesId: String? = nil,
        onSetWatched: ((Bool) async -> Bool)? = nil,
        onAddToCollection: (() -> Void)? = nil,
        onApplied: ((MediaItemUserState) -> Void)? = nil
    ) -> MediaStateMenuItems? {
        let catalogTitle = userState == nil ? nil : title
        guard catalogTitle != nil || onSetWatched != nil else { return nil }

        var menu = MediaStateMenuItems(
            isWatched: isPlayed(userState),
            isFavorite: isFavorite(userState),
            inWatchlist: inWatchlist(userState),
            isNotInterested: isNotInterested(userState),
            isBook: title.map { SiloMediaType.isBookOrAudiobook($0.type) } ?? false,
            isUpdating: feedback.isUpdating,
            onAddToCollection: onAddToCollection
        )
        if let onSetWatched {
            menu.onToggleWatched = {
                self.toggleWatched(from: userState, via: .host(onSetWatched), onApplied: onApplied)
            }
        } else if let catalogTitle {
            menu.onToggleWatched = {
                self.toggleWatched(
                    from: userState,
                    via: .catalog(contentId: catalogTitle.finishedId, seriesId: seriesId,
                                  bookLibraryId: catalogTitle.finishedLibraryId(in: libraryId)),
                    onApplied: onApplied
                )
            }
        }
        if let catalogId = catalogTitle?.personalId {
            menu.onToggleFavorite = {
                self.toggleFavorite(contentId: catalogId, from: userState, onApplied: onApplied)
            }
            menu.onToggleWatchlist = {
                self.toggleWatchlist(contentId: catalogId, from: userState, onApplied: onApplied)
            }
            if offersNotInterested, Self.offersNotInterested(type: title?.type, userState) {
                menu.onToggleNotInterested = {
                    self.toggleNotInterested(contentId: catalogId, from: userState, onApplied: onApplied)
                }
            }
        }
        return menu
    }
}

#if os(tvOS)
extension View {
    /// The card's long-press menu, in the order the other platforms use. The
    /// modifier stays attached when there is nothing to offer yet, so user
    /// state arriving never remounts a focused card.
    func mediaCardMenu(
        isOpen: Binding<Bool>,
        playTitle: String? = nil,
        play: (() -> Void)? = nil,
        detailTitle: String? = nil,
        openDetail: (() -> Void)? = nil,
        removalTitle: LocalizedStringResource = .cardMenuRemoveContinueWatching,
        remove: (() -> Void)? = nil,
        locale: Locale,
        stateMenu: @escaping () -> MediaStateMenuItems?
    ) -> some View {
        tvCardMenu(isOpen: isOpen) {
            var actions: [TVCardMenuAction] = []
            if let playTitle, let play {
                actions.append(TVCardMenuAction(title: playTitle, systemImage: "play.fill", action: play))
            }
            if let detailTitle, let openDetail {
                actions.append(TVCardMenuAction(title: detailTitle, systemImage: "info.circle", action: openDetail))
            }
            actions += stateMenu()?.actions(locale: locale) ?? []
            if let remove {
                actions.append(TVCardMenuAction(
                    title: AppLanguage.string(removalTitle, locale: locale),
                    systemImage: "xmark.circle",
                    isDestructive: true,
                    action: remove
                ))
            }
            return actions
        }
    }
}
#else
extension View {
    /// A card without actions should not respond to a long press. Build its
    /// state buttons only when SwiftUI requests the menu.
    @ViewBuilder
    func mediaCardMenu<Extra: View>(
        hasStateActions: Bool,
        hasExtraActions: Bool = false,
        @ViewBuilder extra: @escaping () -> Extra = { EmptyView() },
        playTitle: String? = nil,
        play: (() -> Void)? = nil,
        detailTitle: String? = nil,
        openDetail: (() -> Void)? = nil,
        removalTitle: LocalizedStringResource = .cardMenuRemoveContinueWatching,
        remove: (() -> Void)? = nil,
        stateMenu: @escaping () -> MediaStateMenuItems?
    ) -> some View {
        if hasExtraActions || hasStateActions || (playTitle != nil && play != nil) || openDetail != nil || remove != nil {
            contextMenu {
                if let playTitle, let play {
                    Button(action: play) { Label(playTitle, systemImage: "play.fill") }
                }
                if let detailTitle, let openDetail {
                    Button(action: openDetail) { Label(detailTitle, systemImage: "info.circle") }
                }
                if let items = stateMenu() { items }
                if hasExtraActions { extra() }
                if let remove {
                    Button(role: .destructive, action: remove) {
                        Label(removalTitle, systemImage: "xmark.circle")
                    }
                }
            }
        } else {
            self
        }
    }
}
#endif
