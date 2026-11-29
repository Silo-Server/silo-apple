#if !os(tvOS)
import SwiftUI

/// Settings › Not Interested on iPhone, iPad and Mac: the titles the
/// profile keeps out of its recommendations, each with a way to put it back.
struct NotInterestedSettingsView: View {
    @State private var model = NotInterestedListModel()
    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale

    var body: some View {
        let _ = locale
        List {
            Section {
                content
            } header: {
                Text(.settingsNotInterestedDescription)
                    .textCase(nil)
                    .foregroundStyle(Color.siloSecondaryText)
            }
            .listRowBackground(Color.siloGroupedCell)
        }
        .settingsListChrome()
        .navigationTitle(Text(.settingsNotInterestedTitle))
        .siloNavigationTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
        .task { await model.loadIfNeeded() }
        #if os(iOS)
        .refreshable { await model.refresh() }
        #endif
        .notInterestedListSync(model)
        .personalStateNoticeAlert($model.notice)
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            HStack(spacing: 12) {
                ProgressView()
                Text(.settingsNotInterestedLoading)
                    .foregroundStyle(Color.siloSecondaryText)
            }
        case .failed:
            statusRow(.settingsNotInterestedLoadFailed) {
                Task { await model.retry() }
            }
        case .loaded:
            if model.items.isEmpty, !model.hasMore {
                Text(.settingsNotInterestedEmpty)
                    .foregroundStyle(Color.siloSecondaryText)
            }
            ForEach(model.items) { item in
                NotInterestedSettingsRow(
                    item: item,
                    isRestoring: model.restoring.contains(item.contentId),
                    restoreFailed: model.restoreFailedId == item.contentId,
                    open: { router.navigate(to: .itemDetail(browseItem: item)) },
                    restore: { Task { await model.restore(item) } }
                )
                .onAppear {
                    if item.contentId == model.items.last?.contentId {
                        Task { await model.loadMore() }
                    }
                }
            }
            if model.hasMore {
                if model.loadMoreFailed {
                    statusRow(.settingsNotInterestedLoadMoreFailed) {
                        Task { await model.loadMore() }
                    }
                } else {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(.settingsNotInterestedLoading)
                            .foregroundStyle(Color.siloSecondaryText)
                    }
                    // An empty page after a refresh leaves no row to appear.
                    .onAppear { Task { await model.loadMore() } }
                }
            }
        }
    }

    private func statusRow(_ message: LocalizedStringResource, retry: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Text(message)
                .foregroundStyle(Color.siloSecondaryText)
            Spacer(minLength: 12)
            Button(.commonRetry, action: retry)
                .buttonStyle(.bordered)
        }
    }
}

/// One marked title: poster, title, "year · kind". The poster and title
/// open the title; the trailing button clears the mark.
private struct NotInterestedSettingsRow: View {
    let item: BrowseItem
    let isRestoring: Bool
    let restoreFailed: Bool
    let open: () -> Void
    let restore: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: open) {
                HStack(spacing: 12) {
                    poster
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(Color.siloOnSurface)
                            .lineLimit(2)
                        Text(verbatim: item.notInterestedSubtitle)
                            .font(.footnote)
                            .foregroundStyle(Color.siloSecondaryText)
                        if restoreFailed {
                            Text(.settingsNotInterestedRestoreFailed)
                                .font(.footnote)
                                .foregroundStyle(Color.siloSecondaryText)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)

            Button(action: restore) {
                Text(.settingsNotInterestedRestore)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .buttonStyle(.bordered)
            .disabled(isRestoring)
        }
        .padding(.vertical, 2)
    }

    private var poster: some View {
        Group {
            if let url = item.posterUrl {
                AsyncImageView(
                    url: url,
                    thumbhash: item.posterThumbhash,
                    targetSize: Self.posterSize,
                    placeholderSymbol: ArtworkPlaceholderSymbol.forMediaType(item.type)
                )
            } else {
                DefaultArtwork(symbol: ArtworkPlaceholderSymbol.forMediaType(item.type))
            }
        }
        .frame(width: Self.posterSize.width, height: Self.posterSize.height)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityHidden(true)
    }

    static let posterSize = CGSize(width: 44, height: 66)
}
#endif
