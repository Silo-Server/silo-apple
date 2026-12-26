#if os(tvOS)
import SwiftUI

/// Settings › General › Not Interested on Apple TV: the titles the profile
/// keeps out of its recommendations. Each carries its mark, a filled
/// thumbs-down; pressing that clears it.
///
/// Focus (`docs/tvos-focus.md`): a native graph of two columns, the title and
/// its mark, so Up and Down stay in the column. Focus moves by itself only
/// when the focused row leaves: to the same button on the row that takes its
/// place.
struct TVNotInterestedView: View {
    @State private var model = NotInterestedListModel()
    @State private var listRevision: UInt64 = 0
    @FocusState private var focused: Target?
    /// Where focus last rested. `focused` is nil while a title's page covers
    /// the list, and that page can clear the title it was opened from.
    @State private var lastFocused: Target?
    /// Where focus goes after its row left, while that is being claimed.
    @State private var replacement: Target?
    @State private var isOnScreen = false
    @Environment(AppRouter.self) private var router
    @Environment(\.locale) private var locale

    private enum Target: Hashable {
        case title(String)
        case restore(String)

        var contentId: String {
            switch self {
            case .title(let id), .restore(let id): id
            }
        }

        func on(_ id: String) -> Target {
            if case .title = self { .title(id) } else { .restore(id) }
        }
    }

    var body: some View {
        let _ = locale
        VStack(alignment: .leading, spacing: 18) {
            header

            if let error = model.error {
                ErrorView(state: error, onRetry: { Task { await model.load() } }, primaryFocusRequest: 1)
            } else if let items = model.items, !items.isEmpty {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 8) {
                        ForEach(items) { row($0) }
                    }
                    .padding(.bottom, 64)
                }
                .contentMargins(.horizontal, 18, for: .scrollContent)
                .scrollClipDisabled()
            } else {
                placeholder(model.items == nil ? .settingsNotInterestedLoading : .settingsNotInterestedEmpty)
            }
        }
        .frame(maxWidth: 1240, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .safeAreaPadding(.horizontal, SiloTheme.Skyline.safeAreaX)
        .safeAreaPadding(.top, 64)
        .background(SettingsBackdrop())
        // The title's own page can change the mark while this list stays
        // mounted behind it.
        .onReceive(NotificationCenter.default.publisher(for: .homeSectionsShouldRefresh)) { _ in
            listRevision = ResponseCache.shared.invalidationToken(for: CacheKey.notInterested)
        }
        .task(id: listRevision) { await model.load() }
        .onAppear { isOnScreen = true }
        .onDisappear { isOnScreen = false }
        .task(id: isOnScreen ? replacement : nil) { await claimReplacement() }
        .onChange(of: focused) { _, target in
            if let target { lastFocused = target }
        }
        .onChange(of: model.items?.map(\.contentId) ?? []) { old, new in
            followRemovedRow(old: old, new: new)
        }
        .personalStateNoticeAlert($model.notice)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(.settingsNotInterestedTitle)
                .font(.system(size: 42, weight: .bold))
                .foregroundStyle(Color.siloOnSurface)
            Text(.settingsNotInterestedDescription)
                .font(.system(size: 20))
                .foregroundStyle(Color.siloSecondaryText)
        }
        .padding(.horizontal, 42)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private func placeholder(_ text: LocalizedStringResource) -> some View {
        Text(text)
            .font(.system(size: 26))
            .foregroundStyle(Color.siloSecondaryText)
            .padding(.horizontal, 42)
            .tvPageFocusOwner(focusRequest: 0, isTopMenuFocused: false,
                              accessibilityLabel: AppLanguage.string(text, locale: locale), onMoveUp: nil)
    }

    private func row(_ item: BrowseItem) -> some View {
        HStack(spacing: 14) {
            Button { router.navigate(to: .itemDetail(browseItem: item)) } label: {
                HStack(spacing: 20) {
                    AsyncImageView(
                        url: item.posterUrl ?? "",
                        thumbhash: item.posterThumbhash,
                        targetSize: CGSize(width: 72, height: 108),
                        placeholderSymbol: ArtworkPlaceholderSymbol.forMediaType(item.type)
                    )
                    .frame(width: 72, height: 108)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: item.title)
                            .font(.system(size: 26, weight: .medium))
                            .lineLimit(1)
                        Text(subtitle(for: item))
                            .font(.system(size: 19))
                            .opacity(0.62)
                            .lineLimit(1)
                    }
                }
            }
            .buttonStyle(TVSettingsPaneRowStyle())
            .focused($focused, equals: .title(item.contentId))

            // Not disabled while the clear runs: that would drop its focus.
            // The model ignores a second press.
            Button { Task { await model.restore(item) } } label: {
                Image(systemName: model.restoring.contains(item.contentId) ? "hand.thumbsup.fill" : "hand.thumbsdown.fill")
                    .font(.system(size: 32))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 56)
                    .frame(maxHeight: .infinity)
            }
            .buttonStyle(TVSettingsPaneRowStyle())
            .accessibilityLabel(Text(.settingsNotInterestedRestore))
            .accessibilityValue(Text(verbatim: item.title))
            .fixedSize(horizontal: true, vertical: false)
            .focused($focused, equals: .restore(item.contentId))
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// While the mark has focus, the line under the title says what pressing
    /// it does. A failure to clear it takes that line first.
    private func subtitle(for item: BrowseItem) -> LocalizedStringResource {
        focused == .restore(item.contentId) && model.failedId != item.contentId
            ? .settingsNotInterestedRestore : model.subtitle(for: item)
    }

    private func followRemovedRow(old: [String], new: [String]) {
        guard let last = lastFocused, focused == nil || focused == last,
              !new.contains(last.contentId), let index = old.firstIndex(of: last.contentId),
              let next = old[index...].first(where: Set(new).contains) ?? new.last else { return }
        lastFocused = last.on(next)
        replacement = lastFocused
        // Claimed from under a title's page, it would pull focus off that page.
        if isOnScreen { focused = lastFocused }
    }

    /// tvOS drops a claim made while a title's page is closing, or moves
    /// focus elsewhere itself, so check that it held and claim it again.
    /// After the first two tries another focused row is the viewer's own move.
    private func claimReplacement() async {
        guard isOnScreen, let target = replacement else { return }
        for attempt in 0..<10 {
            if attempt > 1, focused != nil { break }
            focused = target
            try? await Task.sleep(for: .milliseconds(80))
            if Task.isCancelled { return }
            if focused == target { break }
        }
        replacement = nil
    }
}
#endif
