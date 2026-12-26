import Foundation

/// The resume rule every detail page shares: resume only past a 30 s grace,
/// and not within 5 s of the end (that far in counts as finished). The end
/// guard applies only when the duration is known.
enum PlaybackResumePoint {
    static func position(_ position: Double?, duration: Double?) -> Double? {
        guard let position, position.isFinite, position > 30 else { return nil }
        if let duration, duration.isFinite, duration > 0, position >= duration - 5 {
            return nil
        }
        return position
    }
}

/// Pure, SwiftUI-free progress/timeline decisions for the audiobook detail
/// screens. `AudiobookPlaybackContext` already stitches parts and chapters
/// onto one whole-book timeline; this enum layers the pure "where am I"
/// rules on top so they can be unit tested without an `ItemDetail` fixture.
///
/// Both the tvOS page (`TVAudiobookViewModel`) and the phone/iPad/Mac page
/// (`BookDetailPresentation`) route Resume / Play Again through these rules.
enum AudiobookProgress {

    /// The meaningful resume point, or nil when Resume should be suppressed.
    static func resumePosition(position: Double?, totalDuration: Double) -> Double? {
        PlaybackResumePoint.position(position, duration: totalDuration)
    }

    /// Where the player opens a book saved at `position`: there, unless that
    /// is within 5 s of the (known, positive) end, which starts it over.
    static func playerStartPosition(_ position: Double, totalDuration: Double) -> Double {
        guard position.isFinite, position > 0 else { return 0 }
        if totalDuration > 0, position >= totalDuration - 5 { return 0 }
        return position
    }

    /// Whether the book is effectively finished — the played flag, or a
    /// position within 5s of the (known, positive) end.
    static func isFinished(played: Bool, position: Double, totalDuration: Double) -> Bool {
        if played { return true }
        guard totalDuration > 0, position > 0 else { return false }
        return position >= totalDuration - 5
    }
}
