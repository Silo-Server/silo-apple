#if !os(tvOS)
import SwiftUI

/// Horizontal scroll of season chips for the phone series detail page.
/// Selected = filled white capsule with dark text; unselected =
/// outlined transparent capsule. The Mac shows each season as a poster card
/// with its season number and episode count, the selected one outlined. Missing
/// and upcoming seasons (`entries`) show as pills on every platform.
struct PhoneSeasonChips: View {
    let seasons: [Season]
    let selected: Season?
    let onSelect: (Season) -> Void
    var onSetWatched: ((Season, Bool) -> Void)? = nil
    var isUpdatingWatched = false
    /// The picker's entries with missing and upcoming seasons among the
    /// library's; nil lists `seasons` alone.
    var entries: [SeasonPickerEntry]? = nil
    /// Unfolds or folds a run of missing seasons, by the id of its run or
    /// Fold entry.
    var onToggleRun: ((String) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.metadataSeries) private var metadataSeries
    @Environment(\.browseLibraryId) private var metadataLibrary
    #endif
    @Environment(\.locale) private var locale
    /// Under a centred column the chips centre too, while they fit.
    @Environment(\.detailUsesCenteredColumn) private var centersChips
    @State private var visibleWidth: CGFloat = 0
    /// Keeps the chips where they were tapped while the page above them
    /// changes for the new season.
    @Environment(\.detailScrollAnchor) private var scrollAnchor

    private var pickerEntries: [SeasonPickerEntry] {
        entries ?? seasons.map { .season($0) }
    }

    /// The selected season's entry: its own, or its run's while folded.
    private var selectedEntryId: String? {
        EpisodeGapRules.selectedEntryId(in: pickerEntries, seasonId: selected?.id)
    }

    var scrollSelection: SeasonPickerScrollSelection {
        SeasonPickerScrollSelection(seasonId: selected?.id, entries: pickerEntries)
    }

    var body: some View {
        let selectedEntryId = selectedEntryId
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: Self.itemAlignment, spacing: Self.itemSpacing) {
                    ForEach(pickerEntries) { entry in
                        switch entry {
                        case .season(let season):
                            #if os(macOS)
                            posterCard(for: season)
                                .id(season.id)
                            #else
                            chip(for: season)
                                .id(season.id)
                            #endif
                        default:
                            gapChip(for: entry, isSelected: entry.id == selectedEntryId, proxy: proxy)
                                .id(entry.id)
                        }
                    }
                }
                .padding(.horizontal, SiloTheme.safePadding)
                .padding(.vertical, 4)
                .frame(minWidth: centersChips ? visibleWidth : 0)
                .mouseDragScrolling()
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                // Down, so the centred chips never outgrow the scroll view.
                proxy.size.width.rounded(.down)
            } action: { width in
                guard centersChips, width != visibleWidth else { return }
                visibleWidth = width
            }
            .detailScrollAnchorTarget()
            .onAppear {
                scrollToSelection(selectedEntryId, using: proxy, animated: false)
            }
            .onChange(of: scrollSelection) { old, new in
                scrollToSelection(selectedEntryId, using: proxy, animated: old.seasonId != new.seasonId && !reduceMotion)
            }
        }
    }

    private func select(_ season: Season) {
        scrollAnchor?.hold()
        onSelect(season)
    }

    private func toggleRun(_ id: String) {
        scrollAnchor?.hold()
        onToggleRun?(id)
    }

    private func scrollToSelection(
        _ id: String?,
        using proxy: ScrollViewProxy,
        animated: Bool
    ) {
        guard let id else { return }
        if animated {
            withAnimation(.easeOut(duration: SiloTheme.fastDuration)) {
                proxy.scrollTo(id, anchor: .center)
            }
        } else {
            proxy.scrollTo(id, anchor: .center)
        }
    }

    /// Poster cards share a top edge; chips keep their centred default.
    private static var itemAlignment: VerticalAlignment {
        #if os(macOS)
        .top
        #else
        .center
        #endif
    }

    private static var itemSpacing: CGFloat {
        #if os(macOS)
        SiloTheme.spacing
        #else
        8
        #endif
    }

    @ViewBuilder
    private func watchedMenu(for season: Season) -> some View {
        if let onSetWatched {
            Button {
                onSetWatched(season, !(season.userData?.played ?? false))
            } label: {
                Label {
                    Text(season.userData?.played == true ? .detailMoreMarkSeasonUnwatched : .detailMoreMarkSeasonWatched)
                } icon: {
                    Image(systemName: season.userData?.played == true ? "circle" : "checkmark.circle")
                }
            }
            .disabled(isUpdatingWatched || season.episodeCount == 0)
        }
        #if os(iOS)
        if let metadataSeries {
            MetadataManageMenu(target: .from(season: season,
                                              seriesDetail: metadataSeries, libraryId: metadataLibrary, locale: locale))
        }
        #endif
    }

    #if os(macOS)
    private enum MacSeasonMetrics {
        /// Width of a season's poster card on a series detail page.
        static let cardWidth: CGFloat = 130
        /// Outline around the selected season card.
        static let selectionRingWidth: CGFloat = 2
        /// Dimming of the seasons that are not selected.
        static let unselectedOpacity: Double = 0.75
    }

    private func posterCard(for season: Season) -> some View {
        let isSelected = selected?.id == season.id
        let width = MacSeasonMetrics.cardWidth
        let size = CGSize(width: width, height: width * 1.5)
        let shape = RoundedRectangle(cornerRadius: SiloTheme.cornerRadius, style: .continuous)
        return Button {
            select(season)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Group {
                    if let url = season.posterUrl, !url.isEmpty {
                        AsyncImageView(
                            url: url,
                            thumbhash: season.posterThumbhash,
                            targetSize: size,
                            contentMode: .fill
                        )
                    } else {
                        Color.siloSurfaceElevated
                            .overlay {
                                Image(systemName: "tv")
                                    .font(.title2)
                                    .foregroundStyle(Color.siloSecondaryText)
                            }
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(
                        isSelected ? Color.siloPrimary : Color.clear,
                        lineWidth: MacSeasonMetrics.selectionRingWidth
                    )
                }
                .overlay(alignment: .topTrailing) {
                    if season.userData?.played == true {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white, .black.opacity(0.8))
                            .shadow(color: .black.opacity(0.5), radius: 3)
                            .padding(6)
                            .accessibilityHidden(true)
                    }
                }

                Text(season.displayName(locale: locale))
                    .font(.siloCardTitle)
                    .foregroundStyle(Color.siloOnSurface)
                    .lineLimit(1)
                Text(.detailEpisodeCount(count: season.episodeCount, LocaleFormat.integer(season.episodeCount)))
                    .font(.siloCardMetadata)
                    .foregroundStyle(Color.siloSecondaryText)
                    .lineLimit(1)
            }
            .frame(width: size.width, alignment: .leading)
            .opacity(isSelected ? 1 : MacSeasonMetrics.unselectedOpacity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.siloFlat)
        .accessibilityLabel(season.displayName(locale: locale))
        .accessibilityValue(season.userData?.played == true ? Text(.detailWatched) : Text(verbatim: ""))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu { watchedMenu(for: season) }
    }
    #endif

    private func chip(for season: Season) -> some View {
        let isSelected = selected?.id == season.id
        return Button {
            select(season)
        } label: {
            Text(season.displayName(locale: locale))
                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu { watchedMenu(for: season) }
        .foregroundStyle(isSelected ? Color.black : Color.white)
        .background(
            Group {
                if isSelected {
                    Capsule().fill(Color.white)
                } else {
                    Capsule()
                        .fill(Color.white.opacity(0.06))
                        .overlay(
                            Capsule().stroke(Color.white.opacity(0.25), lineWidth: 1)
                        )
                }
            }
            .padding(.vertical, 4)
        )
        .buttonStyle(.plain)
    }

    /// A missing or upcoming season, a folded run of missing seasons, or a
    /// Fold entry of an unfolded run.
    @ViewBuilder
    private func gapChip(for entry: SeasonPickerEntry, isSelected: Bool, proxy: ScrollViewProxy) -> some View {
        if let kind = SeasonGapPillKind(entry), let text = entry.gapPillText(locale: locale) {
            Button {
                activate(entry, proxy: proxy)
            } label: {
                SeasonGapPillLabel(
                    kind: kind,
                    title: text.title,
                    date: text.date,
                    isFilled: isSelected
                )
                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .foregroundStyle(isSelected ? Color.black : Color.white)
            .background(SeasonGapPillBackground(kind: kind, isFilled: isSelected).padding(.vertical, 4))
            .buttonStyle(.plain)
            .accessibilityLabel(text.accessibilityLabel)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }

    private func activate(_ entry: SeasonPickerEntry, proxy: ScrollViewProxy) {
        switch entry {
        case .unavailable(let season):
            select(Season(unavailable: season))
        case .run(let run):
            toggleRun(run.id)
        case .fold(let run, let atEnd):
            toggleRun(atEnd ? run.endId : run.id)
            // The end Fold entry goes away with the run; bring its pill back.
            if atEnd {
                DispatchQueue.main.async {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: SiloTheme.fastDuration)) {
                        proxy.scrollTo(run.id, anchor: .center)
                    }
                }
            }
        case .season:
            break
        }
    }
}
#endif
