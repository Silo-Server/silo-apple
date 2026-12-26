#if os(iOS)
import Foundation
import UserNotifications

/// Posts local notifications for download lifecycle events: completion,
/// terminal failure, and monitoring-queued episodes.
///
/// Authorization is owned by `ApplePushRegistrationCoordinator` — it
/// requests permission on the first authenticated profile — so this only
/// checks the current status and stays silent when the user declined,
/// never re-prompting.
@MainActor
enum DownloadNotifier {
    /// Tapping any download notification lands on the Downloads screen via
    /// the same userInfo key the push pipeline uses, so
    /// `SiloAppDelegate.userNotificationCenter(_:didReceive:)` routes both
    /// kinds through one code path.
    private static let downloadsDeepLink = "silo://downloads"

    static func downloadCompleted(_ record: DownloadRecord) {
        post(
            id: "download-completed-\(record.id)",
            body: AppLanguage.string(.downloadsNotificationCompleted(displayName(for: record)))
        )
    }

    static func downloadFailed(_ record: DownloadRecord) {
        post(
            id: "download-failed-\(record.id)",
            body: AppLanguage.string(.downloadsNotificationFailed(displayName(for: record), record.failureReason))
        )
    }

    /// The end of a season's downloads.
    static func batchEnded(id: String, title: String, ready: Int, failed: Int) {
        post(id: "download-batch-\(id)", body: failed == 0
            ? AppLanguage.string(.downloadsNotificationSeasonCompleted(count: ready, title, LocaleFormat.integer(ready)))
            : AppLanguage.string(.downloadsNotificationSeasonPartial(title, LocaleFormat.integer(ready), LocaleFormat.integer(failed))))
    }

    static func seriesName(for record: DownloadRecord) -> String {
        record.seriesTitle ?? record.shownTitle() ?? AppLanguage.string(.downloadsNotificationDefaultTitle)
    }

    /// One notification per monitoring-sync batch. When every queued
    /// episode belongs to one series the body names the show; a
    /// multi-series batch falls back to a count-only summary.
    static func newEpisodesQueued(count: Int, seriesTitles: Set<String>) {
        guard count > 0 else { return }
        let body: String
        if seriesTitles.count == 1, let title = seriesTitles.first {
            body = AppLanguage.string(.downloadsNotificationNewEpisodesOfSeries(count: count, LocaleFormat.integer(count), title))
        } else {
            body = AppLanguage.string(.downloadsNotificationNewEpisodes(count: count, LocaleFormat.integer(count)))
        }
        post(id: "downloads-monitoring-\(UUID().uuidString)", body: body)
    }

    /// "Exodus (S2E8)" for episodes, plain title for movies; "Nov 20, 2026 ·
    /// Lakers vs Kings" for a date-labeled game. The series
    /// title is preferred for episodes because the S/E marker already
    /// disambiguates which entry finished.
    static func displayName(for record: DownloadRecord) -> String {
        // A date-labeled series (sports) names the game by its date and
        // matchup, so two games of one league on one day stay apart, also
        // before the manifest gives the episode numbers.
        if let game = record.datedGameName() { return game }
        let base = seriesName(for: record)
        if let season = record.seasonNumber, let episode = record.episodeNumber {
            return AppLanguage.string(.downloadsNotificationEpisodeName(base, LocaleFormat.codeNumber(season), LocaleFormat.codeNumber(episode)))
        }
        return base
    }

    /// No title: banners then lead with the app name, keeping the copy a
    /// single sentence. Foreground presentation is intentionally not
    /// suppressed — the app-wide delegate already presents banners for
    /// every notification while active.
    private static func post(id: String, body: String) {
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                break
            default:
                return
            }
            let content = UNMutableNotificationContent()
            content.body = body
            content.sound = .default
            content.userInfo = [ApplePushDisplayWire.urlUserInfoKey: downloadsDeepLink]
            let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
            try? await center.add(request)
        }
    }
}
#endif
