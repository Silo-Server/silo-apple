#if os(tvOS)
import SwiftUI

/// The season row is refreshed by translation. Playback metadata can fill
/// gaps in that row, but describes only the first episode in a shared file.
struct TVDescriptionEpisode {
    let title: String
    let overview: String?
    let status: DescriptionTranslationStatus?
    let season: Int
    let number: Int
    let airDate: String?
    let runtime: Int?
    let crew: [CrewMember]?

    var inlineText: String {
        guard let overview else { return title }
        return "\(AppLanguage.isolated(title)) · \(overview)"
    }

    init(
        episode: EpisodeListItem, part: EpisodePart? = nil,
        playback: ItemDetail? = nil, catalog: ItemDetail? = nil,
        version: FileVersion? = nil, translating: Bool = false,
        hidesOverview: Bool, locale: Locale
    ) {
        let later = part.flatMap { $0.contentId == episode.contentId ? nil : $0 }
        season = episode.seasonNumber
        number = part?.episodeNumber ?? episode.episodeNumber
        let candidates = later == nil ? [part?.title, playback?.title, episode.title] : [part?.title]
        title = candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
            ?? AppLanguage.string(.detailEpisode(LocaleFormat.integer(number, locale: locale)), locale: locale)
        airDate = later == nil ? episode.airDate : nil
        crew = later == nil ? catalog?.crew ?? playback?.crew : nil
        runtime = playback.flatMap { SelectedMediaRuntime.minutes(detail: $0, selectedVersion: version) }
            ?? episode.runtime

        let source: (text: String?, fields: [String]?)
        if let later {
            source = (later.overview, later.machineTranslatedFields)
        } else if let text = episode.overview, !text.isEmpty {
            source = (text, episode.machineTranslatedFields)
        } else {
            source = (playback?.overview, playback?.machineTranslatedFields)
        }
        guard !hidesOverview, let text = source.text, !text.isEmpty else {
            overview = nil
            status = nil
            return
        }
        overview = text
        status = .resolve(
            translating: later == nil && translating && episode.pendingTranslationLanguage?.isEmpty == false,
            machineTranslatedFields: source.fields
        )
    }
}

/// Stable poster and facts on the left, with a single reading column on the right.
struct TVDescriptionView: View {
    let detail: ItemDetail
    let status: DescriptionTranslationStatus?
    let runtime: Int?
    var episode: TVDescriptionEpisode?

    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position = ScrollPosition(y: 0)
    @State private var scrollLimit: CGFloat = 0

    var body: some View {
        HStack(alignment: .top, spacing: 90) {
            identity
                .frame(width: 420, alignment: .leading)
                .padding(.top, 120)
            readingColumn
        }
        .padding(.horizontal, 170)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(.white)
        .background {
            RadialGradient(
                colors: [Color.siloDefaultHeroTint.opacity(0.32), .black],
                center: .topLeading, startRadius: 0, endRadius: 1500
            ).background(.black)
        }
        .ignoresSafeArea()
        .onExitCommand { dismiss() }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 0) {
            AsyncImageView(
                url: detail.posterUrl ?? "",
                thumbhash: detail.posterThumbhash,
                targetSize: CGSize(width: 240, height: 360),
                contentMode: .fill,
                placeholderStyle: .artwork
            )
            .frame(width: 240, height: 360)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.6), radius: 24, y: 14)
            .accessibilityHidden(true)

            Text(detail.title)
                .font(.system(size: 38, weight: .bold))
                .lineLimit(2)
                .minimumScaleFactor(0.78)
                .padding(.top, 26)
            if let episode {
                let code = EpisodeLabel.text(
                    season: episode.season, episode: episode.number, style: .caption,
                    labels: detail.episodeLabels, airDate: episode.airDate, locale: locale
                )
                Text("\(code) · \(AppLanguage.isolated(episode.title))".uppercased(with: locale))
                    .font(.system(size: 18, weight: .bold))
                    .tracking(2)
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
                    .padding(.top, 6)
            }

            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(facts.enumerated()), id: \.offset) { _, fact in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(fact.label.uppercased(with: locale))
                            .font(.system(size: 15, weight: .bold))
                            .tracking(2)
                            .foregroundStyle(.white.opacity(0.58))
                        Text(fact.value)
                            .font(.system(size: 22))
                            .minimumScaleFactor(0.8)
                    }
                    .lineLimit(1)
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.top, 24)
        }
    }

    private var facts: [DetailFacts.Fact] {
        var result: [DetailFacts.Fact] = []
        func add(_ label: LocalizedStringResource, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            result.append(.init(label: AppLanguage.string(label, locale: locale), value: value))
        }
        if let episode {
            add(.detailAired, DetailDateFormatting.longDate(episode.airDate, locale: locale))
        } else if let date = detail.airDate ?? detail.firstAirDate {
            add(.detailAired, DetailDateFormatting.longDate(date, locale: locale))
        } else {
            add(.detailReleased, DetailDateFormatting.longDate(detail.releaseDate, locale: locale)
                ?? detail.year.map { LocaleFormat.integer($0, locale: locale) })
        }
        add(.catalogSortRuntime, MediaTextFormatting.runtime(minutes: runtime, locale: locale))
        add(.catalogSortContentRating, DetailHeroMetadata.contentRatingChip(from: detail))
        if let network = detail.networks?.first, !network.isEmpty {
            add(.detailNetwork, network)
        } else {
            add(.curationFieldGenres, detail.genres?.joined(separator: ", "))
        }
        let crew = episode == nil ? detail.crew : episode?.crew
        func names(_ jobs: Set<String>) -> String? {
            crew?.filter { jobs.contains($0.job?.lowercased() ?? "") }.map(\.name).joined(separator: ", ")
        }
        add(.detailDirector, names(["director"]))
        add(.detailWrittenBy, names(["writer", "screenplay", "story"]))
        return result
    }

    private var readingColumn: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 36) {
                if let episode, let overview = episode.overview {
                    section(heading: episode.title, overview: overview, status: episode.status)
                }
                if let overview = detail.overview, !overview.isEmpty, overview != episode?.overview {
                    let tagline = detail.tagline?.trimmingCharacters(in: .whitespacesAndNewlines)
                    section(
                        heading: episode == nil ? AppLanguage.string(.playerHudAbout, locale: locale) : detail.title,
                        tagline: tagline, overview: overview, status: status
                    )
                }
            }
            .padding(.vertical, 120)
        }
        // A single focus owner keeps each press visible. With a focus stop
        // for every paragraph, several presses can leave the text still.
        .scrollPosition($position)
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            max(0, geometry.contentSize.height - geometry.containerSize.height)
        } action: { _, limit in
            scrollLimit = limit
        }
        .focusable()
        .focusEffectDisabled()
        .onMoveCommand { direction in
            guard direction == .up || direction == .down else { return }
            // Half of the 840pt reading area keeps the previous lines in view.
            let next = (position.y ?? 0) + (direction == .down ? 420 : -420)
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                position.scrollTo(y: min(max(0, next), scrollLimit))
            }
        }
        .mask {
            LinearGradient(stops: [
                .init(color: .clear, location: 0), .init(color: .black, location: 0.09),
                .init(color: .black, location: 0.91), .init(color: .clear, location: 1)
            ], startPoint: .top, endPoint: .bottom)
        }
    }

    private func section(
        heading: String, tagline: String? = nil, overview: String, status: DescriptionTranslationStatus?
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(heading)
                .font(.system(size: 36, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if let tagline, !tagline.isEmpty {
                Text(tagline).italic().foregroundStyle(.white.opacity(0.74))
                if detail.machineTranslatedFields?.contains("tagline") == true {
                    MachineTranslatedLabel()
                }
            }
            if let status {
                DescriptionTranslationStatusLabel(status: status, fontSize: 21)
            }
            Text(overview)
                .foregroundStyle(.white.opacity(0.9))
                .lineSpacing(8)
        }
        .font(.system(size: 28))
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
