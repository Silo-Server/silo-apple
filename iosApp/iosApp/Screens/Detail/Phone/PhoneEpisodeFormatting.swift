#if !os(tvOS)
import Foundation

/// Progress for PhoneEpisodeRail cards.
enum PhoneEpisodeFormatting {
    static func progressFraction(for episode: EpisodeListItem) -> Double? {
        guard let userData = episode.userData,
              let position = userData.positionSeconds,
              let duration = userData.durationSeconds,
              duration > 0,
              position > 0,
              position < duration
        else { return nil }
        return position / duration
    }
}
#endif
