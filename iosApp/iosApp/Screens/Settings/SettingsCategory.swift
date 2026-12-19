#if !os(tvOS)
import SwiftUI

/// Unified Settings IA shared across iOS, iPadOS, and macOS. Getting started
/// shows only on servers with the compact introduction.
enum AppleSettingsCategory: String, CaseIterable, Identifiable, Hashable {
    case gettingStarted
    case general
    case appearance
    case playback
    case subtitles
    case downloads
    case accountServer
    case supportAbout

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .gettingStarted: return .onboardingGettingStartedTitle
        case .general:       return .settingsCategoryGeneral
        case .appearance:    return .settingsCategoryAppearance
        case .playback:      return .settingsCategoryPlayback
        case .subtitles:     return .settingsCategorySubtitles
        case .downloads:     return .settingsCategoryDownloads
        case .accountServer: return .settingsCategoryAccountServer
        case .supportAbout:  return .settingsCategorySupportAbout
        }
    }

    var subtitle: LocalizedStringResource {
        switch self {
        case .gettingStarted: return .onboardingGettingStartedSubtitle
        case .general:       return .settingsCategoryGeneralSubtitle
        case .appearance:    return .settingsCategoryAppearanceSubtitle
        case .playback:      return .settingsCategoryPlaybackSubtitle
        case .subtitles:     return .settingsCategorySubtitlesSubtitle
        case .downloads:     return .settingsCategoryDownloadsSubtitle
        case .accountServer: return .settingsCategoryAccountServerSubtitle
        case .supportAbout:  return .settingsCategorySupportAboutSubtitle
        }
    }

    var systemImage: String {
        switch self {
        case .gettingStarted: return "sparkles"
        case .general:       return "gearshape.fill"
        case .appearance:    return "rectangle.3.group.fill"
        case .playback:      return "play.fill"
        case .subtitles:     return "captions.bubble.fill"
        case .downloads:     return "arrow.down.circle.fill"
        case .accountServer: return "person.2.fill"
        case .supportAbout:  return "info.circle.fill"
        }
    }

    /// Session-bound categories hidden on macOS when the user is signed out.
    var requiresSession: Bool {
        switch self {
        case .general, .supportAbout:
            return false
        case .gettingStarted, .appearance, .playback, .subtitles, .downloads, .accountServer:
            return true
        }
    }
}
#endif
