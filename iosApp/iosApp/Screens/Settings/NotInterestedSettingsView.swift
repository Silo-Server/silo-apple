#if !os(tvOS)
import SwiftUI

/// Settings › General › Not Interested on iPhone, iPad and Mac: the titles
/// the profile keeps out of its recommendations, each with a way to put it
/// back.
struct NotInterestedSettingsView: View {
    @State private var model = NotInterestedListModel()
    @State private var listRevision: UInt64 = 0
    @Environment(AppRouter.self) private var router
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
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
        List {
            Section {
                if let items = model.items {
                    if items.isEmpty {
                        Text(.settingsNotInterestedEmpty)
                            .foregroundStyle(Color.siloSecondaryText)
                    }
                    ForEach(items) { row($0) }
                } else {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(.settingsNotInterestedLoading)
                            .foregroundStyle(Color.siloSecondaryText)
                    }
                }
            } header: {
                Text(.settingsNotInterestedDescription)
                    .settingsFooterStyle()
                    .font(.subheadline.weight(.regular))
                    .textCase(nil)
            }
            .listRowBackground(Color.siloGroupedCell)
        }
        .settingsListChrome()
        #if os(iOS)
        .refreshable { await model.load() }
        #endif
    }

    private func row(_ item: BrowseItem) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Button { open(item) } label: {
                HStack(spacing: 12) {
                    AsyncImageView(
                        url: item.posterUrl ?? "",
                        thumbhash: item.posterThumbhash,
                        targetSize: CGSize(width: 44, height: 66),
                        placeholderSymbol: ArtworkPlaceholderSymbol.forMediaType(item.type)
                    )
                    .frame(width: 44, height: 66)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(Color.siloOnSurface)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        Text(model.subtitle(for: item))
                            .font(.footnote)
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

            Button { Task { await model.restore(item) } } label: {
                Text(.settingsNotInterestedRestore)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .multilineTextAlignment(.center)
            }
            .buttonStyle(.bordered)
            .accessibilityValue(Text(verbatim: item.title))
            .disabled(model.restoring.contains(item.contentId))
        }
        .padding(.vertical, 2)
    }

    private func open(_ item: BrowseItem) {
        #if os(macOS)
        openWindow(id: SiloApp.macMainWindowID)
        #endif
        router.navigate(to: .itemDetail(browseItem: item))
    }
}
#endif
