import SwiftUI

#if os(iOS) || os(macOS)
/// `Stepper` with a trailing value label that commits on every step.
private struct RangeSpinner<Value: Strideable>: View {
    let title: LocalizedStringResource
    @Binding var value: Value
    let range: ClosedRange<Value>
    let step: Value.Stride
    let display: (Value) -> String

    var body: some View {
        Stepper(
            value: $value,
            in: range,
            step: step
        ) {
            HStack {
                Text(title)
                Spacer()
                Text(display(value))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }
}

/// In-player settings, presented from `MobilePlayerControls` on iOS and from
/// the control bar's settings popover on the Mac.
/// Changes apply immediately: each row writes one setting through the view
/// model. Quality and subtitle appearance open sub-pages; the playback stats
/// have one section, with the overlay switch and a page of every stat. tvOS
/// uses `TVPlayerInfoHUD`.
struct PlayerSettingsSheet: View {
    let viewModel: PlayerViewModel
    let sleepTimer: SleepTimer
    /// Visibility of the stats annotation. A binding rather than a one-shot
    /// action because the overlay itself has no dismiss affordance — this row
    /// is both the on and the off switch. Nil hides the row.
    var statsOverlayVisible: Binding<Bool>?
    /// Explicit dismissal when embedded in a trailing inspector drawer, where
    /// `@Environment(\.dismiss)` would dismiss the parent player instead.
    var onDismiss: (() -> Void)? = nil
    /// Closes this sheet and starts moving subtitles on the picture. Nil hides
    /// the row, where the player cannot show that mode.
    var onMoveSubtitles: (() -> Void)?
    #if os(iOS)
    var onRotate: (() -> Void)?
    /// Nil hides the row: the live player has no touch lock.
    var onLockTouches: (() -> Void)?
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var subtitleMeasurement = SubtitleStackMeasurement()

    var body: some View {
        NavigationStack {
            List {
                #if os(iOS)
                playbackSection
                    .listRowInsets(verticalSizeClass == .compact
                        ? EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
                        : nil)
                videoSection
                #else
                videoSection
                playbackSection
                #endif
                subtitlesSection
                statsSection
            }
            #if os(iOS)
            .environment(\.defaultMinListRowHeight, 44)
            .contentMargins(.top, verticalSizeClass == .compact ? 0 : nil, for: .scrollContent)
            .navigationTitle(Text(.playerHudPlayback))
            #else
            .navigationTitle(Text(.playerSettingsSheetTitle))
            #endif
            .siloNavigationTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        if let onDismiss {
                            onDismiss()
                        } else {
                            dismiss()
                        }
                    } label: {
                        Text(.commonDone)
                    }
                }
            }
        }
        // The sheet floats over an always-dark player; pin dark so the
        // grouped list renders dark regardless of the app's scheme.
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var qualityRow: some View {
        if viewModel.hasQualityChoice {
            NavigationLink {
                qualityPage
            } label: {
                LabeledContent {
                    Text(activeQualityLabel)
                } label: {
                    Text(.optionsQuality)
                }
            }
        }
    }

    private var videoSection: some View {
        Section {
            #if os(macOS)
            qualityRow
            #endif
            Picker(selection: Binding(
                get: { viewModel.settings.videoGravity },
                set: { newValue in
                    viewModel.setVideoGravity(newValue)
                }
            )) {
                ForEach(VideoGravity.allCases, id: \.self) { gravity in
                    Text(gravity.label).tag(gravity)
                }
            } label: {
                Text(.playerHudAspect)
            }
        } header: {
            Text(.optionsTabVideo)
        }
    }

    private var activeQualityLabel: String {
        viewModel.activeQualityOption?.label
            ?? ApplePlaybackQuality.displayName(for: viewModel.activeQualityId)
    }

    private var qualityPage: some View {
        List {
            Section {
                ForEach(viewModel.qualityOptions) { option in
                    Button {
                        viewModel.switchQuality(option.id)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.label)
                                    .foregroundStyle(.primary)
                                if let subtitle = option.subtitle {
                                    Text(subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if option.id == viewModel.highlightedQualityOptionId {
                                Image(systemName: "checkmark")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(.tint)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .disabled(viewModel.isQualitySwitching)
                }
            } footer: {
                if viewModel.isQualitySwitching {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(.playerQualitySwitching)
                    }
                } else if let error = viewModel.qualitySwitchError {
                    Text(error)
                        .foregroundStyle(.red)
                }
            }
        }
        .navigationTitle(Text(.optionsQuality))
        .siloNavigationTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private var subtitlesSection: some View {
        let showsBrightness = viewModel.backendCapabilities.supportsSubtitleBrightness
            && viewModel.settings.offersSubtitleBrightness
        let showsPosition = onMoveSubtitles != nil && viewModel.subtitleMoveAvailability != .hidden
        if viewModel.backendCapabilities.supportsSubtitleStyling
            || showsBrightness
            || viewModel.backendCapabilities.supportsSubtitleDelay
            || showsPosition {
            Section {
                if viewModel.backendCapabilities.supportsSubtitleStyling {
                    NavigationLink {
                        subtitleAppearancePage
                    } label: {
                        LabeledContent {
                            Text(appearanceSummary)
                        } label: {
                            Text(.playerHudSubtitleAppearance)
                        }
                    }
                }

                if showsBrightness {
                    NavigationLink {
                        subtitleBrightnessPage
                    } label: {
                        LabeledContent {
                            Text(brightnessSummary)
                        } label: {
                            Text(.playerSubtitlesBrightness)
                        }
                    }
                }

                if viewModel.backendCapabilities.supportsSubtitleDelay {
                    RangeSpinner(
                        title: .playerSettingsSubtitleDelayTitle,
                        value: Binding(
                            get: { viewModel.settings.subtitleSyncMs },
                            set: { viewModel.setSubtitleSyncMilliseconds($0) }
                        ),
                        range: -10000...10000,
                        step: 100,
                        display: { formatMs($0) }
                    )
                }

                if showsPosition { positionRows }
            } header: {
                Text(.playerTracksSubtitles)
            } footer: {
                if showsPosition { Text(.playerSubtitlesMoveDeviceNote) }
            }
        }
    }

    @ViewBuilder
    private var positionRows: some View {
        let availability = viewModel.subtitleMoveAvailability
        let placement = viewModel.subtitlePlacement
        Button { onMoveSubtitles?() } label: {
            LabeledContent {
                Text(availability.reason ?? placement.label)
            } label: {
                Text(.playerSubtitlesMoveTitle)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(availability != .available)
        if availability == .available, placement.isMoved {
            Button(.playerSubtitlesMoveReset) { viewModel.settings.resetSubtitlePlace() }
        }
    }

    private var brightnessSummary: String {
        if viewModel.settings.subtitleMatchesSystemAppearance {
            return AppLanguage.string(.playerSubtitlesUsingDevice, locale: locale)
        }
        let range = viewModel.activeDynamicRange
        let rangeLabel = AppLanguage.string(range.shortLabelResource, locale: locale)
        let percent = LocaleFormat.percent(viewModel.settings.subtitleBrightness[range])
        return "\(rangeLabel) · \(percent)"
    }

    /// "Large · Box · Height 20"-style value label for the Appearance row.
    private var appearanceSummary: String {
        if viewModel.settings.subtitleMatchesSystemAppearance {
            return AppLanguage.string(.playerSubtitlesUsingDevice, locale: locale)
        }
        let appearance = viewModel.settings.subtitleAppearance
        return [
            appearance.fontSize.label,
            appearance.styleDescription,
            AppLanguage.string(viewModel.subtitlePlacement.label, locale: locale),
        ].joined(separator: " · ")
    }

    private var subtitleAppearancePage: some View {
        let matchesSystem = viewModel.settings.subtitleMatchesSystemAppearance
        return List {
            Section {
                SubtitleAppearancePreview(
                    appearance: viewModel.settings.effectiveSubtitleAppearance,
                    brightnessPercent: viewModel.activeSubtitleBrightness,
                    placement: viewModel.subtitlePlacement,
                    measurement: subtitleMeasurement,
                    isInPlayer: true
                )
                .listRowInsets(EdgeInsets())
            } footer: {
                if !matchesSystem && viewModel.settings.subtitleAppearance.isLowLegibilityRisk {
                    Text(.playerSubtitlesLowLegibility)
                }
            }

            Section {
                Toggle(isOn: Binding(
                    get: { viewModel.settings.subtitleMatchesSystemAppearance },
                    set: { enabled in
                        viewModel.setSubtitleMatchesSystemAppearance(enabled)
                    }
                )) {
                    Text(.playerSubtitlesUseDeviceSettings)
                }
                .tint(.siloSwitchOn)

                Toggle(isOn: Binding(
                    get: { viewModel.settings.subtitleUsesDeviceOverride },
                    set: { enabled in
                        Task { await viewModel.setSubtitleDeviceOverrideEnabled(enabled) }
                    }
                )) {
                    Text(.playerSubtitlesOnlyOnThisDevice)
                }
                .tint(.siloSwitchOn)
                .disabled(matchesSystem)
            } footer: {
                Text(matchesSystem
                     ? LocalizedStringResource.playerSubtitlesDeviceStyleNote
                     : .playerSubtitlesBuiltInStylingNote)
            }

            Section {
                Picker(selection: appearanceEnumBinding(\.fontSize, SubtitleFontSizePreset.self)) {
                    ForEach(SubtitleFontSizePreset.allCases) { option in
                        Text(option.label).tag(option.rawValue)
                    }
                } label: {
                    Text(.playerSubtitlesStyleFontSize)
                }

                Picker(selection: appearanceEnumBinding(\.fontFamily, SubtitleFontFamilyPreset.self)) {
                    ForEach(SubtitleFontFamilyPreset.allCases) { option in
                        Text(option.label).tag(option.rawValue)
                    }
                } label: {
                    Text(.playerSubtitlesStyleFontFamily)
                }

                Picker(selection: appearanceStringBinding(\.fontColor)) {
                    ForEach(SubtitleAppearance.fontColors, id: \.hex) { color in
                        Text(color.label).tag(color.hex)
                    }
                } label: {
                    Text(.playerSubtitlesStyleFontColor)
                }

                if viewModel.settings.offersSubtitleTextOpacity {
                    textOpacityRow
                }

                Toggle(isOn: appearanceBoolBinding(\.hasOutline)) {
                    Text(.playerSubtitlesStyleTextOutline)
                }
                .tint(.siloSwitchOn)

                Picker(selection: appearanceStringBinding(\.textOutlineColor)) {
                    ForEach(SubtitleAppearance.outlineColors, id: \.hex) { color in
                        Text(color.label).tag(color.hex)
                    }
                } label: {
                    Text(.playerSubtitlesStyleOutlineColor)
                }
                .disabled(!viewModel.settings.subtitleAppearance.hasOutline)
            } header: {
                Text(.playerSubtitlesStyleTextSection)
            }
            .disabled(matchesSystem)

            Section {
                Picker(selection: appearanceBackgroundStyleBinding) {
                    ForEach(SubtitleBackgroundStylePreset.selectableCases) { option in
                        Text(option.label).tag(option.rawValue)
                    }
                } label: {
                    Text(.playerSubtitlesStyleBackgroundStyle)
                }

                appearanceOpacityRow
                    .disabled(viewModel.settings.subtitleAppearance.backgroundStyle != .box)

                Picker(selection: appearanceStringBinding(\.backgroundColor)) {
                    ForEach(SubtitleAppearance.backgroundColors, id: \.hex) { color in
                        Text(color.label).tag(color.hex)
                    }
                } label: {
                    Text(.playerSubtitlesStyleBackgroundColorShort)
                }
                .disabled(viewModel.settings.subtitleAppearance.backgroundStyle != .box)
            } header: {
                Text(.playerSubtitlesStyleBackground)
            }
            .disabled(matchesSystem)

            Section {
                Picker(selection: presetBinding) {
                    if viewModel.chosenSubtitlePreset == nil {
                        Text(.playerSubtitlesMoveMoved).tag(SubtitlePositionPreset?.none)
                    }
                    ForEach(SubtitlePositionPreset.allCases) { option in
                        Text(option.label).tag(Optional(option))
                    }
                } label: {
                    Text(.playerSubtitlesStylePosition)
                }
            } header: {
                Text(.playerSubtitlesStyleLayoutSection)
            }
            .disabled(matchesSystem)

            // Live captions have presets only.
            if viewModel.settings.offersSubtitlePlace, !viewModel.isLiveChannelPlayback {
                placeSection
                    .disabled(matchesSystem || viewModel.subtitleMoveAvailability.reason != nil)
            }
        }
        .navigationTitle(Text(.playerSubtitlesAppearanceTitle))
        .siloNavigationTitleDisplayMode(.inline)
        .onAppear { viewModel.subtitlePanelMeasurement = subtitleMeasurement }
        .onDisappear { viewModel.subtitlePanelMeasurement = nil }
    }

    /// This device's place for the text, over the preset.
    private var placeSection: some View {
        let placement = viewModel.subtitlePlacement
        return Section {
            RangeSpinner(
                title: .playerSubtitlesMoveHeight,
                value: Binding(
                    get: { subtitleMeasurement.height(of: placement) },
                    set: { value in
                        guard let height = subtitleMeasurement.height(steppingTo: value, from: placement) else { return }
                        viewModel.settings.updateSubtitlePlace { $0.y = height }
                    }
                ),
                range: SubtitlePlace.yRange,
                step: 1,
                display: { LocaleFormat.integer($0) }
            )
            .disabled(!subtitleMeasurement.hasTravel)
            RangeSpinner(
                title: .playerSubtitlesMoveHorizontal,
                value: Binding(
                    get: { placement.shift },
                    set: { shift in viewModel.settings.updateSubtitlePlace { $0.x = shift } }
                ),
                range: SubtitlePlace.xRange,
                step: 1,
                display: { SubtitlePlacement.shiftLabel($0) }
            )
            Button(.playerSubtitlesMoveReset) { viewModel.settings.resetSubtitlePlace() }
        } footer: {
            Text(viewModel.subtitleMoveAvailability.reason ?? .playerSubtitlesMoveDeviceNote)
        }
    }

    private var presetBinding: Binding<SubtitlePositionPreset?> {
        Binding(
            get: { viewModel.chosenSubtitlePreset },
            set: { preset in
                if let preset { viewModel.pickSubtitlePreset(preset) }
            }
        )
    }

    private var subtitleBrightnessPage: some View {
        let matchesSystem = viewModel.settings.subtitleMatchesSystemAppearance
        let activeRange = viewModel.activeDynamicRange
        let otherRanges = SubtitleDynamicRange.allCases.filter { $0 != activeRange }
        return List {
            Section {
                SubtitleAppearancePreview(
                    appearance: viewModel.settings.effectiveSubtitleAppearance,
                    brightnessPercent: viewModel.activeSubtitleBrightness
                )
                .listRowInsets(EdgeInsets())
            } footer: {
                if !matchesSystem && viewModel.settings.subtitleBrightness.isLowLegibilityRisk(for: activeRange) {
                    Text(.playerSubtitlesLowLegibility)
                }
            }

            Section {
                Toggle(isOn: Binding(
                    get: { viewModel.settings.subtitleUsesDeviceOverride },
                    set: { enabled in
                        Task { await viewModel.setSubtitleDeviceOverrideEnabled(enabled) }
                    }
                )) {
                    Text(.playerSubtitlesOnlyOnThisDevice)
                }
                .tint(.siloSwitchOn)
                .disabled(matchesSystem)
            } footer: {
                Text(matchesSystem
                     ? LocalizedStringResource.playerSubtitlesDeviceStyleNote
                     : (viewModel.settings.subtitleUsesDeviceOverride
                        ? .settingsSubtitlesBrightnessScopeDeviceOnly
                        : .settingsSubtitlesBrightnessScopeProfile))
            }

            Section {
                brightnessField(
                    for: activeRange,
                    label: AppLanguage.string(
                        .playerSubtitlesBrightnessActiveRange(
                            AppLanguage.string(activeRange.shortLabelResource, locale: locale)
                        ),
                        locale: locale
                    )
                )
                // A new identity when the playing range changes, so a draft typed for one range
                // isn't committed to the next.
                .id(activeRange)

                ForEach(otherRanges) { range in
                    brightnessField(
                        for: range,
                        label: AppLanguage.string(range.settingsLabelResource, locale: locale)
                    )
                }
            } footer: {
                Text(.playerSubtitlesBrightnessNote)
            }
            .disabled(matchesSystem)
        }
        .navigationTitle(Text(.playerSubtitlesBrightness))
        .siloNavigationTitleDisplayMode(.inline)
    }

    private func brightnessField(for range: SubtitleDynamicRange, label: String) -> some View {
        PercentField(
            label: label,
            accessibilityLabelText: label,
            min: SubtitleBrightness.minPercent,
            value: viewModel.settings.subtitleBrightness[range]
        ) { newValue in
            guard viewModel.settings.subtitleBrightness[range] != newValue else { return }
            viewModel.updateSubtitleBrightness { $0[range] = newValue }
        }
    }

    private var appearanceOpacityRow: some View {
        PercentField(
            label: AppLanguage.string(.playerSubtitlesStyleOpacity, locale: locale),
            accessibilityLabelText: AppLanguage.string(.playerSubtitlesStyleBackgroundOpacityLabel, locale: locale),
            min: 0,
            value: viewModel.settings.subtitleAppearance.backgroundOpacity
        ) { newValue in
            guard viewModel.settings.subtitleAppearance.backgroundOpacity != newValue else { return }
            viewModel.updateSubtitleAppearance { $0.backgroundOpacity = newValue }
        }
    }

    private var textOpacityRow: some View {
        PercentField(
            label: AppLanguage.string(.playerSubtitlesStyleOpacity, locale: locale),
            accessibilityLabelText: AppLanguage.string(.playerSubtitlesStyleTextOpacityLabel, locale: locale),
            min: 1,
            value: viewModel.settings.subtitleAppearance.textOpacity
        ) { newValue in
            guard viewModel.settings.subtitleAppearance.textOpacity != newValue else { return }
            viewModel.updateSubtitleAppearance { $0.textOpacity = newValue }
        }
    }

    /// How the title plays: its speed, what follows it, and when to stop.
    private var playbackSection: some View {
        Section {
            if !viewModel.isWatchPartyPlayback, !viewModel.isLiveChannelPlayback {
                Picker(selection: Binding(
                    get: { viewModel.effectivePlaybackSpeed },
                    set: { viewModel.setPlaybackSpeed($0) }
                )) {
                    ForEach(viewModel.playbackSpeedChoices, id: \.self) { speed in
                        Text(verbatim: PlaybackSpeedOptions.label(speed)).tag(speed)
                    }
                } label: {
                    Text(.playerSettingsSpeed)
                }

                #if os(macOS)
                autoPlayRow
                #endif
            }

            #if os(iOS)
            qualityRow
            // Some of a channel's chapters have not aired yet.
            if !viewModel.isLiveChannelPlayback, !viewModel.chapters.isEmpty, viewModel.canRequestSeek {
                Menu {
                    PlayerChapterMenuItems(viewModel: viewModel, onChoose: onDismiss)
                } label: {
                    Label {
                        Text(.optionsChapters)
                    } icon: {
                        Image(systemName: "list.bullet")
                    }
                    .foregroundStyle(.white)
                }
                .menuOrder(.fixed)
            }
            #endif

            sleepTimerPicker

            if sleepTimer.isActive {
                LabeledContent {
                    Text(PlayerTimeFormatter.formatHMS(Double(sleepTimer.remainingSeconds)))
                        .monospacedDigit()
                } label: {
                    Text(.playerSleepTimerRemaining)
                }
            }

            #if os(iOS)
            if let onRotate {
                Button(action: onRotate) {
                    Label {
                        Text(PlayerOrientationCoordinator.shared.nextPlayerOrientation.rotateToLabel)
                    } icon: {
                        Image(systemName: "rectangle.landscape.rotate")
                    }
                    .foregroundStyle(.white)
                }
                .accessibilityHint(Text(.playerOrientationRotateHint))
                .accessibilityIdentifier("player.rotate")
            }

            if let onLockTouches {
                Button(action: onLockTouches) {
                    Label {
                        Text(.playerControlsLockTouches)
                    } icon: {
                        Image(systemName: "lock.fill")
                    }
                    .foregroundStyle(.white)
                }
                .accessibilityIdentifier("player.touch-lock")
            }

            if !viewModel.isWatchPartyPlayback, !viewModel.isLiveChannelPlayback { autoPlayRow }
            #endif
        } header: {
            #if os(macOS)
            Text(.playerHudPlayback)
            #endif
        }
    }

    @ViewBuilder
    private var autoPlayRow: some View {
        if viewModel.nextUpOffersAutoPlay {
            Toggle(isOn: Binding(
                get: { viewModel.settings.autoPlayNextEpisode },
                set: { viewModel.setNextUpAutoPlayEnabled($0) }
            )) {
                Text(.settingsControlAutoplay)
            }
            .tint(.siloSwitchOn)
        }
    }

    /// The stats in one place: the switch for the overlay, and a page with
    /// every row for when the overlay's short list is not enough.
    private var statsSection: some View {
        Section {
            if let statsOverlayVisible {
                Toggle(isOn: statsOverlayVisible) {
                    Text(.playerStatsOverlayNote)
                }
                .tint(.siloSwitchOn)
            }

            NavigationLink {
                technicalDetailsPage
            } label: {
                Text(.playerHudTechnicalDetails)
            }
        } header: {
            Text(.playerStatsTitle)
        }
    }

    /// Every stat, live, in the sections the other platforms use.
    private var technicalDetailsPage: some View {
        let stats = viewModel.playbackStats
        return List {
            if stats.hasRows {
                statsRows(stats.playbackRows, header: .playerHudPlayback)
                statsRows(stats.streamRows, header: .playerHudStream)
                statsRows(stats.engineRows, header: .playerStatsSectionEngine)
            } else {
                Text(.playerStatsAppearOnceStarted)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle(Text(.playerHudTechnicalDetails))
        .siloNavigationTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func statsRows(_ rows: [PlaybackStats.Row], header: LocalizedStringResource) -> some View {
        if !rows.isEmpty {
            Section {
                ForEach(rows) { row in
                    HStack(alignment: .firstTextBaseline) {
                        Text(row.label)
                        Spacer()
                        Text(row.value)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .multilineTextAlignment(.trailing)
                    }
                }
            } header: {
                Text(header)
            }
        }
    }

    // MARK: - Sleep timer

    private var sleepTimerPicker: some View {
        Picker(selection: Binding<Int>(
            get: { sleepTimer.selectedDurationOption },
            set: { newValue in
                if newValue == 0 {
                    sleepTimer.cancel()
                } else {
                    sleepTimer.start(minutes: newValue)
                }
            }
        )) {
            ForEach(SleepTimer.durationOptions, id: \.self) { minutes in
                Text(SleepTimer.durationLabel(minutes: minutes)).tag(minutes)
            }
        } label: {
            Text(.playerSleepTimerPickerTitle)
        }
    }

    // MARK: - Appearance bindings

    /// Choosing Box with a fully transparent background would render
    /// nothing; give it the default opacity so the choice takes effect.
    private var appearanceBackgroundStyleBinding: Binding<String> {
        Binding(
            get: { viewModel.settings.subtitleAppearance.backgroundStyle.rawValue },
            set: { rawValue in
                guard let style = SubtitleBackgroundStylePreset(rawValue: rawValue),
                      viewModel.settings.subtitleAppearance.backgroundStyle != style else { return }
                viewModel.updateSubtitleAppearance { next in
                    next.backgroundStyle = style
                    if style == .box && next.backgroundOpacity == 0 {
                        next.backgroundOpacity = SubtitleAppearance.default.backgroundOpacity
                    }
                }
            }
        )
    }

    private func appearanceStringBinding(_ keyPath: WritableKeyPath<SubtitleAppearance, String>) -> Binding<String> {
        Binding(
            get: { viewModel.settings.subtitleAppearance[keyPath: keyPath] },
            set: { value in
                viewModel.updateSubtitleAppearance { $0[keyPath: keyPath] = value }
            }
        )
    }

    private func appearanceBoolBinding(_ keyPath: WritableKeyPath<SubtitleAppearance, Bool>) -> Binding<Bool> {
        Binding(
            get: { viewModel.settings.subtitleAppearance[keyPath: keyPath] },
            set: { value in
                viewModel.updateSubtitleAppearance { $0[keyPath: keyPath] = value }
            }
        )
    }

    private func appearanceEnumBinding<Value>(
        _ keyPath: WritableKeyPath<SubtitleAppearance, Value>,
        _ type: Value.Type
    ) -> Binding<String> where Value: RawRepresentable, Value.RawValue == String {
        Binding(
            get: { viewModel.settings.subtitleAppearance[keyPath: keyPath].rawValue },
            set: { rawValue in
                guard let value = Value(rawValue: rawValue) else { return }
                viewModel.updateSubtitleAppearance { $0[keyPath: keyPath] = value }
            }
        )
    }

    // MARK: - Helpers

    private func formatMs(_ ms: Int) -> String {
        if ms == 0 { return LocaleFormat.integer(0) + " ms" }
        let sign = ms > 0 ? "+" : ""
        return "\(sign)\(LocaleFormat.integer(ms)) ms"
    }
}
#endif
