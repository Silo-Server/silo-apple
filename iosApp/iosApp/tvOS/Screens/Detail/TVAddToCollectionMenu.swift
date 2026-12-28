#if os(tvOS)
import SwiftUI

/// The More menu's Add to Collection submenu, shared by the movie and series
/// pages: its rows, the load when the menu opens, its row actions, and the
/// alert for a change the server refused.
@MainActor
enum TVAddToCollectionMenu {
    /// The submenu entry, with rows for `model`'s state.
    static func item(model: AddToCollectionModel?, locale: Locale) -> TVActionPopoverItem {
        let emptyHint: String? = {
            guard let model, model.hasLoaded, model.errorMessage == nil, model.entries.isEmpty else { return nil }
            return AppLanguage.string(.collectionsAddToEmptyTv, locale: locale)
        }()
        return TVActionPopoverItem(
            id: "add-to-collection-submenu",
            title: AppLanguage.string(.collectionsAddToTitle, locale: locale),
            detail: emptyHint,
            systemImage: "folder.badge.plus",
            children: rows(model: model, locale: locale)
        )
    }

    /// The model for `contentId`, created and loaded the first time, and
    /// reloaded on a later open while nothing is changing.
    static func open(_ model: AddToCollectionModel?, contentId: String) -> AddToCollectionModel {
        guard let model, model.contentId == contentId else {
            let model = AddToCollectionModel(contentId: contentId)
            Task { await model.load() }
            return model
        }
        if !model.isLoading, !model.isCreating, model.busyCollectionIds.isEmpty {
            Task { await model.load() }
        }
        return model
    }

    /// Acts on a submenu row. False when `item` isn't one of them.
    static func handle(_ item: TVActionPopoverItem, model: AddToCollectionModel?) -> Bool {
        guard item.id.hasPrefix(rowPrefix) else { return false }
        switch item.id {
        case closeID:
            break
        case retryID:
            if let model { Task { await model.load() } }
        default:
            let collectionId = String(item.id.dropFirst(rowPrefix.count))
            if let model { Task { await model.startToggle(collectionId: collectionId).value } }
        }
        return true
    }

    private static let rowPrefix = "col:"
    private static let loadingID = "col:loading"
    private static let retryID = "col:retry"
    private static let closeID = "col:close"

    private static func rows(model: AddToCollectionModel?, locale: Locale) -> [TVActionPopoverItem] {
        let loading = TVActionPopoverItem(
            id: loadingID,
            title: AppLanguage.string(.collectionsAddToLoading, locale: locale),
            isEnabled: false
        )
        let retry = TVActionPopoverItem(
            id: retryID,
            title: AppLanguage.string(.commonRetry, locale: locale),
            systemImage: "arrow.clockwise"
        )
        guard let model, !(model.isLoading && !model.hasLoaded) else { return [loading] }
        if !model.hasLoaded {
            let error = (model.loadErrorMessage ?? model.errorMessage).map {
                TVActionPopoverItem(id: "col:error", title: $0, isEnabled: false)
            }
            return [error, retry].compactMap { $0 }
        }
        if model.entries.isEmpty {
            return [
                TVActionPopoverItem(
                    id: "col:empty",
                    title: AppLanguage.string(.collectionsAddToEmptyTv, locale: locale),
                    isEnabled: false
                ),
                TVActionPopoverItem(
                    id: closeID,
                    title: AppLanguage.string(.commonBack, locale: locale),
                    systemImage: "chevron.backward",
                    navigatesBack: true
                ),
            ]
        }
        var rows = model.entries.map { entry in
            let isUnconfirmed = model.unconfirmedCollectionIds.contains(entry.id)
            return TVActionPopoverItem(
                id: rowPrefix + entry.id,
                title: entry.collection.name,
                detail: entry.itemCount.map { count in
                    AppLanguage.string(
                        .collectionsItemCount(count: count, LocaleFormat.groupedCount(count, locale: locale)),
                        locale: locale
                    )
                },
                systemImage: isUnconfirmed
                    ? "exclamationmark.triangle"
                    : (entry.containsItem == nil ? "folder.badge.plus" : "folder"),
                isSelected: !isUnconfirmed && entry.containsItem == true,
                isEnabled: !model.busyCollectionIds.contains(entry.id) && !isUnconfirmed
            )
        }
        if !model.unconfirmedCollectionIds.isEmpty && !model.isLoading {
            rows.insert(retry, at: 0)
        }
        return rows
    }
}

extension View {
    /// Reports an add or remove the server refused.
    func tvAddToCollectionErrorAlert(_ model: AddToCollectionModel?) -> some View {
        alert(
            Text(.homeUpdateFailedTitle),
            isPresented: Binding(
                get: { model?.errorMessage != nil && model?.hasMutationError == true },
                set: { if !$0 { model?.clearError() } }
            )
        ) {
            Button(.homeUpdateFailedOk, role: .cancel) {}
        } message: {
            if let error = model?.errorMessage {
                Text(verbatim: error)
            }
        }
    }
}
#endif
