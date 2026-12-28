#if !os(macOS)
import SwiftUI

/// The words around a recap, shared by the title page and the player.
enum CompanionText {
    static func time(_ seconds: Double, _ locale: Locale) -> String {
        PlayerTimeFormatter.formatHMS(WatchCompanionNumber.position(seconds), locale: locale)
    }

    static func time(_ seconds: Int, _ locale: Locale) -> String {
        time(Double(seconds), locale)
    }

    /// A subtitle line in the quotation marks of the app's language.
    static func quote(_ text: String, _ locale: Locale) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(locale.quotationBeginDelimiter ?? "“")\(AppLanguage.isolated(text))\(locale.quotationEndDelimiter ?? "”")"
    }

    static func language(_ tag: String, _ locale: Locale) -> String {
        LocaleFormat.languageName(tag, locale: locale) ?? tag
    }

    // MARK: Player rows

    /// "E2 · 21:04", or with its season for a row of Last season.
    static func rowLabel(_ sentence: WatchRecapSentence, showsSeason: Bool, _ locale: Locale) -> String? {
        let time = sentence.line.map { time($0.startSeconds, locale) }
        guard let episode = sentence.episode else { return time }
        let season = LocaleFormat.codeNumber(episode.season)
        let number = LocaleFormat.codeNumber(episode.number)
        guard let time else {
            return showsSeason
                ? EpisodeLabel.code(season: episode.season, episode: episode.number, style: .caption, locale: locale)
                : AppLanguage.string(.detailEpisodePartCode(number), locale: locale)
        }
        return AppLanguage.string(
            showsSeason
                ? .watchCompanionBulletSeasonEpisodeTime(season, number, time)
                : .watchCompanionBulletEpisodeTime(number, time),
            locale: locale
        )
    }

    /// Where an opened line comes from. Nil for this video's own lines, whose
    /// row already names the time.
    static func citedLine(_ sentence: WatchRecapSentence, showsSeason: Bool, _ locale: Locale) -> String? {
        guard let line = sentence.line, let episode = sentence.episode else { return nil }
        let time = time(line.startSeconds, locale)
        let number = LocaleFormat.codeNumber(episode.number)
        return AppLanguage.string(
            showsSeason
                ? .watchCompanionBulletCitedLineSeason(LocaleFormat.codeNumber(episode.season), number, time)
                : .watchCompanionBulletCitedLine(number, time),
            locale: locale
        )
    }

    /// "Season 1 · Episodes 1–3": the episodes the recap cites.
    static func previouslyScope(_ sentences: [WatchRecapSentence], _ locale: Locale) -> String? {
        let episodes = sentences.compactMap(\.episode)
        guard let season = episodes.first?.season,
              let first = episodes.map(\.number).min(), let last = episodes.map(\.number).max() else { return nil }
        let code = { (number: Int) in LocaleFormat.codeNumber(number) }
        return AppLanguage.string(
            first == last
                ? .watchCompanionPreviouslyScopeEpisode(code(season), code(first))
                : .watchCompanionPreviouslyScopeRange(code(season), code(first), code(last)),
            locale: locale
        )
    }

    static func earlierScope(_ episodes: [WatchEarlierEpisode], _ locale: Locale) -> String? {
        let numbers = episodes.map(\.episode.number)
        guard let first = numbers.min(), let last = numbers.max() else { return nil }
        return AppLanguage.string(
            first == last
                ? .watchCompanionPreviouslyEarlierScopeEpisode(LocaleFormat.codeNumber(first))
                : .watchCompanionPreviouslyEarlierScopeRange(LocaleFormat.codeNumber(first), LocaleFormat.codeNumber(last)),
            locale: locale
        )
    }

    static func lastSeasonTitle(_ section: WatchRecapSection?) -> LocalizedStringResource {
        section?.range.map { .detailSeason(LocaleFormat.codeNumber($0.season)) } ?? .watchCompanionLastSeasonTitle
    }

    static func lastSeasonMeta(_ section: WatchRecapSection?, isOpen: Bool) -> LocalizedStringResource? {
        guard let range = section?.range else { return nil }
        let count = max(1, range.lastEpisode.subtractingReportingOverflow(range.firstEpisode).partialValue &+ 1)
        return isOpen ? .watchCompanionLastSeasonExpandedMeta(count: count) : .watchCompanionLastSeasonCollapsedMeta(count: count)
    }

    // MARK: Catch Me Up

    /// "Before you resume S01E04 at 12:46", or what the page's title starts
    /// from the beginning. Nil for a movie not started.
    @MainActor
    static func subtitle(_ model: CatchMeUpModel, namesTitle: Bool, _ locale: Locale) -> String? {
        let subject = model.subject
        let time = model.resumePosition.map { time($0, locale) }
        guard let code = subject.code else {
            return time.map { AppLanguage.string(.watchCompanionCatchMeUpSubtitleResumeMovie($0), locale: locale) }
        }
        if let time {
            return AppLanguage.string(.watchCompanionCatchMeUpSubtitleResumeEpisode(code, time), locale: locale)
        }
        if namesTitle, let title = subject.title, !title.isEmpty {
            return AppLanguage.string(
                .watchCompanionCatchMeUpSubtitleEpisodeWithTitle(code, AppLanguage.isolated(title)), locale: locale
            )
        }
        return AppLanguage.string(.watchCompanionCatchMeUpSubtitleEpisode(code), locale: locale)
    }

    @MainActor
    static func playTitle(_ model: CatchMeUpModel) -> LocalizedStringResource {
        let resumes = model.resumePosition != nil
        guard let code = model.subject.playCode else { return resumes ? .detailResume : .commonPlay }
        return resumes ? .detailResumeEpisodeCode(code) : .detailPlayEpisodeCode(code)
    }

    @MainActor
    static func heading(_ stop: CatchMeUpStop, in model: CatchMeUpModel, _ locale: Locale) -> String {
        let number = stop.number.map { LocaleFormat.codeNumber($0) } ?? ""
        switch stop.kind {
        case .lastSeason:
            return AppLanguage.string(lastSeasonTitle(model.recap.sections[.lastSeason]), locale: locale)
        case .episode:
            guard let title = stop.title, !title.isEmpty, title != "Episode \(number)" else { // i18n-ignore: the server's own title for an unmatched episode
                return AppLanguage.string(.watchCompanionCatchMeUpEpisode(number), locale: locale)
            }
            return AppLanguage.string(
                .watchCompanionCatchMeUpEpisodeTitled(number, AppLanguage.isolated(title)), locale: locale
            )
        case .current:
            guard let point = model.currentPoint else {
                return AppLanguage.string(.watchCompanionTabsSoFar, locale: locale)
            }
            let time = time(point, locale)
            if stop.number != nil {
                return AppLanguage.string(.watchCompanionCatchMeUpCurrentEpisode(number, time), locale: locale)
            }
            return AppLanguage.string(
                model.subject.isPart ? .watchCompanionCatchMeUpSoFarPart(time) : .watchCompanionCatchMeUpSoFarMovie(time),
                locale: locale
            )
        }
    }

    /// The caption of an opened line on a title page.
    static func citedLine(_ sentence: WatchRecapSentence, in stop: CatchMeUpStop, _ locale: Locale) -> String? {
        guard let line = sentence.line else { return nil }
        let time = time(line.startSeconds, locale)
        guard let season = sentence.episode?.season ?? stop.season,
              let number = sentence.episode?.number ?? stop.number else { return time }
        let code = EpisodeLabel.code(season: season, episode: number, style: .paddedTag, locale: locale)
        return AppLanguage.string(.watchCompanionCatchMeUpCitedLine(code, time), locale: locale)
    }
}

/// What a recap says while it has no text to read.
struct RecapNotice: Equatable {
    var title: LocalizedStringResource
    var help: LocalizedStringResource?
    /// The text is on its way: `RecapWaitRows` says so.
    var isWaiting = false
    /// The server would try again now.
    var canRetry = false

    init(title: LocalizedStringResource, isWaiting: Bool = false) {
        self.title = title
        self.isWaiting = isWaiting
    }

    /// Nil when there is text.
    init?(_ status: RecapModel.Status, kind: RecapModel.Kind) {
        switch status {
        case .ready:
            return nil
        case .loading, .writing:
            title = switch kind {
            case .soFar: .watchCompanionStatePreparingSoFar
            case .previously: .watchCompanionStatePreparingPreviously
            case .lastSeason: .watchCompanionStatePreparingLastSeason
            }
            help = .watchCompanionStatePreparingHelp
            isWaiting = true
        case .tooEarly:
            title = .watchCompanionSoFarTooEarly
        case .empty:
            title = switch kind {
            case .soFar: .watchCompanionStateNothingSoFar
            case .previously: .watchCompanionStateNothingEarlier
            case .lastSeason: .watchCompanionStateNoEarlierSeason
            }
        case .noSubtitles:
            title = .watchCompanionJustSaidNoSubtitles
        case .off:
            title = .watchCompanionStateOff
        case .failed(let canRetry):
            title = .watchCompanionStateFailed
            self.canRetry = canRetry
        }
    }
}

extension PlayerCompanionModel.Section {
    var title: LocalizedStringResource {
        switch self {
        case .previously: .watchCompanionTabsPreviously
        case .soFar: .watchCompanionTabsSoFar
        case .justSaid: .watchCompanionTabsJustSaid
        }
    }

    var recapKind: RecapModel.Kind? {
        switch self {
        case .previously: .previously
        case .soFar: .soFar
        case .justSaid: nil
        }
    }
}

extension PlayerCompanionModel {
    /// The line under or beside the tabs: which episodes, or up to where.
    func scope(_ locale: Locale) -> String? {
        switch section {
        case .previously:
            if let earlier { return CompanionText.earlierScope(earlier.episodes, locale) }
            return CompanionText.previouslyScope(recap?.sentences(.previously) ?? [], locale)
        case .soFar:
            guard let point = recap?.shown[.soFar]?.upToSeconds ?? recap?.roundedPoint,
                  point >= RecapModel.earliestPoint else { return nil }
            let time = CompanionText.time(point, locale)
            let scope: LocalizedStringResource = if playback?.isMovie != true {
                .watchCompanionSoFarScopeEpisode(time)
            } else if playback?.isPart == true {
                .watchCompanionSoFarScopePart(time)
            } else {
                .watchCompanionSoFarScopeMovie(time)
            }
            return AppLanguage.string(scope, locale: locale)
        case .justSaid:
            let time = CompanionText.time(justSaidPoint, locale)
            return AppLanguage.string(
                justSaidLanguage.map { .watchCompanionJustSaidScopeFallback(time, CompanionText.language($0, locale)) }
                    ?? .watchCompanionJustSaidScope(time),
                locale: locale
            )
        }
    }
}

/// Tells the companion about the playback on screen, and keeps it quiet while
/// the app is away.
struct PlayerCompanionObserver: ViewModifier {
    let viewModel: PlayerViewModel
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onChange(of: viewModel.companionPlayback, initial: true) { _, playback in
                viewModel.companion.playbackChanged(to: playback, capability: AICapabilities.shared.watchCompanion)
            }
            // The admin may have switched it since the app last asked.
            .task(id: viewModel.companionPlayback?.contentId) {
                if viewModel.companionPlayback != nil { await AICapabilities.shared.refreshWatchCompanion() }
            }
            .onChange(of: AICapabilities.shared.watchCompanion) { _, capability in
                viewModel.companion.playbackChanged(to: viewModel.companionPlayback, capability: capability)
            }
            .onChange(of: viewModel.companion.loss.count) { _, _ in
                // The panel is gone, and with it the place that would say so.
                RecapWaitNews.announce(viewModel.companion.loss.error == .off ? .watchCompanionStateOff : .watchCompanionStateFailed)
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active: viewModel.companion.resume()
                case .background: viewModel.companion.suspend()
                default: break
                }
            }
    }
}
#endif
