import SwiftUI

#if os(tvOS)
extension LiveTVFormat {
    /// Keep the same order on Home, On Now, the guide and program details.
    /// `airDate` is the day an episode first aired, where it has been read.
    func tvCardFacts(_ card: LiveTVOnNowCard, expanded: Bool = false, airDate: String? = nil) -> String? {
        // Guide providers can supply an episode title without numbering.
        let subtitle = card.episode == nil ? card.block?.detailProgram?.subtitle : nil
        let aired = airDate.flatMap { DetailDateFormatting.longDate($0, locale: locale) }
            .map { AppLanguage.string(.homeAiredOn($0), locale: locale) }
        let line = secondLine(card, beside: expanded ? card.block?.detailProgram?.programKind : nil, showsYear: aired == nil)
        var parts = [subtitle, line, card.rating].compactMap { $0?.liveTVNonblank }
        if expanded {
            if let runtime = card.runtimeMinutes { parts.append(duration(minutes: runtime)) }
        }
        if let aired { parts.append(aired) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ") // i18n-ignore: punctuation between program facts
    }
}

/// The program's kind and facts on one line, in the guide's header.
struct TVLiveTVFacts: View {
    let card: LiveTVOnNowCard
    let format: LiveTVFormat
    /// The day an episode first aired, where it has been read.
    var airDate: String?

    var body: some View {
        let kind = card.block?.detailProgram?.programKind
        let facts = format.tvCardFacts(card, expanded: true, airDate: airDate)
        if kind != nil || facts != nil {
            HStack(spacing: 18) {
                if let kind { LiveTVKindLabel(kind: kind).layoutPriority(1) }
                if let facts { Text(verbatim: facts) }
            }
            .lineLimit(1)
        }
    }
}
#endif

/// The artwork is the play target. On TV the whole card has one focus stop.
/// The phone adds separate touch targets for the star and program details.
struct LiveTVOnNowTile: View {
    let card: LiveTVOnNowCard
    let format: LiveTVFormat
    let now: Date
    let playing: Bool
    var focused = false
    var homeRow = false

    #if os(tvOS)
    private let nextLineLimit = 1
    private let inset: CGFloat = 8
    private let corner: CGFloat = 20
    private let mark: CGFloat = 30
    private let badgeFont: Font = .system(size: 23, weight: .bold)
    private let titleFont: Font = .system(size: 27, weight: .bold)
    private let metadataFont: Font = .system(size: 23, weight: .medium)
    private let playSize: CGFloat = 50
    private let barHeight: CGFloat = 6
    #else
    private let nextLineLimit = 2
    private let inset: CGFloat = 7
    private let corner: CGFloat = 13
    private let mark: CGFloat = 21
    private let badgeFont: Font = .caption2.bold()
    private let titleFont: Font = .subheadline.weight(.semibold)
    private let metadataFont: Font = .caption
    private let playSize: CGFloat = 28
    private let barHeight: CGFloat = 3
    #endif

    private var ink: Color { focused ? .black : .siloOnSurface }
    private var facts: String? {
        #if os(tvOS)
        format.tvCardFacts(card)
        #else
        homeRow ? nil : format.secondLine(card)
        #endif
    }

    private var heading: String {
        if card.isUnlisted { return AppLanguage.string(.tvGuideNoListings, locale: format.locale) }
        if let title = card.heading, title != card.channel.name { return title }
        if card.state == .onAir { return AppLanguage.string(.tvPlayerLive, locale: format.locale) }
        return AppLanguage.string(.tvOnNowReasonNoProgram, locale: format.locale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: inset) {
            picture
            VStack(alignment: .leading, spacing: inset * 0.55) {
                HStack(spacing: 5) {
                    LiveTVChannelTile(channel: card.channel, size: mark)
                    if let number = card.channel.number, !number.isEmpty {
                        Text(verbatim: number).monospacedDigit().foregroundStyle(ink.opacity(0.64))
                    }
                    Text(verbatim: card.channel.name).foregroundStyle(ink.opacity(0.82))
                }
                .font(metadataFont.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .frame(maxWidth: .infinity, alignment: .leading)
                #if os(iOS)
                .padding(.trailing, homeRow || card.block == nil ? 0 : 34)
                #endif
                Text(verbatim: heading)
                    .font(titleFont).marked(card.mark(at: now), orElse: homeRow ? .shortensTitle : .below).foregroundStyle(ink.opacity(card.isUnlisted ? 0.6 : 1))
                    .lineLimit(homeRow ? 1 : 2).fixedSize(horizontal: false, vertical: true)
                if let facts, !facts.isEmpty {
                    Text(verbatim: facts).font(metadataFont).foregroundStyle(ink.opacity(0.72)).lineLimit(1)
                } else if !homeRow, card.heading == card.channel.name, let start = card.start, let end = card.end {
                    Text(verbatim: format.zonedTimeRange(start, end))
                        .font(metadataFont).monospacedDigit().foregroundStyle(ink.opacity(0.72)).lineLimit(1)
                }
                #if os(iOS)
                if card.state == .nothingOn, !card.channel.isLive {
                    Text(.tvPlayerNothingPlayingBody)
                        .font(metadataFont)
                        .foregroundStyle(ink.opacity(0.72))
                        .fixedSize(horizontal: false, vertical: true)
                }
                #endif
                if let found = card.found {
                    Text(verbatim: format.upcoming(found, now: now))
                        .font(metadataFont).foregroundStyle(ink.opacity(0.8))
                        // The time ends the line, and it is what the viewer looks for.
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                } else if let next = card.upNext, next.title != card.channel.name {
                    Text(verbatim: format.upNext(next))
                        .font(metadataFont)
                        .foregroundStyle(ink.opacity(0.70))
                        .lineLimit(nextLineLimit)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 2)
        }
        .multilineTextAlignment(.leading)
        .opacity(card.channel.isUnplayable && !focused ? 0.5 : 1)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var picture: some View {
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        return Color.clear
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay { LiveTVCardImage(card: card) }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 5) {
                    if playing { Image(systemName: "waveform") }
                    if card.channel.isUnplayable {
                        Text(.tvLiveUnplayable)
                    } else if let left = card.minutesLeft(at: now) {
                        Text(.tvProgressTimeLeft(format.duration(minutes: left)))
                    } else if card.state != .onAir {
                        Text(.tvOnNowOffAir)
                    }
                }
                .font(badgeFont).monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
                .padding(.horizontal, inset)
                .padding(.vertical, inset * 0.5)
                .background(.black.opacity(0.72), in: Capsule())
                .padding(.leading, inset)
                .padding(.top, inset)
                .padding(.trailing, playSize + 2 * inset)
                .opacity(playing || card.state != .onAir || card.channel.isUnplayable || card.minutesLeft(at: now) != nil ? 1 : 0)
            }
            .overlay(alignment: .topTrailing) {
                if card.channel.favorite && (homeRow || showsFavorite) {
                    Image(systemName: "star.fill")
                        .font(badgeFont).foregroundStyle(.yellow)
                        .padding(10).background(.black.opacity(0.72), in: Circle()).padding(inset)
                        .accessibilityLabel(Text(.tvGuideFavorites))
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if card.state == .onAir {
                    Image(systemName: playing ? "arrow.up.left.and.arrow.down.right" : "play.fill")
                        .font(.system(size: playSize * 0.46, weight: .semibold))
                        .frame(width: playSize, height: playSize)
                        .foregroundStyle(focused ? Color.black : Color.white)
                        .background(focused ? Color.white : .black.opacity(0.64), in: Circle())
                        .padding(inset)
                        .padding(.bottom, barHeight)
                        .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .bottom) {
                if let fraction = card.progress(at: now) {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Color.black.opacity(0.5)
                            Rectangle().fill(card.channel.liveTint).frame(width: proxy.size.width * fraction)
                        }
                    }
                    .frame(height: barHeight)
                    .accessibilityHidden(true)
                }
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(playing ? 0.95 : 0.10), lineWidth: playing ? 2 : 1) }
    }

    private var showsFavorite: Bool {
        #if os(tvOS)
        true
        #else
        false
        #endif
    }
}

/// Keep the channel visible if artwork is absent or fails to load. A poster
/// sits over a blurred copy of itself so its top and bottom stay in frame.
struct LiveTVCardImage: View {
    let card: LiveTVOnNowCard
    @State private var loaded: String?
    @State private var logoTint: Color?

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let source = card.posterUrl ?? card.backdropUrl
            ZStack {
                if source == nil || source != loaded {
                    channelPlate(height: size.height)
                }
                if let url = card.backdropUrl, card.posterUrl == nil {
                    AsyncImageView(url: url, thumbhash: card.backdropThumbhash, placeholderStyle: .clear,
                                   placeholderSymbol: nil, onImageLoaded: { loaded = url })
                        .id(url)
                } else if let url = card.posterUrl {
                    let poster = AsyncImageView(
                        url: url, thumbhash: card.posterThumbhash, targetSize: CGSize(width: size.height * 2 / 3, height: size.height),
                        contentMode: .fit, placeholderStyle: .clear, placeholderSymbol: nil, onImageLoaded: { loaded = url }
                    )
                    poster.scaleEffect(3.3).blur(radius: size.height * 0.13).opacity(0.58)
                    poster.id(url)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }
        .accessibilityHidden(true)
    }

    private func channelPlate(height: CGFloat) -> some View {
        let color = card.channel.tileColor ?? fallbackColor
        return ZStack {
            Color.black
            let tint = logoTint ?? color.fill
            LinearGradient(colors: [tint.opacity(0.90), tint.opacity(0.32)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            if let logo = card.channel.logoUrl, !logo.isEmpty {
                LiveTVChannelTile(channel: card.channel, size: height * 0.50)
                    .task(id: logo) {
                        logoTint = nil
                        guard card.channel.tileColor == nil, card.posterUrl == nil, card.backdropUrl == nil,
                              let url = URL(string: logo) else { return }
                        if let cached = HeroBackdropPalette.cachedTints(for: url) {
                            logoTint = cached.accent
                            return
                        }
                        let palette = await HeroBackdropPalette.tints(for: url)
                        if !Task.isCancelled { logoTint = palette?.accent }
                    }
                    .shadow(color: .black.opacity(0.32), radius: height * 0.07, y: height * 0.04)
            } else {
                Text(verbatim: card.channel.monogram)
                    .font(.system(size: height * 0.37, weight: .heavy, design: .rounded))
                    .foregroundStyle(color.accent)
                    .lineLimit(1).minimumScaleFactor(0.6)
            }
        }
    }

    /// Match the web client's stable palette for channels with no assigned color.
    private var fallbackColor: LiveTVChannelColor {
        let hash = card.channel.name.unicodeScalars.reduce(UInt32(0)) { $0 &* 31 &+ $1.value }
        let colors = LiveTVChannelColor.allCases.dropLast()
        return colors[Int(hash) % colors.count]
    }
}
