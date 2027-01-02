import SwiftUI

/// The colors a channel can carry. The server sends a name, not a value, so
/// each client draws it from its own palette. This is the one place the
/// names become colors in this app. A name it does not list reads as none.
enum LiveTVChannelColor: String, CaseIterable {
    case red, orange, amber, green, teal, cyan, blue, indigo, purple, pink, slate

    init?(name: String?) {
        guard let name, let color = LiveTVChannelColor(rawValue: name) else { return nil }
        self = color
    }

    /// The tile's fill. Each holds white text at 4.5:1 or better.
    var fill: Color {
        switch self {
        case .red: Color(hex: "#DC2626")
        case .orange: Color(hex: "#C2410C")
        case .amber: Color(hex: "#B45309")
        case .green: Color(hex: "#15803D")
        case .teal: Color(hex: "#0F766E")
        case .cyan: Color(hex: "#0E7490")
        case .blue: Color(hex: "#2563EB")
        case .indigo: Color(hex: "#4F46E5")
        case .purple: Color(hex: "#7E22CE")
        case .pink: Color(hex: "#BE185D")
        case .slate: Color(hex: "#475569")
        }
    }

    /// A lighter tint of the same hue, for a thin accent on the dark page
    /// such as a progress bar, where the fill itself would sink in.
    var accent: Color {
        switch self {
        case .red: Color(hex: "#F87171")
        case .orange: Color(hex: "#FB923C")
        case .amber: Color(hex: "#FBBF24")
        case .green: Color(hex: "#4ADE80")
        case .teal: Color(hex: "#2DD4BF")
        case .cyan: Color(hex: "#22D3EE")
        case .blue: Color(hex: "#60A5FA")
        case .indigo: Color(hex: "#818CF8")
        case .purple: Color(hex: "#C084FC")
        case .pink: Color(hex: "#F472B6")
        case .slate: Color(hex: "#94A3B8")
        }
    }

    /// These three sit close to the dark page, so their tile gets an edge.
    var needsEdge: Bool {
        self == .indigo || self == .purple || self == .slate
    }
}

extension LiveTVProgramKind {
    /// The web guide's colors. Color is never the only sign: the details,
    /// the player and VoiceOver name the kind.
    var color: LiveTVChannelColor {
        switch self {
        case .movie: .purple
        case .series: .blue
        case .sports: .green
        case .news: .amber
        case .kids: .pink
        case .music: .red
        case .documentary: .teal
        case .shopping: .slate
        }
    }
}

extension LiveTVChannel {
    /// The channel's color, when it has one this app knows.
    var tileColor: LiveTVChannelColor? { LiveTVChannelColor(name: color) }

    /// The accent of the channel's color, or the app's plain ink.
    var accentColor: Color { tileColor?.accent ?? Color.siloOnSurface }

    var liveTint: Color { tileColor?.accent ?? Color(red: 0.97, green: 0.32, blue: 0.35) }
}

/// A channel's mark wherever the channel is named: its logo on a tile of its
/// color, or the initials of its name when it has no logo.
struct LiveTVChannelTile: View {
    let channel: LiveTVChannel
    var size: CGFloat = 36

    private static let neutral = Color(hex: "#2A2D34")

    var body: some View {
        let color = channel.tileColor
        let shape = RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
        ZStack {
            if let logo = channel.logoUrl, !logo.isEmpty {
                AsyncImageView(
                    url: logo, targetSize: CGSize(width: size, height: size), contentMode: .fit,
                    placeholderStyle: .clear, placeholderSymbol: nil, reportsShownArtwork: true
                )
                .padding(size * 0.14)
            }
        }
        .frame(width: size, height: size)
        // Until a logo is drawn, and when it cannot be loaded, the tile shows
        // the initials. A logo can be transparent, so they never stay behind it.
        .backgroundPreferenceValue(ArtworkShownKey.self) { showsLogo in
            ZStack {
                shape.fill(showsLogo && channel.logoTone == "dark" ? Color.white : (color?.fill ?? Self.neutral))
                if !showsLogo {
                    Text(verbatim: channel.monogram)
                        .font(.system(size: size * 0.38, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                }
            }
        }
        .clipShape(shape)
        .overlay {
            if color == nil || color?.needsEdge == true {
                shape.strokeBorder(Color.white.opacity(0.28), lineWidth: max(1, size / 40))
            }
        }
        .accessibilityHidden(true)
    }
}

/// A program's 16:9 picture over its blurred placeholder, or a plain panel
/// with a television glyph when the program has none.
struct LiveTVProgramArtwork: View {
    let url: String?
    let thumbhash: String?
    var targetWidth: CGFloat = 480

    var body: some View {
        if let url, !url.isEmpty {
            AsyncImageView(
                url: url, thumbhash: thumbhash,
                targetSize: CGSize(width: targetWidth, height: targetWidth * 9 / 16),
                placeholderSymbol: nil
            )
        } else {
            ZStack {
                Color.white.opacity(0.05)
                Image(systemName: "tv")
                    .font(.system(size: 28, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.28))
            }
            .accessibilityHidden(true)
        }
    }
}

extension LiveTVGuideColor {
    /// The color of the program's kind or of its channel, as the viewer chose.
    func tint(of block: LiveTVGuideBlock, on channel: LiveTVChannel) -> LiveTVChannelColor? {
        switch self {
        case .type: block.detailProgram?.programKind?.color
        case .channel: block.hasListing ? channel.tileColor : nil
        case .none: nil
        }
    }
}

extension LiveTVFormat {
    /// A whole number of minutes as "1h 29m" or "37m".
    func duration(minutes: Int) -> String {
        MediaTextFormatting.runtime(minutes: minutes, locale: locale) ?? "\(minutes)"
    }

    /// The line under an On Now card's heading: the episode's code and own
    /// title, or a movie's genres and year.
    /// `kind` has its own label beside the line, and is not said twice. Nor is
    /// the year where a full date follows.
    func secondLine(_ card: LiveTVOnNowCard, beside kind: LiveTVProgramKind? = nil, showsYear: Bool = true) -> String? {
        var parts: [String] = []
        if let episode = card.episode {
            if let season = episode.season, let number = episode.number {
                parts.append(EpisodeLabel.code(season: season, episode: number, style: .caption, locale: locale))
            }
            if let title = episode.title, !title.isEmpty { parts.append(title) }
        } else {
            parts.append(contentsOf: card.genres.filter { genre in
                guard let kind else { return true }
                return ![kind.rawValue, AppLanguage.string(kind.name, locale: locale)]
                    .contains { $0.caseInsensitiveCompare(genre) == .orderedSame }
            })
            if showsYear, let year = card.year { parts.append(String(year)) }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ") // i18n-ignore: punctuation between facts of a title
    }
}
