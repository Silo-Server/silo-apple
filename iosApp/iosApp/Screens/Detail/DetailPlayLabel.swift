import Foundation

/// Titles for the detail pages' primary Play button. The title uses the
/// same `PlaybackResumePoint` rule as the resume prompt (more than 30
/// seconds in and not within 5 seconds of the end), applied to the page's
/// saved watch state. The tap re-reads the server, so after another device
/// moved on the prompt can offer a newer position than the title implies.
/// A position saved on another edition than the file shown (`shown`) is not
/// one: Play starts that file at 0.
enum DetailPlayLabel {
    static func resumePosition(
        _ userData: LeafItemUserData?,
        shown: FileVersion? = nil,
        in versions: [FileVersion] = []
    ) -> Double? {
        guard DetailVersionSelection.savedPositionIsInEdition(of: shown, in: versions, userData: userData) else {
            return nil
        }
        return PlaybackResumePoint.position(userData?.positionSeconds, duration: userData?.durationSeconds)
    }

    static func resumeFraction(
        _ userData: LeafItemUserData?,
        shown: FileVersion? = nil,
        in versions: [FileVersion] = []
    ) -> Double? {
        guard let position = resumePosition(userData, shown: shown, in: versions),
              let duration = userData?.durationSeconds, duration.isFinite, duration > 0 else { return nil }
        return position / duration
    }

    /// "Resume" or "Play" for a movie or a single episode's own page.
    static func item(
        _ userData: LeafItemUserData?,
        shown: FileVersion? = nil,
        in versions: [FileVersion] = []
    ) -> String {
        AppLanguage.string(resumePosition(userData, shown: shown, in: versions) == nil ? .commonPlay : .detailResume)
    }

    /// "Resume S1·E2" or "Play S1·E2" for the series page's next-up episode;
    /// "Play Nov 20, 2026" for a date-labeled series (`episodeLabels`).
    static func episode(
        _ episode: EpisodeListItem,
        episodeLabels: String? = nil,
        shown: FileVersion? = nil,
        in versions: [FileVersion] = []
    ) -> String {
        // "Play S1·E4–E5" for a video that holds several episodes.
        let code = EpisodeLabel.text(
            season: episode.seasonNumber, episode: episode.episodeNumber, end: episode.episodeNumberEnd,
            style: .dotted, labels: episodeLabels, airDate: episode.airDate
        )
        return AppLanguage.string(resumePosition(episode.userData, shown: shown, in: versions) == nil
            ? .detailPlayEpisodeCode(code)
            : .detailResumeEpisodeCode(code))
    }
}
