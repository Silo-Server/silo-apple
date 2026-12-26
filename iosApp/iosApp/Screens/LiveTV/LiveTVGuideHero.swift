#if !os(tvOS)
import SwiftUI

/// The panel above the Full Guide's grid: the program the viewer picked,
/// with its picture, its facts, what follows on the channel, and the three
/// things to do about it. It opens on what the first channel shows now, so
/// the guide never starts with an empty panel.
struct LiveTVGuideHero: View {
    let channel: LiveTVChannel
    let block: LiveTVGuideBlock
    let summary: LiveTVProgramSummary?
    /// The programs after this one on the channel, soonest first.
    let following: [LiveTVGuideBlock]
    let summaries: [String: LiveTVProgramSummary]
    let store: LiveTVStore
    /// A phone: fewer lines and no list of what follows.
    let isCompact: Bool
    /// One line, so the grid below keeps its rows on a short page.
    var isOneLine = false
    let onDetails: () -> Void
    let onWatch: (LiveTVChannel) -> Void
    let onOpenInLibrary: (String) -> Void

    @Environment(\.locale) private var locale

    private var format: LiveTVFormat { store.format(locale: locale) }

    private var hasProgram: Bool { block.program != nil || block.shortProgramCount > 0 }

    var body: some View {
        if isOneLine { oneLine } else { panel }
    }

    /// Channel, title, times and Watch on one row.
    /// With the time where it fits, without it where it does not: at large
    /// text on a narrow phone the title and Watch are what must stay.
    private var oneLine: some View {
        LiveTVNow(store: store) { now in
            ViewThatFits(in: .horizontal) {
                oneLineRow(showsTime: true, now: now)
                oneLineRow(showsTime: false, now: now)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.06)))
    }

    private func oneLineRow(showsTime: Bool, now: Date) -> some View {
        HStack(spacing: 10) {
            LiveTVChannelTile(channel: channel, size: 28)
            Text(verbatim: summary?.heading ?? block.gridTitle(locale: locale)
                ?? AppLanguage.string(.tvGuideNothingScheduled, locale: locale))
                .font(.subheadline.weight(.bold))
                .marked(block.detailProgram?.mark(at: now), orElse: .shortensTitle)
                .foregroundStyle(Color.siloOnSurface)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            if showsTime, hasProgram {
                Text(verbatim: whenLabel)
                    .font(.footnote)
                    .foregroundStyle(Color.siloSecondaryText)
                    .lineLimit(1)
                    .monospacedDigit()
                    .fixedSize()
            }
            Spacer(minLength: 4)
            Button(action: onDetails) {
                Image(systemName: "info.circle")
                    .frame(minWidth: 36, minHeight: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(.tvMenuDetails))
            Button {
                onWatch(store.channel(channel.id) ?? channel)
            } label: {
                Label(AppLanguage.string(.tvMenuWatch, locale: locale),
                      systemImage: hasProgram ? "play.fill" : "clock")
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 12)
                    .frame(minHeight: 32)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.black)
            .background(Capsule().fill(Color.siloOnSurface))
            .accessibilityLabel(Text(.tvChannelWatch(channel.displayName)))
        }
    }

    private var panel: some View {
        LiveTVNow(store: store) { now in
            let isNow = hasProgram && block.start <= now && block.end > now
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: isCompact ? 8 : 10) {
                    topLine(isNow: isNow)
                    Text(verbatim: summary?.heading ?? block.gridTitle(locale: locale)
                        ?? AppLanguage.string(.tvGuideNothingScheduled, locale: locale))
                        .font(isCompact ? .title3.bold() : .title.bold())
                        .marked(block.detailProgram?.mark(at: now))
                        .foregroundStyle(Color.siloOnSurface)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    facts
                    if let overview = summary?.overview, !overview.isEmpty {
                        Text(verbatim: overview)
                            .font(isCompact ? .footnote : .subheadline)
                            .foregroundStyle(Color.siloOnSurface.opacity(0.85))
                            .lineLimit(isCompact ? 2 : 3)
                    } else if !hasProgram {
                        Text(block.start <= now && now < block.end && following.isEmpty
                            ? LocalizedStringResource.tvPlayerNothingPlayingBody : .tvDetailNothingScheduledBody)
                            .font(.subheadline)
                            .foregroundStyle(Color.siloSecondaryText)
                    }
                    if isNow {
                        progress(now: now)
                    }
                    actions
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !isCompact, !following.isEmpty {
                    upNext
                        .frame(width: 270)
                }
            }
            .padding(isCompact ? 14 : 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { backdrop }
            .clipShape(RoundedRectangle(cornerRadius: SiloTheme.cardCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: SiloTheme.cardCornerRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
            )
        }
    }

    /// The program's picture, dimmed so the words on it read on any image.
    private var backdrop: some View {
        ZStack {
            Color.white.opacity(0.05)
            if let url = summary?.backdropUrl?.liveTVNonblank ?? block.detailProgram?.imageUrl?.liveTVNonblank {
                GeometryReader { geo in
                    AsyncImageView(
                        url: url, thumbhash: summary?.backdropThumbhash,
                        targetSize: geo.size, placeholderSymbol: nil
                    )
                }
                LinearGradient(
                    colors: [.black.opacity(0.88), .black.opacity(0.62)],
                    startPoint: .leading, endPoint: .trailing
                )
            }
        }
        .accessibilityHidden(true)
    }

    private func topLine(isNow: Bool) -> some View {
        HStack(spacing: 8) {
            if isNow {
                Text(.tvGuideOnNow)
                    .font(.caption2.weight(.bold))
                    .textCase(.uppercase)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.red))
            }
            LiveTVChannelTile(channel: channel, size: 24)
            Text(verbatim: channel.displayName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.siloOnSurface)
                .lineLimit(1)
            if hasProgram {
                Text(verbatim: whenLabel)
                    .font(.subheadline)
                    .foregroundStyle(Color.siloSecondaryText)
                    .lineLimit(1)
                    .monospacedDigit()
                    .layoutPriority(1)
            }
        }
    }

    private var whenLabel: String { block.whenLabel(format: format, now: store.serverNow) }

    @ViewBuilder
    private var facts: some View {
        let episodeLine = block.shortProgramCount == 0 ? block.program.flatMap(format.episodeLine) : nil
        let rating = [summary?.contentRating, block.program?.rating].compactMap { $0 }.first { !$0.isEmpty }
        let genres = summary?.type == "episode" ? [] : Array((summary?.genres ?? []).prefix(isCompact ? 1 : 3))
        VStack(alignment: .leading, spacing: 6) {
            if let episodeLine {
                Text(verbatim: episodeLine)
                    .font(.subheadline)
                    .foregroundStyle(Color.siloSecondaryText)
                    .lineLimit(1)
            }
            if rating != nil || !genres.isEmpty || summary?.year != nil || summary?.runtime != nil {
                HStack(spacing: 6) {
                    ForEach(genres, id: \.self) { LiveTVChip(text: $0) }
                    if let year = summary?.year { LiveTVChip(text: String(year)) }
                    if let rating { LiveTVChip(text: rating, isStrong: true) }
                    if let minutes = summary?.runtime { LiveTVChip(text: format.duration(minutes: minutes)) }
                }
            }
        }
    }

    private func progress(now: Date) -> some View {
        let shown = block.shownRange
        return HStack(spacing: 10) {
            ProgressView(value: liveTVProgress(start: shown.start, end: shown.end, now: now))
                .tint(channel.accentColor)
                .frame(maxWidth: 360)
                .accessibilityHidden(true)
            Text(.tvProgressTimeLeft(format.duration(minutes: liveTVMinutesLeft(until: shown.end, at: now))))
                .font(.caption)
                .foregroundStyle(Color.siloSecondaryText)
                .monospacedDigit()
        }
    }

    private var actions: some View {
        let current = store.channel(channel.id) ?? channel
        return HStack(spacing: 10) {
            Button {
                onWatch(current)
            } label: {
                Label(AppLanguage.string(.tvMenuWatch, locale: locale),
                      systemImage: hasProgram ? "play.fill" : "clock")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16)
                    .frame(minHeight: 40)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.black)
            .background(Capsule().fill(Color.siloOnSurface))
            .accessibilityLabel(Text(.tvChannelWatch(current.displayName)))

            Button {
                Task { await store.setFavorite(channelId: current.id, favorite: !current.favorite) }
            } label: {
                Label(AppLanguage.string(.tvDetailFavorite, locale: locale), systemImage: current.favorite ? "star.fill" : "star")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 40)
            }
            .buttonStyle(.plain)
            .foregroundStyle(current.favorite ? Color.yellow : Color.siloOnSurface)
            .background(Capsule().fill(Color.white.opacity(0.12)))
            .accessibilityLabel(Text(current.favorite ? LocalizedStringResource.tvMenuRemoveFavorite : .tvMenuAddFavorite))

            Button(action: onDetails) {
                Label(AppLanguage.string(.tvOnNowDetails, locale: locale), systemImage: "info.circle")
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 40)
            }
            .buttonStyle(.plain)
            if let contentId = block.detailProgram?.mediaItemId, summary != nil {
                Button {
                    onOpenInLibrary(contentId)
                } label: {
                    Group {
                        // A phone has room for the mark only.
                        if isCompact {
                            Image(systemName: "rectangle.stack")
                        } else {
                            Label(AppLanguage.string(.tvDetailOpenInLibrary, locale: locale), systemImage: "rectangle.stack")
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 40)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.siloOnSurface)
                .accessibilityLabel(Text(.tvDetailOpenInLibrary))
            }
        }
        .padding(.top, 2)
    }

    private var upNext: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(.tvDetailUpNext(AppLanguage.isolated(channel.displayName)))
                .font(.caption2.weight(.semibold))
                .textCase(.uppercase)
                .foregroundStyle(Color.siloSecondaryText)
                .lineLimit(1)
            ForEach(following.prefix(3)) { next in
                let nextSummary = next.detailProgram?.mediaItemId.flatMap { summaries[$0] }
                HStack(spacing: 10) {
                    LiveTVProgramArtwork(
                        url: nextSummary?.backdropUrl?.liveTVNonblank ?? next.detailProgram?.imageUrl, thumbhash: nextSummary?.backdropThumbhash, targetWidth: 64
                    )
                    .frame(width: 64, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: format.timeRange(next.shownRange.start, next.shownRange.end))
                            .font(.caption2)
                            .foregroundStyle(Color.siloSecondaryText)
                            .monospacedDigit()
                        Text(verbatim: next.gridTitle(locale: locale) ?? "")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Color.siloOnSurface)
                            .lineLimit(1)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black.opacity(0.45))
        )
    }
}

#endif
