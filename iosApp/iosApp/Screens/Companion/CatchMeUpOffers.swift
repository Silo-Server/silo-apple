#if !os(macOS)
import SwiftUI

/// Whether a title page's menus offer Catch Me Up.
///
/// More reads the title first, which is free and starts nothing, and leaves
/// the row out when there is nothing to recap. An episode card's menu opens at
/// once and goes by the episode alone. Once a read says the library has recaps
/// off, neither offers it.
@MainActor
@Observable
final class CatchMeUpOffers {
    /// What decides an answer: another version, or a new resume point, asks again.
    struct Title: Hashable {
        let contentId: String
        var fileId: Int?
        var position: Double?
        var played: Bool?
        /// False for a special, a trailer or a page still loading.
        var isEligible = true
        /// See `CatchMeUpSubject.savedPositionApplies`.
        var savedPositionApplies = true
    }

    private var answers: [Title: Bool] = [:]
    /// The library's recaps, or the whole feature, were off when last asked.
    private var isLibraryOff = false
    /// How many seconds each failed read adds to the wait before the next.
    @ObservationIgnored var retryStep = 3.0
    @ObservationIgnored private let api: APIv2Client
    @ObservationIgnored private let capability: @MainActor () -> WatchCompanionCapability?
    /// Asks the server again what it offers.
    @ObservationIgnored private let recheck: @MainActor () async -> Void

    init(
        api: APIv2Client = SiloAPI.shared.apiV2Client,
        capability: @escaping @MainActor () -> WatchCompanionCapability? = { AICapabilities.shared.watchCompanion },
        recheck: @escaping @MainActor () async -> Void = { await AICapabilities.shared.refreshWatchCompanion() }
    ) {
        self.api = api
        self.capability = capability
        self.recheck = recheck
    }

    private var writesRecaps: Bool { capability()?.recaps == true && !isLibraryOff }

    /// The title a page reads for, or nil when the server writes no recaps.
    /// A page keys its read on it.
    func titleToRead(_ title: Title?) -> Title? {
        guard let title, title.isEligible, writesRecaps else { return nil }
        return title
    }

    func offersInMore(_ title: Title?) -> Bool {
        guard let title, title.isEligible, writesRecaps else { return false }
        return answers[title] == true
    }

    /// `opensSeries` is true for the first episode of the first season:
    /// nothing comes before it.
    func offersOnCard(_ episode: EpisodeListItem, opensSeries: Bool) -> Bool {
        guard writesRecaps, episode.seasonNumber > 0 else { return false }
        guard opensSeries else { return true }
        return episode.userData?.played == true || (episode.userData?.positionSeconds ?? 0) > 0
    }

    /// Takes over that the open panel found no subtitles to recap, or recaps
    /// turned off, so More doesn't offer it again.
    func learn(from panel: CatchMeUpModel?, for title: Title?) {
        guard let panel else { return }
        if panel.recap.isOff {
            isLibraryOff = true
            Task { [recheck] in await recheck() }
        }
        guard let title, title.contentId == panel.subject.contentId,
              panel.recap.status(.soFar) == .noSubtitles else { return }
        answers[title] = panel.recap.sections.values.contains(where: \.isOffered)
    }

    /// The server offers something else than before: what was off may be on.
    func capabilityChanged() {
        isLibraryOff = false
        answers = [:]
    }

    func read(_ title: Title?) async {
        guard let title, answers[title] == nil else { return }
        // Focus running along the episodes changes the title with every step.
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        var failures = 0
        // An open panel may learn the answer first, and later than this asked.
        while !Task.isCancelled, answers[title] == nil {
            do {
                let answer = try await api.watchCompanion(
                    contentId: title.contentId, fileId: title.fileId, titlePage: true,
                    language: AppLanguage.displayedLanguage, auth: api.captureRequestOwner()
                )
                guard !Task.isCancelled, answers[title] == nil else { return }
                if answer.isOff {
                    isLibraryOff = true
                } else {
                    answers[title] = answer.previously.isOffered || answer.lastSeason.isOffered
                        || (title.savedPositionApplies && answer.soFar?.isOffered == true)
                }
                return
            } catch {
                guard !Task.isCancelled else { return }
                if let loss = WatchCompanionError.loss(error) {
                    if loss == .off {
                        isLibraryOff = true
                        // The page ends this read as its title goes.
                        Task { [recheck] in await recheck() }
                    }
                    return
                }
                // More goes without the row until the server answers.
                guard let wait = WatchCompanionError.wait(after: error, failures: failures, step: retryStep) else { return }
                failures += 1
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }
}

extension View {
    /// Keeps what a title page's menus offer up to date: with the server's own
    /// switch, which can change while the app runs, and with what an open
    /// `panel` finds out.
    func catchMeUpOffers(
        _ offers: CatchMeUpOffers, panel: CatchMeUpModel?, title: CatchMeUpOffers.Title?
    ) -> some View {
        let reads = offers.titleToRead(title)
        return task { await AICapabilities.shared.refreshWatchCompanion() }
            .task(id: reads) { await offers.read(reads) }
            .onChange(of: AICapabilities.shared.watchCompanion) { _, capability in
                offers.capabilityChanged()
                guard let panel, !panel.recap.isOff, let capability, !capability.recaps else { return }
                if capability.justSaid {
                    // Without a provider that works, stored recaps can go too,
                    // which the next answer tells.
                    panel.recap.refresh()
                } else {
                    panel.recap.turnOff()
                }
            }
            .onChange(of: panel.map { [$0.recap.status(.soFar) == .noSubtitles, $0.recap.isOff] }) { _, _ in
                offers.learn(from: panel, for: title)
            }
    }
}

extension CatchMeUpOffers.Title {
    init(_ subject: CatchMeUpSubject, userData: LeafItemUserData?) {
        self.init(
            contentId: subject.contentId, fileId: subject.fileId,
            position: userData?.positionSeconds, played: userData?.played,
            isEligible: subject.season.map { $0 > 0 } ?? true,
            savedPositionApplies: subject.savedPositionApplies
        )
    }
}

extension [EpisodeListItem] {
    /// Whether `episode` is the first episode of the first season, by the
    /// episodes and seasons a page has loaded.
    func opensSeries(_ episode: EpisodeListItem, seasons: [Season]) -> Bool {
        let firstSeason = seasons.map(\.seasonNumber).filter { $0 > 0 }.min() ?? 1
        guard episode.seasonNumber <= firstSeason else { return false }
        let firstEpisode = filter { $0.seasonNumber == episode.seasonNumber }.map(\.episodeNumber).min()
        return episode.episodeNumber <= firstEpisode ?? 1
    }
}
#endif
