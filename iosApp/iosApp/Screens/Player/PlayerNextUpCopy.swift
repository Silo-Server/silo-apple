import Foundation

/// The Up Next wording the iPhone, iPad and Apple TV screen
/// (`PlayerNextUpScreen`) and the Mac card (`MacNextUpCard`) share.
extension PlayerViewModel {
    /// The heading above what plays next, or above the finished state.
    var nextUpHeading: LocalizedStringResource {
        if nextUpEpisode == nil && !isLoadingNextUpEpisode {
            return nextUpScreenVideoEnded || nextUpFinishedTitle != nil
                ? .upNextHeadingFinished : .upNextHeadingNothing
        }
        if shuffleState != nil { return .upNextHeadingShuffle }
        return nextUpScreenVideoEnded ? .upNextHeadingEnded : .upNextHeading
    }

    /// "You've finished Andor" after a finale or a movie; otherwise only
    /// that playback ended or is about to.
    var nextUpFinishedHeadline: LocalizedStringResource {
        if let title = nextUpFinishedTitle {
            return .upNextFinishedTitle(title)
        }
        return nextUpScreenVideoEnded ? .upNextEndOfPlayback : .upNextAlmostFinished
    }
}
