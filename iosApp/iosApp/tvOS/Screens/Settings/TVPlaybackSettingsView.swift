#if os(tvOS)
import SwiftUI

/// Unified tvOS Playback pane: Video quality, Audio & episodes (with combined
/// Next episode + Skip recaps), Skip intervals, Advanced overlay, and scoped
/// Reset playback for this device.
struct TVPlaybackSettingsPane: View {
    @Bindable var viewModel: SettingsViewModel
    let detailFocus: FocusState<TVSettingsDetailFocus?>.Binding
    let presentPicker: (TVSettingsPickerRequest) -> Void
    let presentAdvanced: () -> Void
    let presentResetConfirmation: () -> Void

    @Environment(\.locale) private var locale
    @State private var seekIntervals = SeekIntervalPreferences.shared
    @State private var navPrefs = AppNavPreferences.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if viewModel.hasHeldPlaybackChanges {
                TVHeldSettingChangesRows(
                    retry: { await viewModel.retryHeldPlaybackChanges() },
                    discard: { await viewModel.discardHeldPlaybackChanges() },
                    message: viewModel.heldPlaybackChangesMessage
                )
            }

            if viewModel.playbackChangeWasRejected {
                rejectedChangeRows
            }

            videoQualitySection
            if LiveTVFeatureStore.shared.isEnabled {
                TVSettingsSectionHeader(.settingsPlaybackVirtualChannelsSection)
                TVSettingsToggleRow(
                    title: .settingsPlaybackVirtualChannelsMatchFrameRate,
                    isOn: viewModel.playerSettings.channelMatchFrameRate
                ) { viewModel.playerSettings.channelMatchFrameRate.toggle() }
                .focused(detailFocus, equals: .channelMatchFrameRate)

                TVSettingsToggleRow(
                    title: .settingsPlaybackVirtualChannelsMatchDynamicRange,
                    isOn: viewModel.playerSettings.channelMatchDynamicRange
                ) { viewModel.playerSettings.channelMatchDynamicRange.toggle() }
                .focused(detailFocus, equals: .channelMatchDynamicRange)

                TVSettingsToggleRow(
                    title: .settingsManifestTvOnScreenLogosLabel,
                    isOn: viewModel.showsChannelLogos,
                    isCustom: !viewModel.usesProfileSetting(.channelLogos)
                ) { viewModel.showsChannelLogos.toggle() }
                .focused(detailFocus, equals: .channelLogos)

                if viewModel.showsChannelLogos {
                    TVSettingsPickerRow(
                        title: .settingsPlaybackVirtualChannelsLogoHdrBrightness,
                        value: SettingsViewModel.channelLogoHDRBrightnessLabel(viewModel.playerSettings.channelLogoHDRBrightness)
                    ) { showPicker(.channelLogoHDRBrightness) }
                    .focused(detailFocus, equals: .channelLogoHDRBrightness)
                }
            }
            audioAndEpisodesSection
            skipIntervalsSection
            advancedAndResetSection
        }
        .task {
            navPrefs.refresh()
            await seekIntervals.refresh()
        }
        // Reloads on another network, whose speed and limit differ.
        .task(id: BandwidthProbeScheduler.shared.connectionRevision) {
            await viewModel.loadPlaybackConnection()
        }
    }

    // MARK: - Video quality

    @ViewBuilder
    private var videoQualitySection: some View {
        TVSettingsSectionHeader(.settingsPlaybackVideoQualitySection)

        TVSettingsPickerRow(
            title: .settingsControlResolution,
            value: viewModel.qualityResolutionLabel,
            isCustom: !viewModel.usesProfileSetting(.resolution)
        ) { showPicker(.resolution) }
        .focused(detailFocus, equals: .top)

        TVSettingsPickerRow(
            title: .settingsControlBitrate,
            value: viewModel.maxBitrateLabel,
            isCustom: !viewModel.usesProfileSetting(.maxBitrate)
        ) { showPicker(.maxBitrate) }
        .focused(detailFocus, equals: .playbackMaxBitrate)

        if viewModel.showsBufferingQualityMode {
            TVSettingsSegmentedCycleRow(
                title: SettingsViewModel.bufferingQualityTitle,
                isCustom: !viewModel.usesProfileSetting(.bufferingQualityMode),
                options: bufferingModeOptions,
                selection: viewModel.bufferingQualityMode
            ) { mode in
                viewModel.bufferingQualityMode = mode
            }
            .focused(detailFocus, equals: .playbackBufferingQualityMode)
        }

        if viewModel.showsLiveBuffer {
            TVSettingsPickerRow(
                title: .settingsLiveBufferTitle,
                value: viewModel.liveBufferLabel,
                isCustom: !viewModel.usesProfileSetting(.liveBuffer)
            ) { showPicker(.liveBuffer) }
            .focused(detailFocus, equals: .playbackLiveBuffer)
        }

        if let limit = viewModel.learnedConnectionLimitText {
            Button {
                Task { await resetLearnedLimit() }
            } label: {
                HStack(spacing: 16) {
                    Text(verbatim: limit)
                        .font(.system(size: 24, weight: .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 16)
                    Text(.settingsLearnedLimitReset)
                        .font(.system(size: 23, weight: .semibold))
                }
            }
            .buttonStyle(TVSettingsPaneRowStyle())
            .focused(detailFocus, equals: .playbackLearnedLimitReset)
        }

        if let error = viewModel.learnedLimitResetError {
            TVSettingsWarningFooter(error)
        }

        if viewModel.directDeviceLimitReached {
            TVSettingsWarningFooter(SettingsViewModel.directDeviceLimitMessage)
        }

        if viewModel.showsConnectionGroup {
            Button {
                Task { await viewModel.testConnectionSpeed() }
            } label: {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(SettingsViewModel.connectionSpeedTitle)
                            .font(.system(size: 25, weight: .medium))
                        TimelineView(.everyMinute) { context in
                            Text(verbatim: viewModel.connectionSpeedLine(at: context.date))
                                .font(.system(size: 20))
                                .opacity(0.68)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        // After a Test speed that measured the direct path too.
                        // Inside the row, so the pane gains no stop.
                        if viewModel.directSpeedLine(at: Date()) != nil {
                            Text(SettingsViewModel.directSpeedTitle)
                                .font(.system(size: 25, weight: .medium))
                                .padding(.top, 8)
                            TimelineView(.everyMinute) { context in
                                Text(verbatim: viewModel.directSpeedLine(at: context.date) ?? "")
                                    .font(.system(size: 20))
                                    .opacity(0.68)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                            }
                        }
                    }
                    Spacer(minLength: 16)
                    if viewModel.connectionSpeedSkippedText == nil {
                        Text(viewModel.isTestingConnectionSpeed
                            ? SettingsViewModel.testingSpeedLabel
                            : SettingsViewModel.testSpeedAction)
                        .font(.system(size: 23, weight: .semibold))
                    }
                }
            }
            .buttonStyle(TVSettingsPaneRowStyle())
            .disabled(viewModel.connectionSpeedSkippedText != nil)
            .disabledWhileBusy(viewModel.isTestingConnectionSpeed)
            .focused(detailFocus, equals: .playbackConnectionSpeedTest)

            if let message = viewModel.connectionSpeedMessage {
                TVSettingsWarningFooter(message)
            }
        }
    }

    /// Resets the limit. The row then disappears, so focus moves cleanly to
    /// the row above instead of being left on nothing.
    private func resetLearnedLimit() async {
        await viewModel.resetLearnedConnectionLimit()
        if viewModel.learnedConnectionLimit == nil,
           detailFocus.wrappedValue == .playbackLearnedLimitReset {
            detailFocus.wrappedValue = viewModel.showsLiveBuffer
                ? .playbackLiveBuffer
                : viewModel.showsBufferingQualityMode ? .playbackBufferingQualityMode : .playbackMaxBitrate
        }
    }

    // MARK: - Audio & episodes

    @ViewBuilder
    private var audioAndEpisodesSection: some View {
        TVSettingsSectionHeader(.settingsPlaybackAudioEpisodesSection)

        TVSettingsPickerRow(
            title: .settingsControlAudioLanguage,
            value: TVSettingsOptions.label(
                for: viewModel.audioLanguageChoiceID,
                in: TVSettingsOptions.audioLanguage(viewModel.audioLanguageOptions, language: AppLanguage.language(of: locale))
            ),
            isCustom: !viewModel.usesProfileSetting(.audioLanguage)
        ) { showPicker(.audioLanguage) }
        .focused(detailFocus, equals: .playbackAudioLanguage)

        TVSettingsSegmentedCycleRow(
            title: .settingsPlaybackNextEpisode,
            isCustom: viewModel.hasNextEpisodeDeviceOverride,
            options: viewModel.availableNextEpisodeModes.map {
                TVSegmentedOption(id: $0, label: $0.label)
            },
            selection: viewModel.nextEpisodeMode
        ) { mode in
            viewModel.nextEpisodeMode = mode
        }
        .focused(detailFocus, equals: .playbackNextEpisode)

        TVSettingsSegmentedCycleRow(
            title: .settingsControlIntros,
            isCustom: !viewModel.usesProfileSetting(.introSkipMode),
            options: introSkipOptions,
            selection: viewModel.introSkipMode
        ) { mode in
            viewModel.introSkipMode = mode
        }
        .focused(detailFocus, equals: .playbackIntroSkipMode)

        TVSettingsToggleRow(
            title: .settingsManifestPlaybackAutoSkipRecapLabel,
            isOn: viewModel.skipRecaps,
            isCustom: !viewModel.usesProfileSetting(.autoSkipRecap)
        ) {
            viewModel.skipRecaps.toggle()
        }
        .focused(detailFocus, equals: .playbackSkipRecaps)

        TVSettingsToggleRow(
            title: .settingsControlCredits,
            isOn: viewModel.skipCredits,
            isCustom: !viewModel.usesProfileSetting(.autoSkipCredits)
        ) {
            viewModel.skipCredits.toggle()
        }
        .focused(detailFocus, equals: .playbackSkipCredits)

        TVSettingsPickerRow(
            title: .settingsManifestPlayerPassoutThresholdLabel,
            value: SettingsViewModel.stillWatchingLabel(viewModel.stillWatchingThreshold)
        ) { showPicker(.stillWatching) }
        .focused(detailFocus, equals: .playbackStillWatching)
    }

    // MARK: - Skip intervals

    @ViewBuilder
    private var skipIntervalsSection: some View {
        TVSettingsSectionHeader(.settingsSectionVideo)

        ForEach(SeekDirection.allCases, id: \.self) { direction in
            TVSettingsPickerRow(
                title: direction == .backward ? .settingsControlSkipBack : .settingsControlSkipForward,
                value: .verbatim(SeekIntervalLabel.choiceLabel(
                    seekIntervals.seconds(direction, for: .videoPlayer)
                ))
            ) { showPicker(.skipInterval(.video, direction)) }
            .focused(detailFocus, equals: Self.focus(.video, direction))
            .disabled(!seekIntervals.allowsEditing)
        }

        if navPrefs.showAudiobooks {
            ForEach(SeekDirection.allCases, id: \.self) { direction in
                TVSettingsPickerRow(
                    title: direction == .backward
                        ? .settingsSkipIntervalsPickerAudiobookBackApple
                        : .settingsSkipIntervalsPickerAudiobookForwardApple,
                    value: .verbatim(SeekIntervalLabel.choiceLabel(
                        seekIntervals.seconds(direction, for: .audiobook)
                    ))
                ) { showPicker(.skipInterval(.audiobook, direction)) }
                .focused(detailFocus, equals: Self.focus(.audiobook, direction))
                .disabled(!seekIntervals.allowsEditing)
            }
        }

        if let status = seekIntervals.statusMessage {
            TVSettingsFooter(.verbatim(status))
        }
        let mediaList: [SeekMedia] = navPrefs.showAudiobooks ? [.video, .audiobook] : [.video]
        ForEach(mediaList, id: \.self) { media in
            ForEach(SeekDirection.allCases, id: \.self) { direction in
                if let error = seekIntervals.writeErrors[SeekIntervalContract.key(media, direction)] {
                    TVSettingsWarningFooter(.verbatim(error))
                }
            }
        }
    }

    // MARK: - Advanced & Reset

    @ViewBuilder
    private var advancedAndResetSection: some View {
        TVSettingsSectionHeader(.settingsPlaybackAdvanced)

        Button(action: presentAdvanced) {
            HStack(spacing: 16) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 21, weight: .medium))
                VStack(alignment: .leading, spacing: 2) {
                    Text(.settingsPlaybackAdvanced)
                        .font(.system(size: 25, weight: .medium))
                    Text(.settingsPlaybackAdvancedSubtitle)
                        .font(.system(size: 18))
                        .opacity(0.62)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .font(.system(size: 17, weight: .semibold))
                    .opacity(0.55)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle())
        .focused(detailFocus, equals: .playbackAdvanced)

        if viewModel.hasPlaybackDeviceOverrides {
            Button(action: presentResetConfirmation) {
                HStack(spacing: 16) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 21, weight: .medium))
                    Text(.settingsPlaybackResetForDevice)
                        .font(.system(size: 25, weight: .medium))
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(TVSettingsPaneRowStyle(isDestructive: true))
            .focused(detailFocus, equals: .playbackResetForDevice)
        }
    }

    @ViewBuilder
    private var rejectedChangeRows: some View {
        TVSettingsSectionHeader(.settingsHeldChangeHeaderTv)

        Button {
            Task { await viewModel.acknowledgeRejectedPlaybackChange() }
        } label: {
            HStack(spacing: 16) {
                Text(.settingsPlaybackRejectedOk)
                    .font(.system(size: 25, weight: .medium))
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(TVSettingsPaneRowStyle())

        TVSettingsWarningFooter(SettingsViewModel.rejectedPlaybackChangeMessage)
    }

    // MARK: - Options & Pickers

    private var bufferingModeOptions: [TVSegmentedOption<BufferingQualityMode>] {
        [
            .init(id: .always, label: .optionsAuto, accessibilityLabel: .settingsBufferingQualityAlways),
            .init(id: .ask, label: .settingsPlaybackNextEpisodeAsk, accessibilityLabel: .settingsBufferingQualityAsk),
            .init(id: .never, label: .settingsBufferingQualityNever, accessibilityLabel: .settingsBufferingQualityNever),
        ]
    }

    private var introSkipOptions: [TVSegmentedOption<IntroSkipMode>] {
        [
            .init(id: .never, label: .settingsIntroSkipNever, accessibilityLabel: .settingsIntroSkipNever),
            .init(id: .ask, label: .settingsPlaybackNextEpisodeAsk, accessibilityLabel: .settingsIntroSkipAsk),
            .init(id: .always, label: .optionsAuto, accessibilityLabel: .settingsIntroSkipAlways),
        ]
    }

    private static func surface(_ media: SeekMedia) -> SeekIntervalSurface {
        media == .video ? .videoPlayer : .audiobook
    }

    private static func skipIntervalPickerTitle(_ media: SeekMedia, _ direction: SeekDirection) -> LocalizedStringResource {
        switch (media, direction) {
        case (.video, .backward): return .settingsSkipIntervalsPickerVideoBack
        case (.video, .forward): return .settingsSkipIntervalsPickerVideoForward
        case (.audiobook, .backward): return .settingsSkipIntervalsPickerAudiobookBackApple
        case (.audiobook, .forward): return .settingsSkipIntervalsPickerAudiobookForwardApple
        }
    }

    private static func focus(_ media: SeekMedia, _ direction: SeekDirection) -> TVSettingsDetailFocus {
        switch (media, direction) {
        case (.video, .backward): return .playbackVideoSkipBack
        case (.video, .forward): return .playbackVideoSkipForward
        case (.audiobook, .backward): return .playbackAudiobookSkipBack
        case (.audiobook, .forward): return .playbackAudiobookSkipForward
        }
    }

    private func showPicker(_ kind: PickerKind) {
        presentPicker(pickerRequest(for: kind))
    }

    private func pickerRequest(for kind: PickerKind) -> TVSettingsPickerRequest {
        switch kind {
        case .resolution:
            TVSettingsPickerRequest(
                title: .settingsControlResolution,
                options: [TVSettingsOptions.useProfileSetting] + TVSettingsOptions.resolution,
                selection: selection(.resolution)
            )
        case .maxBitrate:
            TVSettingsPickerRequest(
                title: .settingsControlBitrate,
                options: [TVSettingsOptions.useProfileSetting]
                    + TVSettingsOptions.maxBitrate(viewModel.maxBitrateChoicesKbps),
                selection: selection(.maxBitrate)
            )
        case .liveBuffer:
            TVSettingsPickerRequest(
                title: .settingsLiveBufferTitle,
                options: [TVSettingsOption(id: SettingsViewModel.useProfileSettingTag, label: viewModel.liveBufferInheritedLabel)]
                    + viewModel.liveBufferChoices.map {
                        TVSettingsOption(id: String($0), label: SettingsViewModel.liveBufferLabel($0))
                    },
                selection: selection(.liveBuffer)
            )
        case .channelLogoHDRBrightness:
            TVSettingsPickerRequest(
                title: .settingsPlaybackVirtualChannelsLogoHdrBrightness,
                options: PlayerSettings.channelLogoHDRBrightnessChoices.map {
                    TVSettingsOption(id: String($0), label: SettingsViewModel.channelLogoHDRBrightnessLabel($0))
                },
                selection: $viewModel.channelLogoHDRBrightnessTag
            )
        case .audioLanguage:
            TVSettingsPickerRequest(
                title: .settingsControlAudioLanguage,
                options: [TVSettingsOptions.useProfileSetting] + TVSettingsOptions.audioLanguage(
                    viewModel.audioLanguageOptions,
                    language: AppLanguage.language(of: locale)
                ),
                selection: selection(.audioLanguage)
            )
        case .stillWatching:
            TVSettingsPickerRequest(
                title: .settingsManifestPlayerPassoutThresholdLabel,
                options: SettingsViewModel.stillWatchingChoices(including: viewModel.stillWatchingThreshold)
                    .map { TVSettingsOption(id: $0.id, label: $0.label) },
                selection: $viewModel.stillWatchingSelection
            )
        case .skipInterval(let media, let direction):
            TVSettingsPickerRequest(
                title: Self.skipIntervalPickerTitle(media, direction),
                options: SeekIntervalContract.choices.map {
                    TVSettingsOption(id: String($0), label: .verbatim(SeekIntervalLabel.choiceLabel($0)))
                },
                selection: Binding(
                    get: { String(seekIntervals.seconds(direction, for: Self.surface(media))) },
                    set: { value in
                        guard let seconds = Int(value) else { return }
                        seekIntervals.setInterval(seconds, media: media, direction: direction)
                    }
                )
            )
        }
    }

    private func selection(_ setting: ProfileBackedPlaybackSetting) -> Binding<String> {
        Binding(
            get: { viewModel.playbackSelectionTag(setting) },
            set: { viewModel.selectPlayback($0, for: setting) }
        )
    }

    enum PickerKind {
        case resolution
        case maxBitrate
        case liveBuffer
        case channelLogoHDRBrightness
        case audioLanguage
        case stillWatching
        case skipInterval(SeekMedia, SeekDirection)
    }
}

// MARK: - Focus-Isolated Playback Advanced Overlay

/// Focus-isolated root modal for local hardware, HDR, audio passthrough,
/// buffer ahead (including `Minimal (4 segments)`), and deinterlacing controls.
struct TVPlaybackAdvancedOverlay: View {
    @Bindable var viewModel: SettingsViewModel
    let dismiss: () -> Void

    @Environment(\.locale) private var locale
    @Environment(\.resetFocus) private var resetFocus
    @Namespace private var overlayFocusScope
    @FocusState private var focusedRow: Row?

    private enum Row: Hashable {
        case hdr
        case dolbyVision
        case losslessAudio
        case trueHDAtmos
        case bufferAhead
        case deinterlacing
        case fieldRate
        case done
    }

    var body: some View {
        ZStack {
            Color.siloSettingsCanvas.opacity(0.88)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top, spacing: 24) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(.settingsPlaybackAdvanced)
                            .font(.system(size: 40, weight: .bold))
                            .foregroundStyle(Color.siloSettingsTextPrimary)
                        Text(.settingsPlaybackAdvancedSubtitle)
                            .font(.system(size: 19))
                            .foregroundStyle(Color.siloSettingsTextSecondary)
                    }

                    Spacer(minLength: 12)

                    Label(.settingsPickerMenuToClose, systemImage: "arrow.uturn.backward")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Color.siloSettingsTextSecondary)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 10)
                        .background(Color.white.opacity(0.055), in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(Color.siloSettingsGlassBorder, lineWidth: 1)
                        }
                }

                Rectangle()
                    .fill(Color.siloSettingsDivider)
                    .frame(height: 1)

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 10) {
                        TVSettingsToggleRow(
                            title: .settingsManifestPlayerHdrEnabledLabel,
                            isOn: viewModel.hdrEnabled
                        ) {
                            viewModel.hdrEnabled.toggle()
                        }
                        .focused($focusedRow, equals: .hdr)

                        TVSettingsToggleRow(
                            title: .settingsManifestPlayerDolbyVisionEnabledLabel,
                            isOn: viewModel.dolbyVisionEnabled
                        ) {
                            viewModel.dolbyVisionEnabled.toggle()
                        }
                        .disabled(!viewModel.hdrEnabled)
                        .opacity(viewModel.hdrEnabled ? 1 : 0.45)
                        .focused($focusedRow, equals: .dolbyVision)

                        TVSettingsToggleRow(
                            title: .settingsPlaybackLosslessAudio,
                            isOn: viewModel.losslessAudioEnabled
                        ) {
                            viewModel.losslessAudioEnabled.toggle()
                        }
                        .focused($focusedRow, equals: .losslessAudio)

                        if AetherObjectAudioPolicy.isAvailable {
                            TVSettingsToggleRow(
                                title: .settingsPlaybackTrueHdAtmos,
                                isOn: viewModel.trueHDAtmosEnabled
                            ) {
                                viewModel.trueHDAtmosEnabled.toggle()
                            }
                            .focused($focusedRow, equals: .trueHDAtmos)
                        }

                        Button(action: cycleBufferAhead) {
                            HStack(spacing: 16) {
                                Text(.settingsPlaybackBufferAhead)
                                    .font(.system(size: 25, weight: .medium))
                                Spacer(minLength: 16)
                                Text(verbatim: viewModel.bufferAhead.label)
                                    .font(.system(size: 23, weight: .semibold))
                                    .opacity(0.82)
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 17, weight: .semibold))
                                    .opacity(0.55)
                            }
                        }
                        .buttonStyle(TVSettingsPaneRowStyle())
                        .focused($focusedRow, equals: .bufferAhead)

                        TVSettingsSegmentedCycleRow(
                            title: .settingsPlaybackDeinterlacing,
                            options: DeinterlacePreference.allCases.map {
                                TVSegmentedOption(id: $0, label: .verbatim($0.label))
                            },
                            selection: viewModel.deinterlaceMode
                        ) { mode in
                            viewModel.deinterlaceMode = mode
                        }
                        .focused($focusedRow, equals: .deinterlacing)

                        TVSettingsSegmentedCycleRow(
                            title: .settingsPlaybackDeinterlacingFieldRate,
                            options: DeinterlaceFieldRatePreference.allCases.map {
                                TVSegmentedOption(id: $0, label: .verbatim($0.label))
                            },
                            selection: viewModel.deinterlaceFieldRate
                        ) { rate in
                            viewModel.deinterlaceFieldRate = rate
                        }
                        .focused($focusedRow, equals: .fieldRate)
                        .disabled(viewModel.deinterlaceMode == .software)

                        Button(action: dismiss) {
                            Text(.commonDone)
                                .font(.system(size: 24, weight: .semibold))
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                        .buttonStyle(TVSettingsPaneRowStyle())
                        .focused($focusedRow, equals: .done)
                        .padding(.top, 8)
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 8)
                }
                .clipped()

                Text(verbatim: footerText)
                    .font(.system(size: 18))
                    .foregroundStyle(Color.siloSettingsTextSecondary)
                    .lineLimit(2, reservesSpace: true)
            }
            .padding(34)
            .frame(width: 960, height: 780, alignment: .top)
            .background(
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .fill(Color.siloSurfaceElevated.opacity(0.98))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 30, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.58), radius: 48, y: 22)
        }
        .preferredColorScheme(.dark)
        .focusScope(overlayFocusScope)
        .focusSection()
        .defaultFocus($focusedRow, .hdr, priority: .userInitiated)
        .onAppear {
            focusedRow = .hdr
            Task { @MainActor in
                await Task.yield()
                resetFocus(in: overlayFocusScope)
                focusedRow = .hdr
            }
        }
        .onExitCommand(perform: dismiss)
    }

    private func cycleBufferAhead() {
        let all = BufferAheadMode.allCases
        if let index = all.firstIndex(of: viewModel.bufferAhead) {
            viewModel.bufferAhead = all[(index + 1) % all.count]
        } else {
            viewModel.bufferAhead = .automatic
        }
    }

    /// Describes the focused row. Empty for a row without a description.
    private var footerText: String {
        switch focusedRow {
        case .hdr, .dolbyVision:
            return SettingsViewModel.hdrFooterText
        case .losslessAudio:
            return AppLanguage.string(.settingsPlaybackSurroundFooter, locale: locale)
        case .trueHDAtmos:
            return AppLanguage.string(.settingsPlaybackAtmosFooter, locale: locale)
                + " " + AppLanguage.string(.settingsPlaybackAtmosReceiverFooter, locale: locale)
        case .bufferAhead, .deinterlacing, .fieldRate, .done, nil:
            return ""
        }
    }
}
#endif
