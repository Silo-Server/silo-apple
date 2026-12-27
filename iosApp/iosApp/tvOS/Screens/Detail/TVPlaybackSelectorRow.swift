#if os(tvOS)
import SwiftUI

/// Playback controls for the hero action row. Each trigger opens a lightweight
/// popover with native focusable options and restores focus after selection.
struct TVPlaybackActionSelectors: View {
    let versions: [FileVersion]
    var variants: [PlaybackVariant]? = nil
    let currentVersion: FileVersion?
    let selectedVersionFileId: Int?
    let selectedAudioTrackIndex: Int?
    let selectedSubtitleTrackIndex: Int?
    var subtitleMode: String? = nil
    var subtitleSignature: SubtitleTrackSignature? = nil
    var showForcedSubtitles = false
    /// Read live from `ProfilePrefsStore` by the parent page.
    let preferredSubtitleLanguage: String?
    var subtitleFallbackLanguage: String? = nil
    let onSelectVersion: (Int?) -> Void
    /// Takes a `PlaybackEditions.Edition.id`; Version stays on Auto.
    let onSelectEdition: (String) -> Void
    let onSelectAudioTrack: (Int?) -> Void
    let onSelectSubtitleTrack: (Int?) -> Void
    /// The action row's focus, so the row can return to the selector the
    /// viewer left.
    let focus: TVDetailActionFocus
    /// Every selector off, and reported so: the row's entry falls back to
    /// a control that can take focus.
    var isDisabled = false

    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 18) {
            if showsEditions {
                editionMenu
                    .tvDetailActionFocus(.edition, focus)
            }
            versionMenu
                .tvDetailActionFocus(.version, focus)
            audioMenu
                .tvDetailActionFocus(.audio, focus)
            subtitleMenu
                .tvDetailActionFocus(.subtitles, focus)
        }
        .disabled(isDisabled)
        .preference(key: TVDisabledDetailActionsKey.self, value: disabledActions)
        // The parent observes the store, so hydration repaints it.
        .task { await ProfilePrefsStore.shared.hydrateIfNeeded() }
    }

    private var editions: [PlaybackEditions.Edition] {
        PlaybackEditions.editions(from: versions, variants: variants)
    }

    /// Edition appears only when the title has more than one, as on iPhone.
    private var showsEditions: Bool { editions.count > 1 }

    private var currentEdition: PlaybackEditions.Edition? {
        DetailPlaybackFormatting.currentEdition(
            versions: versions,
            currentVersion: currentVersion,
            variants: variants
        )
    }

    /// The current edition's files when editions show, else every file.
    private var scopedVersions: [FileVersion] {
        DetailPlaybackFormatting.versionSelectorVersions(
            versions: versions,
            currentVersion: currentVersion,
            variants: variants
        )
    }

    private var isEditionDisabled: Bool { currentVersion == nil || !showsEditions }
    /// Enabled whenever at least one version exists (matching Audio), so users
    /// can open the popover to inspect a single version's details instead of
    /// having focus skip over the button.
    private var isVersionDisabled: Bool { currentVersion == nil || scopedVersions.isEmpty }
    // A single track is inspectable on TV. Format the track labels and
    // channel layouts only when the viewer opens Audio.
    private var isAudioDisabled: Bool { !DetailPlaybackFormatting.shouldShowAudioValue(version: currentVersion) }
    private var isSubtitleDisabled: Bool { currentVersion == nil }

    /// Includes Edition while it is unmounted, so the row never returns
    /// focus to a button that is gone.
    private var disabledActions: Set<TVDetailAction> {
        if isDisabled { return [.edition, .version, .audio, .subtitles] }
        var actions: Set<TVDetailAction> = []
        if isEditionDisabled { actions.insert(.edition) }
        if isVersionDisabled { actions.insert(.version) }
        if isAudioDisabled { actions.insert(.audio) }
        if isSubtitleDisabled { actions.insert(.subtitles) }
        return actions
    }

    private var editionMenu: some View {
        TVCircleMenuButton(
            icon: "rectangle.stack",
            title: AppLanguage.string(.detailEdition, locale: locale),
            accessibilityLabel: AppLanguage.string(.detailEditionSpoken(editionValue), locale: locale),
            stabilizesFocusMotion: true,
            items: {
                editions.map { edition in
                    TVActionPopoverItem(
                        id: "edition-\(edition.id)",
                        title: PlaybackEditions.displayLabel(edition.label, locale: locale),
                        detail: AppLanguage.string(
                            .detailEditionVersionCount(edition.versions.count),
                            locale: locale
                        ),
                        isSelected: currentEdition?.id == edition.id
                    )
                }
            },
            onSelect: { item in
                onSelectEdition(String(item.id.dropFirst("edition-".count)))
            }
        )
        .disabled(isEditionDisabled)
    }

    private var versionMenu: some View {
        TVCircleMenuButton(
            icon: "play.rectangle.on.rectangle",
            title: AppLanguage.string(.detailVersion, locale: locale),
            accessibilityLabel: AppLanguage.string(.detailVersionSpoken(versionValue), locale: locale),
            stabilizesFocusMotion: true,
            items: {
                [
                    TVActionPopoverItem(
                        id: "auto",
                        title: AppLanguage.string(.detailAuto, locale: locale),
                        detail: AppLanguage.string(.detailAutoVersion, locale: locale),
                        isSelected: selectedVersionFileId == nil
                    )
                ] + scopedVersions.map { version in
                    TVActionPopoverItem(
                        id: "file-\(version.fileId)",
                        title: DetailPlaybackFormatting.versionShortLabel(version),
                        detail: DetailPlaybackFormatting.versionDetailLabel(version),
                        isSelected: selectedVersionFileId == version.fileId
                    )
                }
            },
            onSelect: { item in
                if item.id == "auto" {
                    onSelectVersion(nil)
                } else if let fileId = Int(item.id.dropFirst("file-".count)) {
                    onSelectVersion(fileId)
                }
            }
        )
        .disabled(isVersionDisabled)
    }

    private var audioMenu: some View {
        TVCircleMenuButton(
            icon: "speaker.wave.2",
            title: AppLanguage.string(.detailAudio, locale: locale),
            accessibilityLabel: AppLanguage.string(.detailAudioSpoken(audioValue), locale: locale),
            stabilizesFocusMotion: true,
            items: {
                [
                    TVActionPopoverItem(
                        id: "auto",
                        title: AppLanguage.string(.detailAuto, locale: locale),
                        detail: AppLanguage.string(.detailAutoAudio, locale: locale),
                        isSelected: selectedAudioTrackIndex == nil
                    )
                ] + audioOptions.map { option in
                    TVActionPopoverItem(
                        id: "track-\(option.ordinal)",
                        title: option.title,
                        detail: option.detail,
                        isSelected: selectedAudioTrackIndex != nil && option.isSelected
                    )
                }
            },
            onSelect: { item in
                if item.id == "auto" {
                    onSelectAudioTrack(nil)
                } else if let ordinal = Int(item.id.dropFirst("track-".count)) {
                    onSelectAudioTrack(ordinal)
                }
            }
        )
        .disabled(isAudioDisabled)
    }

    private var subtitleMenu: some View {
        TVCircleMenuButton(
            icon: "captions.bubble",
            title: AppLanguage.string(.detailSubtitles, locale: locale),
            accessibilityLabel: AppLanguage.string(.detailSubtitlesSpoken(subtitleValue), locale: locale),
            stabilizesFocusMotion: true,
            items: {
                [
                    TVActionPopoverItem(
                        id: "auto",
                        title: AppLanguage.string(.detailAuto, locale: locale),
                        detail: AppLanguage.string(.detailAutoSubtitles, locale: locale),
                        isSelected: selectedSubtitleTrackIndex == nil
                    ),
                    TVActionPopoverItem(
                        id: "off",
                        title: AppLanguage.string(.detailOff, locale: locale),
                        detail: AppLanguage.string(.detailOffDetail, locale: locale),
                        isSelected: selectedSubtitleTrackIndex == -1
                    ),
                ] + subtitleOptions.map { option in
                    TVActionPopoverItem(
                        id: "sub-\(option.stableId)",
                        title: option.title,
                        detail: option.detail,
                        isSelected: option.isSelected,
                        isEnabled: option.isSelectable && option.selectionIndex != nil
                    )
                }
            },
            onSelect: { item in
                switch item.id {
                case "auto":
                    onSelectSubtitleTrack(nil)
                case "off":
                    onSelectSubtitleTrack(-1)
                default:
                    let stableId = String(item.id.dropFirst("sub-".count))
                    if let option = subtitleOptions.first(where: { $0.stableId == stableId }),
                       let selectionIndex = option.selectionIndex {
                        onSelectSubtitleTrack(selectionIndex)
                    }
                }
            }
        )
        .disabled(isSubtitleDisabled)
    }

    private var editionValue: String {
        PlaybackEditions.displayLabel(
            currentEdition?.label ?? currentVersion?.editionDisplayLabel ?? PlaybackEditions.standardLabel,
            locale: locale
        )
    }

    private var versionValue: String {
        let value = DetailPlaybackFormatting.versionCompactLabel(currentVersion)
        return selectedVersionFileId == nil
            ? AppLanguage.string(.detailAutoSpoken(value), locale: locale)
            : value
    }

    private var audioValue: String {
        DetailPlaybackFormatting.audioValueLabel(
            version: currentVersion,
            selectedAudioTrackIndex: selectedAudioTrackIndex,
            annotateAuto: true
        )
    }

    private var subtitleValue: String {
        DetailPlaybackFormatting.subtitleValueLabel(
            version: currentVersion,
            selectedSubtitleTrackIndex: selectedSubtitleTrackIndex,
            autoContext: subtitleAutoContext
        )
    }

    private var audioOptions: [DetailPlaybackFormatting.AudioOption] {
        DetailPlaybackFormatting.audioOptions(
            version: currentVersion,
            selectedAudioTrackIndex: selectedAudioTrackIndex
        )
    }

    private var subtitleOptions: [DetailPlaybackFormatting.SubtitleOption] {
        DetailPlaybackFormatting.subtitleOptions(
            version: currentVersion,
            selectedSubtitleTrackIndex: selectedSubtitleTrackIndex,
            preferredLanguage: preferredSubtitleLanguage
        )
    }

    private var subtitleAutoContext: DetailPlaybackFormatting.SubtitleAutoContext {
        DetailPlaybackFormatting.SubtitleAutoContext(
            version: currentVersion,
            selectedAudioTrackIndex: selectedAudioTrackIndex,
            preferredLanguage: preferredSubtitleLanguage,
            // Device captions don't use Silo's fallback.
            fallbackLanguage: PlayerSettings.shared.subtitleMatchesSystemAppearance ? nil : subtitleFallbackLanguage,
            mode: subtitleMode,
            signature: subtitleSignature,
            showForced: showForcedSubtitles
        )
    }
}

/// Passive readout of the selected version, audio, and subtitles beside the
/// circular menus; adds no focus target.
struct TVPlaybackSelectionSummary: Equatable {
    let version: String?
    let audio: String?
    let subtitles: String?

    /// Built in the parent view's body; pass the view's `\.locale` so the
    /// readout follows the app language.
    static func make(
        currentVersion: FileVersion?,
        selectedVersionFileId: Int?,
        selectedAudioTrackIndex: Int?,
        selectedSubtitleTrackIndex: Int?,
        subtitleMode: String?,
        subtitleSignature: SubtitleTrackSignature?,
        preferredSubtitleLanguage: String?,
        subtitleFallbackLanguage: String? = nil,
        showForcedSubtitles: Bool,
        locale: Locale = AppLanguage.displayedLocale
    ) -> TVPlaybackSelectionSummary {
        guard let currentVersion else {
            return TVPlaybackSelectionSummary(
                version: nil,
                audio: nil,
                subtitles: nil
            )
        }
        func autoValue(_ value: String) -> String {
            AppLanguage.string(.detailAutoValue(value), locale: locale)
        }

        let versionDetail = DetailPlaybackFormatting.versionCompactLabel(currentVersion)
        let version = selectedVersionFileId == nil
            && !DetailPlaybackFormatting.versionCompactTokens(currentVersion).isEmpty
            ? autoValue(versionDetail)
            : versionDetail

        let resolvedAudio = DetailPlaybackFormatting.audioValueLabel(
            version: currentVersion,
            selectedAudioTrackIndex: selectedAudioTrackIndex,
            annotateAuto: false
        )
        let audio = selectedAudioTrackIndex == nil
            ? autoValue(resolvedAudio)
            : resolvedAudio

        let autoContext = DetailPlaybackFormatting.SubtitleAutoContext(
            version: currentVersion,
            selectedAudioTrackIndex: selectedAudioTrackIndex,
            preferredLanguage: preferredSubtitleLanguage,
            // Device captions don't use Silo's fallback.
            fallbackLanguage: PlayerSettings.shared.subtitleMatchesSystemAppearance ? nil : subtitleFallbackLanguage,
            mode: subtitleMode,
            signature: subtitleSignature,
            showForced: showForcedSubtitles
        )
        let subtitle: String
        if selectedSubtitleTrackIndex == nil {
            // Auto shows what it resolves to, or None when that is Off.
            subtitle = autoValue(
                DetailPlaybackFormatting.autoSubtitlePreview(version: currentVersion, context: autoContext)
                    ?? AppLanguage.string(.detailNone, locale: locale)
            )
        } else {
            subtitle = DetailPlaybackFormatting.subtitleValueLabel(
                version: currentVersion,
                selectedSubtitleTrackIndex: selectedSubtitleTrackIndex,
                autoContext: autoContext
            )
        }

        return TVPlaybackSelectionSummary(
            version: version,
            audio: audio,
            subtitles: subtitle
        )
    }
}

#endif
