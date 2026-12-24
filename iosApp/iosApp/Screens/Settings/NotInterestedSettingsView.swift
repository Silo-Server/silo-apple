#if !os(tvOS)
import SwiftUI

/// Settings › General › Not Interested on iPhone, iPad and Mac: the titles
/// the profile keeps out of its recommendations. Each carries its mark, a
/// filled thumbs-down; pressing that clears it.
struct NotInterestedSettingsView: View {
    @State private var model = NotInterestedListModel()
    @State private var listRevision: UInt64 = 0
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        let _ = locale
        Group {
            if let error = model.error {
                // Without `dismiss`, Go Back in the Mac's Settings window
                // would act on the main window.
                ErrorView(state: error, onRetry: { Task { await model.load() } }, onGoBack: { dismiss() })
                    .background { SettingsBackdrop() }
            } else {
                list
            }
        }
        .settingsPage(title: .settingsNotInterestedTitle)
        .siloNavigationTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
        // The title's own page can change the mark while this list stays
        // mounted behind it.
        .onReceive(NotificationCenter.default.publisher(for: .homeSectionsShouldRefresh)) { _ in
            listRevision = ResponseCache.shared.invalidationToken(for: CacheKey.notInterested)
        }
        .task(id: listRevision) { await model.load() }
        .personalStateNoticeAlert($model.notice)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            List {
                // One section, with the text as a row: a header has its own
                // inset on iPad and wouldn't line up with the posters.
                Section {
                    Text(.settingsNotInterestedDescription)
                        .settingsFooterStyle()
                        .font(.subheadline)
                        .modifier(PageRowInsets())
                    if let items = model.items {
                        if items.isEmpty {
                            Text(.settingsNotInterestedEmpty)
                                .foregroundStyle(Color.siloSecondaryText)
                                .modifier(PageRowInsets())
                        }
                        ForEach(items) { row($0).id($0.contentId) }
                    } else {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text(.settingsNotInterestedLoading)
                                .foregroundStyle(Color.siloSecondaryText)
                        }
                        .modifier(PageRowInsets())
                    }
                }
                // The posters sit on the page itself, not in a settings card.
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
            .settingsListChrome()
            .animation(reduceMotion ? nil : .default, value: model.items?.map(\.contentId))
            #if os(iOS)
            // The text starts where a section header would.
            .contentMargins(.top, 8, for: .scrollContent)
            .refreshable { await model.load() }
            #endif
            .undoToast(toast) {
                Task {
                    guard let id = await model.undoRestore() else { return }
                    withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(id, anchor: .center) }
                }
            } onTimeout: { model.dismissUndo(id: $0) }
        }
    }

    /// Waits for an alert to close, so a second try at Undo gets its full time.
    private var toast: UndoToastContent? {
        guard model.notice == nil, let undoable = model.undoable else { return nil }
        return UndoToastContent(
            id: undoable.id,
            message: AppLanguage.string(.settingsNotInterestedRestored, locale: locale),
            actionTitle: AppLanguage.string(.detailRatingUndo, locale: locale)
        )
    }

    private func row(_ item: BrowseItem) -> some View {
        HStack(spacing: 8) {
            Button { open(item) } label: {
                HStack(spacing: 16) {
                    AsyncImageView(
                        url: item.posterUrl ?? "",
                        thumbhash: item.posterThumbhash,
                        targetSize: CGSize(width: 60, height: 90),
                        placeholderSymbol: ArtworkPlaceholderSymbol.forMediaType(item.type)
                    )
                    .frame(width: 60, height: 90)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: item.title)
                            .font(.headline)
                            .foregroundStyle(Color.siloOnSurface)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        Text(model.subtitle(for: item))
                            .font(.subheadline)
                            .foregroundStyle(Color.siloSecondaryText)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            #if os(macOS)
            .disabled(router.isPlayerOnScreen)
            #endif
            .accessibilityElement(children: .combine)

            restoreButton(item)
        }
        .modifier(PageRowInsets())
    }

    /// The mark itself. It turns to a thumbs-up while the server clears it.
    private func restoreButton(_ item: BrowseItem) -> some View {
        let isRestoring = model.restoring.contains(item.contentId)
        return Button { Task { await model.restore(item) } } label: {
            Image(systemName: isRestoring ? "hand.thumbsup.fill" : "hand.thumbsdown.fill")
                .font(.system(size: 20))
                .foregroundStyle(Color.siloOnSurface)
                .contentTransition(.symbolEffect(.replace))
                .animation(reduceMotion ? nil : .default, value: isRestoring)
                // Its edge lines up with the page text above.
                .frame(width: 44, height: 44, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(.settingsNotInterestedRestore))
        .accessibilityValue(Text(verbatim: item.title))
        .accessibilityIdentifier("settings.notInterested.restore.\(item.contentId)")
        #if os(macOS)
        .help(Text(.settingsNotInterestedRestore))
        #endif
        .disabled(isRestoring)
    }

    private func open(_ item: BrowseItem) {
        #if os(macOS)
        openWindow(id: SiloApp.macMainWindowID)
        #endif
        router.navigate(to: .itemDetail(browseItem: item))
    }
}

/// Keeps the posters 16 points apart: settings rows sit further apart than
/// that on iPhone and iPad, and closer on the Mac.
private struct PageRowInsets: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        content.listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        #else
        content.padding(.vertical, 4)
        #endif
    }
}
#endif
