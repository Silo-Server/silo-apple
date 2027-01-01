#if !os(tvOS)
import SwiftUI

/// Playback preferences screen in Silo's Theatre Glass visual system.
struct PlaybackSettingsView: View {
    @Bindable var viewModel: SettingsViewModel
    @State private var seekStore = SeekIntervalPreferences.shared
    @State private var navPrefs = AppNavPreferences.shared
    @State private var showResetConfirmation = false

    /// The app language, so a switch re-renders labels and formatted strings.
    @Environment(\.locale) private var locale

    var body: some View {
        TheatreGlassScrollPage {
            if viewModel.hasHeldPlaybackChanges {
                TheatreGlassHeldChangesCard(
                    retry: { await viewModel.retryHeldPlaybackChanges() },
                    discard: { await viewModel.discardHeldPlaybackChanges() },
                    message: viewModel.heldPlaybackChangesMessage
                )
            }

            if viewModel.playbackChangeWasRejected {
                rejectedChangeSection
            }

            videoQualitySection
            if LiveTVFeatureStore.shared.isEnabled { virtualChannelsSection }
            audioAndEpisodesSection
            skipIntervalsSection
            #if os(iOS)
            if !SiloRemoteDevices.shared.permissions.isEmpty { otherDevicesSection }
            #endif
            advancedSection

            if viewModel.hasPlaybackDeviceOverrides {
                resetSection
            }
        }
        .task {
            navPrefs.refresh()
            await seekStore.refresh()
        }
        // Reloads on another network, whose speed and limit differ.
        .task(id: BandwidthProbeScheduler.shared.connectionRevision) {
            await viewModel.loadPlaybackConnection()
        }
        .settingsPage(title: .settingsCategoryPlayback)
        .siloNavigationTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
        .alert(
            Text(.settingsPlaybackResetForDeviceConfirmTitle),
            isPresented: $showResetConfirmation
        ) {
            Button(.settingsSubtitlesResetConfirm, role: .destructive) {
                Task { await viewModel.resetPlaybackDeviceSettings() }
            }
            Button(.commonCancel, role: .cancel) {}
        } message: {
            Text(.settingsPlaybackResetForDeviceConfirmMessage)
        }
    }

    // MARK: - Video quality

    private var videoQualitySection: some View {
        TheatreGlassSection(
            title: .settingsPlaybackVideoQualitySection,
            footer: videoQualityFooter
        ) {
            choiceRow(
                .settingsControlResolution,
                .resolution,
                value: viewModel.qualityResolutionLabel,
                options: resolutionChoices
            )

            TheatreGlassDivider()

            choiceRow(
                .settingsControlBitrate,
                .maxBitrate,
                value: viewModel.maxBitrateLabel,
                options: maxBitrateChoices
            )

            #if os(iOS)
            TheatreGlassDivider()

            choiceRow(
                .settingsPlaybackCellularQuality,
                .cellularQuality,
                subtitle: .settingsPlaybackCellularQualityCaption,
                value: viewModel.cellularQualityLabel,
                options: cellularQualityChoices
            )
            #endif

            if viewModel.showsBufferingQualityMode {
                TheatreGlassDivider()

                TheatreGlassSegmentedRow(
                    title: SettingsViewModel.bufferingQualityTitle,
                    subtitle: .settingsPlaybackBufferingAutoCaption,
                    isCustom: !viewModel.usesProfileSetting(.bufferingQualityMode),
                    options: bufferingModeOptions,
                    selection: Binding(
                        get: { viewModel.bufferingQualityMode },
                        set: { viewModel.bufferingQualityMode = $0 }
                    )
                )
            }

            if viewModel.showsLiveBuffer {
                TheatreGlassDivider()

                TheatreGlassPickerRow(
                    title: .settingsLiveBufferTitle,
                    subtitle: .settingsLiveBufferHelp,
                    isCustom: !viewModel.usesProfileSetting(.liveBuffer),
                    value: viewModel.liveBufferLabel,
                    options: [SettingsChoice(id: SettingsViewModel.useProfileSettingTag, label: viewModel.liveBufferInheritedLabel)]
                        + viewModel.liveBufferChoices.map {
                            SettingsChoice(id: String($0), label: SettingsViewModel.liveBufferLabel($0))
                        },
                    selection: playbackSelection(.liveBuffer)
                )
            }

            if let limit = viewModel.learnedConnectionLimitText {
                TheatreGlassDivider()
                learnedLimitRow(limit)
            }

            if viewModel.showsConnectionGroup {
                TheatreGlassDivider()
                connectionSpeedRow

                // After a test that measured the direct path too.
                if viewModel.directSpeedLine(at: Date()) != nil {
                    TheatreGlassDivider()
                    directSpeedRow
                }
            }
        }
    }

    private var videoQualityFooter: LocalizedStringResource {
        var lines = [AppLanguage.string(.settingsPlaybackVideoQualityCaption, locale: locale)]
        if let error = viewModel.learnedLimitResetError {
            lines.append(AppLanguage.string(error, locale: locale))
        }
        if viewModel.directDeviceLimitReached {
            lines.append(AppLanguage.string(SettingsViewModel.directDeviceLimitMessage, locale: locale))
        }
        if let message = viewModel.connectionSpeedMessage {
            lines.append(AppLanguage.string(message, locale: locale))
        }
        return .verbatim(lines.joined(separator: "\n"))
    }

    private func learnedLimitRow(_ limit: String) -> some View {
        SettingsLabelValue {
            Text(verbatim: limit)
                .font(.callout)
                .foregroundStyle(Color.siloSettingsTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
        } value: {
            inlinePillButton(.settingsLearnedLimitReset, disabled: false) {
                Task { await viewModel.resetLearnedConnectionLimit() }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var connectionSpeedRow: some View {
        SettingsLabelValue {
            VStack(alignment: .leading, spacing: 2) {
                Text(SettingsViewModel.connectionSpeedTitle)
                    .font(.body.weight(.medium))
                    .foregroundStyle(Color.siloSettingsTextPrimary)
                // "measured 3 minutes ago" ticks forward while the screen stays open.
                TimelineView(.everyMinute) { context in
                    Text(verbatim: viewModel.connectionSpeedLine(at: context.date))
                        .font(.subheadline)
                        .foregroundStyle(Color.siloSettingsTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let budget = viewModel.autoBudgetText {
                    Text(verbatim: budget)
                        .font(.subheadline)
                        .foregroundStyle(Color.siloSettingsTextTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } value: {
            if viewModel.connectionSpeedSkippedText == nil {
                inlinePillButton(
                    viewModel.isTestingConnectionSpeed
                        ? SettingsViewModel.testingSpeedLabel
                        : SettingsViewModel.testSpeedAction,
                    disabled: viewModel.isTestingConnectionSpeed
                ) {
                    Task { await viewModel.testConnectionSpeed() }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    /// The direct path's speed, or that the last test found no direct path.
    /// Test speed on the row above measures both.
    private var directSpeedRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(SettingsViewModel.directSpeedTitle)
                .font(.body.weight(.medium))
                .foregroundStyle(Color.siloSettingsTextPrimary)
            TimelineView(.everyMinute) { context in
                Text(verbatim: viewModel.directSpeedLine(at: context.date) ?? "")
                    .font(.subheadline)
                    .foregroundStyle(Color.siloSettingsTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .accessibilityElement(children: .combine)
    }

    private func inlinePillButton(
        _ label: LocalizedStringResource,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(label)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(disabled ? Color.siloSettingsTextTertiary : Color.siloSettingsTextPrimary)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.085), in: Capsule(style: .continuous))
                .overlay {
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    // MARK: - Virtual channels

    private var virtualChannelsSection: some View {
        TheatreGlassSection(title: .settingsPlaybackVirtualChannelsSection) {
            TheatreGlassToggleRow(
                title: .settingsManifestTvOnScreenLogosLabel,
                subtitle: .settingsManifestTvOnScreenLogosDescription,
                isCustom: !viewModel.usesProfileSetting(.channelLogos),
                isOn: $viewModel.showsChannelLogos
            )

            if viewModel.showsChannelLogos {
                TheatreGlassDivider()

                TheatreGlassPickerRow(
                    title: .settingsPlaybackVirtualChannelsLogoHdrBrightness,
                    subtitle: .settingsPlaybackVirtualChannelsLogoHdrBrightnessHelp,
                    value: SettingsViewModel.channelLogoHDRBrightnessLabel(viewModel.playerSettings.channelLogoHDRBrightness),
                    options: PlayerSettings.channelLogoHDRBrightnessChoices.map {
                        SettingsChoice(id: String($0), label: SettingsViewModel.channelLogoHDRBrightnessLabel($0))
                    },
                    selection: $viewModel.channelLogoHDRBrightnessTag
                )
            }
        }
    }

    // MARK: - Audio & episodes

    private var audioAndEpisodesSection: some View {
        TheatreGlassSection(title: .settingsPlaybackAudioEpisodesSection) {
            choiceRow(
                .settingsControlAudioLanguage,
                .audioLanguage,
                value: audioLanguageLabel,
                options: audioLanguageChoices
            )

            TheatreGlassDivider()

            TheatreGlassSegmentedRow(
                title: .settingsPlaybackNextEpisode,
                subtitle: .settingsPlaybackNextEpisodeCaption,
                isCustom: viewModel.hasNextEpisodeDeviceOverride,
                options: nextEpisodeOptions,
                selection: $viewModel.nextEpisodeMode
            )

            TheatreGlassDivider()

            TheatreGlassSegmentedRow(
                title: .settingsControlIntros,
                isCustom: !viewModel.usesProfileSetting(.introSkipMode),
                options: introSkipOptions,
                selection: $viewModel.introSkipMode
            )

            TheatreGlassDivider()

            TheatreGlassToggleRow(
                title: .settingsManifestPlaybackAutoSkipRecapLabel,
                isCustom: !viewModel.usesProfileSetting(.autoSkipRecap),
                isOn: $viewModel.skipRecaps
            )

            TheatreGlassDivider()

            TheatreGlassToggleRow(
                title: .settingsControlCredits,
                isCustom: !viewModel.usesProfileSetting(.autoSkipCredits),
                isOn: $viewModel.skipCredits
            )

            // The Mac player has no Next Up screen, so Still Watching does not apply there.
            #if !os(macOS)
            TheatreGlassDivider()

            TheatreGlassPickerRow(
                title: .settingsManifestPlayerPassoutThresholdLabel,
                value: SettingsViewModel.stillWatchingLabel(viewModel.stillWatchingThreshold),
                options: SettingsViewModel.stillWatchingChoices(including: viewModel.stillWatchingThreshold)
                    .map { SettingsChoice(id: $0.id, label: $0.label) },
                selection: $viewModel.stillWatchingSelection
            )
            #endif

            #if os(iOS)
            TheatreGlassDivider()

            TheatreGlassToggleRow(
                title: .settingsPlaybackBackgroundPlayback,
                isOn: $viewModel.backgroundPlaybackEnabled
            )
            #endif
        }
    }

    // MARK: - Skip intervals

    private var skipIntervalsSection: some View {
        TheatreGlassSection(
            title: .settingsSectionVideo,
            footer: skipIntervalsFooter
        ) {
            seekIntervalRow(
                title: .settingsControlSkipBack,
                media: .video,
                direction: .backward,
                surface: .videoPlayer
            )

            TheatreGlassDivider()

            seekIntervalRow(
                title: .settingsControlSkipForward,
                media: .video,
                direction: .forward,
                surface: .videoPlayer
            )

            if navPrefs.showAudiobooks {
                TheatreGlassDivider()

                seekIntervalRow(
                    title: .settingsSkipIntervalsPickerAudiobookBackApple,
                    media: .audiobook,
                    direction: .backward,
                    surface: .audiobook
                )

                TheatreGlassDivider()

                seekIntervalRow(
                    title: .settingsSkipIntervalsPickerAudiobookForwardApple,
                    media: .audiobook,
                    direction: .forward,
                    surface: .audiobook
                )
            }
        }
        .disabled(!seekStore.allowsEditing)
        .opacity(seekStore.allowsEditing ? 1 : 0.5)
    }

    private func seekIntervalRow(
        title: LocalizedStringResource,
        media: SeekMedia,
        direction: SeekDirection,
        surface: SeekIntervalSurface
    ) -> some View {
        let current = seekStore.seconds(direction, for: surface)
        return TheatreGlassPickerRow(
            title: title,
            value: .verbatim(SeekIntervalLabel.choiceLabel(current)),
            options: SeekIntervalContract.choices.map {
                SettingsChoice(id: String($0), label: .verbatim(SeekIntervalLabel.choiceLabel($0)))
            },
            selection: Binding(
                get: { String(seekStore.seconds(direction, for: surface)) },
                set: { newValue in
                    guard let seconds = Int(newValue) else { return }
                    seekStore.setInterval(seconds, media: media, direction: direction)
                }
            )
        )
    }

    private var skipIntervalsFooter: LocalizedStringResource? {
        var lines: [String] = []
        if let status = seekStore.statusMessage {
            lines.append(status)
        }
        let mediaList: [SeekMedia] = navPrefs.showAudiobooks ? [.video, .audiobook] : [.video]
        for media in mediaList {
            for direction in SeekDirection.allCases {
                if let error = seekStore.writeErrors[SeekIntervalContract.key(media, direction)] {
                    lines.append(error)
                }
            }
        }
        return lines.isEmpty ? nil : .verbatim(lines.joined(separator: "\n"))
    }

    #if os(iOS)
    /// The devices this phone always or never lets play something here, and
    /// the way back to being asked.
    private var otherDevicesSection: some View {
        let permissions = SiloRemoteDevices.shared.permissions
        return TheatreGlassSection(title: .remoteDevicesPermissions, footer: .remoteDevicesPermissionsHint) {
            ForEach(permissions) { permission in
                if permission.id != permissions.first?.id { TheatreGlassDivider() }
                SettingsLabelValue {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: permission.name)
                            .font(.body.weight(.medium))
                            .foregroundStyle(Color.siloSettingsTextPrimary)
                        Text(permission.allowed ? .remoteDevicesAlways : .remoteDevicesNever)
                            .font(.subheadline)
                            .foregroundStyle(Color.siloSettingsTextSecondary)
                    }
                    .accessibilityElement(children: .combine)
                } value: {
                    inlinePillButton(.remoteDevicesAskAgain, disabled: false) {
                        SiloRemoteDevices.shared.askAgain(permission)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
            }
        }
    }
    #endif

    // MARK: - Advanced & Reset

    private var advancedSection: some View {
        TheatreGlassSection {
            TheatreGlassNavigationRow(
                title: .settingsPlaybackAdvanced,
                subtitle: .settingsPlaybackAdvancedSubtitle,
                systemImage: "slider.horizontal.3"
            ) {
                PlaybackAdvancedSettingsView(viewModel: viewModel)
            }
        }
    }

    private var rejectedChangeSection: some View {
        TheatreGlassSection(
            title: .settingsHeldChangeHeader,
            footer: SettingsViewModel.rejectedPlaybackChangeMessage
        ) {
            TheatreGlassActionRow(title: .settingsPlaybackRejectedOk) {
                Task { await viewModel.acknowledgeRejectedPlaybackChange() }
            }
        }
    }

    private var resetSection: some View {
        TheatreGlassSection(footer: .settingsPlaybackResetForDeviceCaption) {
            TheatreGlassActionRow(
                title: .settingsPlaybackResetForDevice,
                isDestructive: true
            ) {
                showResetConfirmation = true
            }
        }
    }

    // MARK: - Options

    private func choiceRow(
        _ title: LocalizedStringResource,
        _ setting: ProfileBackedPlaybackSetting,
        subtitle: LocalizedStringResource? = nil,
        value: LocalizedStringResource,
        options: [SettingsChoice]
    ) -> some View {
        TheatreGlassPickerRow(
            title: title,
            subtitle: subtitle,
            isCustom: !viewModel.usesProfileSetting(setting),
            value: value,
            options: [useProfileSettingChoice] + options,
            selection: playbackSelection(setting)
        )
    }

    private func playbackSelection(_ setting: ProfileBackedPlaybackSetting) -> Binding<String> {
        Binding(
            get: { viewModel.playbackSelectionTag(setting) },
            set: { viewModel.selectPlayback($0, for: setting) }
        )
    }

    private var useProfileSettingChoice: SettingsChoice {
        SettingsChoice(id: SettingsViewModel.useProfileSettingTag, label: SettingsViewModel.useProfileSettingLabel)
    }

    private var resolutionChoices: [SettingsChoice] {
        SiloQualityPresets.resolutionChoices.map {
            SettingsChoice(id: $0, label: SiloQualityPresets.resolutionLabel($0))
        }
    }

    private var maxBitrateChoices: [SettingsChoice] {
        [SettingsChoice(id: SettingsViewModel.noBitrateLimitTag, label: SiloQualityPresets.noBitrateLimitLabel)]
            + viewModel.maxBitrateChoicesKbps.map {
                SettingsChoice(id: String($0), label: SiloQualityPresets.bitrateLabel($0))
            }
    }

    #if os(iOS)
    private var cellularQualityChoices: [SettingsChoice] {
        var choices: [SettingsChoice] = []
        if !viewModel.usesProfileSetting(.cellularQuality), viewModel.cellularQualityPresetId == nil {
            choices.append(SettingsChoice(
                id: SettingsViewModel.customQualityTag,
                label: viewModel.cellularQualityLabel
            ))
        }
        return choices + SiloQualityPresets.all.map { SettingsChoice(id: $0.id, label: $0.label) }
    }
    #endif

    private var audioLanguageLabel: LocalizedStringResource {
        let code = viewModel.audioLanguageChoiceID
        return audioLanguageChoices.first { $0.id == code }?.label ?? .verbatim(code)
    }

    private var audioLanguageChoices: [SettingsChoice] {
        let original = SettingPresentationMetadata.audioLanguageUnsetLabel(language: AppLanguage.language(of: locale))
        return [SettingsChoice(id: PlaybackPrefSentinel.originalLanguage, label: .verbatim(original))]
            + viewModel.audioLanguageOptions.map { SettingsChoice(id: $0.code, label: .verbatim($0.label)) }
    }

    private var bufferingModeOptions: [TheatreGlassSegmentedOption<BufferingQualityMode>] {
        [
            TheatreGlassSegmentedOption(id: .always, label: .settingsBufferingQualityAlways),
            TheatreGlassSegmentedOption(id: .ask, label: .settingsBufferingQualityAsk),
            TheatreGlassSegmentedOption(id: .never, label: .settingsBufferingQualityNever),
        ]
    }

    private var nextEpisodeOptions: [TheatreGlassSegmentedOption<NextEpisodeMode>] {
        viewModel.availableNextEpisodeModes.map { mode in
            TheatreGlassSegmentedOption(id: mode, label: mode.label)
        }
    }

    private var introSkipOptions: [TheatreGlassSegmentedOption<IntroSkipMode>] {
        [
            TheatreGlassSegmentedOption(id: .never, label: .settingsIntroSkipNever),
            TheatreGlassSegmentedOption(id: .ask, label: .settingsIntroSkipAsk),
            TheatreGlassSegmentedOption(id: .always, label: .settingsIntroSkipAlways),
        ]
    }
}

// MARK: - Playback Advanced subscreen

/// Local device capabilities and decoder/buffer settings kept out of the main
/// Playback screen so everyday playback controls stay scannable.
struct PlaybackAdvancedSettingsView: View {
    @Bindable var viewModel: SettingsViewModel
    @Environment(\.locale) private var locale

    var body: some View {
        TheatreGlassScrollPage {
            TheatreGlassSection(footer: .verbatim(advancedFooterText)) {
                TheatreGlassToggleRow(
                    title: .settingsManifestPlayerHdrEnabledLabel,
                    isOn: $viewModel.hdrEnabled
                )

                TheatreGlassDivider()

                TheatreGlassToggleRow(
                    title: .settingsManifestPlayerDolbyVisionEnabledLabel,
                    isOn: $viewModel.dolbyVisionEnabled
                )
                .disabled(!viewModel.hdrEnabled)
                .opacity(viewModel.hdrEnabled ? 1 : 0.45)

                TheatreGlassDivider()

                TheatreGlassToggleRow(
                    title: .settingsPlaybackLosslessAudio,
                    isOn: $viewModel.losslessAudioEnabled
                )

                if AetherObjectAudioPolicy.isAvailable {
                    TheatreGlassDivider()

                    TheatreGlassToggleRow(
                        title: .settingsPlaybackTrueHdAtmos,
                        isOn: $viewModel.trueHDAtmosEnabled
                    )
                }

                TheatreGlassDivider()

                TheatreGlassPickerRow(
                    title: .settingsPlaybackBufferAhead,
                    value: .verbatim(viewModel.bufferAhead.label),
                    options: BufferAheadMode.allCases.map {
                        SettingsChoice(id: $0.rawValue, label: .verbatim($0.label))
                    },
                    selection: Binding(
                        get: { viewModel.bufferAhead.rawValue },
                        set: { raw in
                            guard let mode = BufferAheadMode(rawValue: raw) else { return }
                            viewModel.bufferAhead = mode
                        }
                    )
                )

                TheatreGlassDivider()

                TheatreGlassPickerRow(
                    title: .settingsPlaybackDeinterlacing,
                    value: .verbatim(viewModel.deinterlaceMode.label),
                    options: DeinterlacePreference.allCases.map {
                        SettingsChoice(id: $0.rawValue, label: .verbatim($0.label))
                    },
                    selection: Binding(
                        get: { viewModel.deinterlaceMode.rawValue },
                        set: { raw in
                            guard let mode = DeinterlacePreference(rawValue: raw) else { return }
                            viewModel.deinterlaceMode = mode
                        }
                    )
                )

                TheatreGlassDivider()

                TheatreGlassSegmentedRow(
                    title: .settingsPlaybackDeinterlacingFieldRate,
                    options: DeinterlaceFieldRatePreference.allCases.map {
                        TheatreGlassSegmentedOption(id: $0, label: .verbatim($0.label))
                    },
                    selection: $viewModel.deinterlaceFieldRate
                )
                .disabled(viewModel.deinterlaceMode == .software)
            }
        }
        .settingsPage(title: .settingsPlaybackAdvanced)
        .siloNavigationTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
    }

    private var advancedFooterText: String {
        var text = SettingsViewModel.hdrFooterText
        text += " " + AppLanguage.string(.settingsPlaybackSurroundFooter, locale: locale)
        if AetherObjectAudioPolicy.isAvailable {
            text += " " + AppLanguage.string(.settingsPlaybackAtmosFooter, locale: locale)
        }
        return text
    }
}

struct SettingsChoice: Identifiable, Hashable {
    let id: String
    let label: LocalizedStringResource

    // `LocalizedStringResource` isn't `Hashable`; equal choices share an id.
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
#endif
