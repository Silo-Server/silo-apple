#if os(tvOS)
import SwiftUI

/// Settings › Not Interested on Apple TV. Each title is a row of two native
/// focus targets: the title, which opens it, and Show in Recommendations.
/// When a row leaves while it holds focus, focus moves to the same button on
/// the row that took its place, or the one above at the end of the list, and
/// to the rail when no row is left (docs/tvos-focus.md: the one case where
/// focus moves without the person's input).
struct TVNotInterestedSettingsPane: View {
    @Bindable var model: NotInterestedListModel
    let detailFocus: FocusState<TVSettingsDetailFocus?>.Binding
    /// Whether the detail pane holds focus, as opposed to the rail.
    let ownsFocus: Bool
    let open: (BrowseItem) -> Void
    /// Moves focus after the focused row left: to the target, or back to the
    /// rail when nil.
    let moveFocus: (TVSettingsDetailFocus?) -> Void

    /// The row control focus last rested on in this pane.
    @State private var lastFocus: TVSettingsDetailFocus?

    /// Rows from the end at which the next page starts loading.
    private static let prefetchDistance = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            content
        }
        .task { await model.loadIfNeeded() }
        .notInterestedListSync(model)
        .personalStateNoticeAlert($model.notice)
        .onChange(of: detailFocus.wrappedValue) { _, focus in
            guard let focus else { return }
            lastFocus = focus
            prefetchIfNear(focus)
        }
        .onChange(of: model.items.map(\.contentId)) { old, new in
            followRemovedRow(old: old, new: new)
            // A clear or refresh can move the end of the list up to a row
            // that still has focus. No focus change will ask for that page.
            if ownsFocus, let focus = detailFocus.wrappedValue {
                prefetchIfNear(focus)
            }
        }
        .onChange(of: retryControl) { old, new in
            if let old, old != new { followRemovedRetry(old) }
        }
    }

    /// The Retry the pane shows, if any.
    private var retryControl: TVSettingsDetailFocus? {
        switch model.phase {
        case .failed: .notInterestedRetry
        case .loaded where model.hasMore && model.loadMoreFailed: .notInterestedLoadMore
        default: nil
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            TVSettingsFooter(.settingsNotInterestedLoading)
        case .failed:
            retryRow(.settingsNotInterestedLoadFailed) { Task { await model.retry() } }
                .focused(detailFocus, equals: .notInterestedRetry)
        case .loaded:
            if model.items.isEmpty, !model.hasMore {
                TVSettingsFooter(.settingsNotInterestedEmpty)
            }
            ForEach(model.items) { item in
                row(item)
            }
            if model.hasMore {
                if model.loadMoreFailed {
                    retryRow(.settingsNotInterestedLoadMoreFailed) { Task { await model.loadMore() } }
                        .focused(detailFocus, equals: .notInterestedLoadMore)
                } else {
                    TVSettingsFooter(.settingsNotInterestedLoading)
                        // An empty page after a refresh leaves no row to focus.
                        .onAppear { if model.items.isEmpty { Task { await model.loadMore() } } }
                }
            }
        }
    }

    private func row(_ item: BrowseItem) -> some View {
        HStack(spacing: 14) {
            Button { open(item) } label: {
                HStack(spacing: 20) {
                    NotInterestedPoster(item: item, size: CGSize(width: 60, height: 90), cornerRadius: 8)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: item.title)
                            .font(.system(size: 26, weight: .medium))
                            .lineLimit(1)
                        Text(verbatim: item.notInterestedSubtitle)
                            .font(.system(size: 19))
                            .opacity(0.62)
                            .lineLimit(1)
                        if model.restoreFailedId == item.contentId {
                            Text(.settingsNotInterestedRestoreFailed)
                                .font(.system(size: 19))
                                .opacity(0.8)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(TVSettingsPaneRowStyle())
            .focused(detailFocus, equals: .notInterestedOpen(item.contentId))

            // Not disabled while the clear runs: a disabled focused button
            // would throw focus somewhere else. The model ignores a repeat.
            Button { Task { await model.restore(item) } } label: {
                Text(.settingsNotInterestedRestore)
                    .font(.system(size: 22, weight: .semibold))
                    .lineLimit(1)
                    .opacity(model.restoring.contains(item.contentId) ? 0.5 : 1)
            }
            .buttonStyle(TVSettingsPaneRowStyle())
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxHeight: .infinity)
            .focused(detailFocus, equals: .notInterestedRestore(item.contentId))
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func retryRow(_ message: LocalizedStringResource, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Text(message)
                    .font(.system(size: 24))
                    .lineLimit(2)
                Spacer(minLength: 16)
                Text(.commonRetry)
                    .font(.system(size: 24, weight: .semibold))
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 20, weight: .semibold))
                    .opacity(0.7)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle())
    }

    private func prefetchIfNear(_ focus: TVSettingsDetailFocus) {
        guard model.hasMore, !model.loadMoreFailed, let id = focus.notInterestedContentId,
              let index = model.items.firstIndex(where: { $0.contentId == id }),
              index >= model.items.count - Self.prefetchDistance else { return }
        Task { await model.loadMore() }
    }

    /// The focused row left (cleared here, or by a refresh after a change
    /// elsewhere): hand focus to its neighbour before the engine guesses.
    private func followRemovedRow(old: [String], new: [String]) {
        guard ownsFocus, let lastFocus, let id = lastFocus.notInterestedContentId,
              !new.contains(id), let oldIndex = old.firstIndex(of: id) else { return }
        // Only follow when focus was still on that row.
        if let current = detailFocus.wrappedValue, current != lastFocus { return }
        let target: TVSettingsDetailFocus?
        if new.isEmpty {
            target = model.hasMore && model.loadMoreFailed ? .notInterestedLoadMore : nil
        } else {
            let neighbour = new[min(oldIndex, new.count - 1)]
            target = lastFocus.isNotInterestedRestore ? .notInterestedRestore(neighbour) : .notInterestedOpen(neighbour)
        }
        self.lastFocus = target
        moveFocus(target)
    }

    /// The focused Retry gave way to a row that can't take focus (loading,
    /// or the end of the list): hand focus to the last row, or to the rail
    /// when no row is left.
    private func followRemovedRetry(_ control: TVSettingsDetailFocus) {
        guard ownsFocus, lastFocus == control else { return }
        if let current = detailFocus.wrappedValue, current != control { return }
        let target = model.items.last.map { TVSettingsDetailFocus.notInterestedOpen($0.contentId) }
        lastFocus = target
        moveFocus(target)
    }
}

extension TVSettingsDetailFocus {
    /// The title a Not interested row control belongs to.
    var notInterestedContentId: String? {
        switch self {
        case .notInterestedOpen(let id), .notInterestedRestore(let id): id
        default: nil
        }
    }

    var isNotInterestedRestore: Bool {
        if case .notInterestedRestore = self { true } else { false }
    }
}
#endif
