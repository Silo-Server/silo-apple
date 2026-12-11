#if !os(tvOS)
import SwiftUI

enum PhonePlaybackSelectorKind: String, Identifiable {
    case edition
    case version
    case audio
    case subtitles

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .edition: return .detailEdition
        case .version: return .detailVersion
        case .audio: return .detailAudio
        case .subtitles: return .detailSubtitles
        }
    }

    /// The row's spoken label: its title, then the current `value`.
    func spokenLabel(_ value: String) -> LocalizedStringResource {
        switch self {
        case .edition: return .detailEditionSpoken(value)
        case .version: return .detailVersionSpoken(value)
        case .audio: return .detailAudioSpoken(value)
        case .subtitles: return .detailSubtitlesSpoken(value)
        }
    }

    var icon: String {
        switch self {
        case .edition: return "rectangle.stack"
        case .version: return "play.rectangle.on.rectangle"
        case .audio: return "speaker.wave.2"
        case .subtitles: return "captions.bubble"
        }
    }
}

/// Opaque, low-cost placeholder for the common version/audio/subtitle card.
/// It deliberately mirrors `PhonePlaybackSelectorRow`'s three rows so an
/// episode change never removes or inserts vertical space while networking.
/// Row metrics come from `PhonePlaybackSelectorMetrics`, so the placeholder
/// keeps matching the loaded card as Dynamic Type grows it.
struct PhonePlaybackSelectorSkeleton: View {
    /// Card height at the default text size; larger sizes only grow it.
    /// Three rows and two hairline dividers.
    static let standardHeight: CGFloat = 3 * PhonePlaybackSelectorMetrics.rowHeight + 1

    private let kinds: [PhonePlaybackSelectorKind] = [.version, .audio, .subtitles]

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var rowHeight = PhonePlaybackSelectorMetrics.rowHeight
    @ScaledMetric(relativeTo: .footnote) private var iconWidth = PhonePlaybackSelectorMetrics.iconWidth

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(kinds.enumerated()), id: \.element.id) { index, kind in
                if index > 0 {
                    Rectangle()
                        .fill(Color.white.opacity(0.06))
                        .frame(height: 0.5)
                        .padding(.leading, iconWidth + PhonePlaybackSelectorMetrics.iconSpacing)
                }

                if dynamicTypeSize.isAccessibilitySize {
                    stackedRow(kind)
                } else {
                    HStack(spacing: PhonePlaybackSelectorMetrics.iconSpacing) {
                        icon(kind)

                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Color.white.opacity(0.12))
                            .frame(width: kind == .subtitles ? 64 : 50, height: 10)

                        Spacer(minLength: 12)

                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Color.white.opacity(0.16))
                            .frame(width: skeletonValueWidth(for: kind), height: 10)
                    }
                    .frame(height: rowHeight)
                }
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: Self.standardHeight)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
                )
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func icon(_ kind: PhonePlaybackSelectorKind) -> some View {
        Image(systemName: kind.icon)
            .siloScaledFont(size: 13, weight: .semibold, relativeTo: .footnote)
            .foregroundStyle(Color.white.opacity(0.24))
            .frame(width: iconWidth, alignment: .leading)
    }

    /// The loaded card's accessibility-size row, with redacted text standing
    /// in for the title and value so both lines take their real height.
    private func stackedRow(_ kind: PhonePlaybackSelectorKind) -> some View {
        VStack(alignment: .leading, spacing: PhonePlaybackSelectorMetrics.stackedLineSpacing) {
            HStack(spacing: PhonePlaybackSelectorMetrics.iconSpacing) {
                icon(kind)
                Text(kind.title)
                    .siloScaledFont(size: 14, weight: .medium, relativeTo: .subheadline)
            }
            Text(.commonLoading)
                .siloScaledFont(size: 14, weight: .semibold, relativeTo: .subheadline)
        }
        .foregroundStyle(Color.white.opacity(0.16))
        .redacted(reason: .placeholder)
        .padding(.vertical, PhonePlaybackSelectorMetrics.stackedVerticalPadding)
        .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
    }

    private func skeletonValueWidth(for kind: PhonePlaybackSelectorKind) -> CGFloat {
        switch kind {
        case .version: return 126
        case .audio: return 102
        case .subtitles: return 42
        case .edition: return 82
        }
    }
}

/// Row geometry shared by the selector card and its loading placeholder.
/// Values are the default-text-size points; both views scale them.
enum PhonePlaybackSelectorMetrics {
    #if os(macOS)
    /// Pointer-sized rows keep the Mac detail header short enough to leave
    /// the backdrop and the seasons below it on the first screen.
    static let rowHeight: CGFloat = 38
    #else
    static let rowHeight: CGFloat = 44
    #endif
    static let iconWidth: CGFloat = 20
    static let iconSpacing: CGFloat = 10
    static let stackedLineSpacing: CGFloat = 4
    static let stackedVerticalPadding: CGFloat = 10
}

struct PhonePlaybackSelectorRow: View {
    let versions: [FileVersion]
    var variants: [PlaybackVariant]? = nil
    let currentVersion: FileVersion?
    let selectedVersionFileId: Int?
    let selectedAudioTrackIndex: Int?
    let selectedSubtitleTrackIndex: Int?
    /// The title's effective subtitle settings, for previewing what "Auto"
    /// plays. Off after the viewer picks Auto on the page: the title then
    /// inherits settings the page hasn't read yet, so the row says "Auto".
    var previewsAutoSubtitle = false
    var subtitleLanguage: String? = nil
    var subtitleMode: String? = nil
    var subtitleSignature: SubtitleTrackSignature? = nil
    var showForcedSubtitles = true
    let onSelectVersion: (Int?) -> Void
    /// Takes a `PlaybackEditions.Edition.id`; Version stays on Auto.
    let onSelectEdition: (String) -> Void
    let onSelectAudioTrack: (Int?) -> Void
    let onSelectSubtitleTrack: (Int?) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The values come from `DetailPlaybackFormatting` as strings in the app
    /// language; reading the locale re-renders them when it changes.
    @Environment(\.locale) private var locale
    @ScaledMetric(relativeTo: .subheadline) private var rowHeight = PhonePlaybackSelectorMetrics.rowHeight
    @ScaledMetric(relativeTo: .footnote) private var iconWidth = PhonePlaybackSelectorMetrics.iconWidth
    #if os(macOS)
    @State private var activeSelector: PhonePlaybackSelectorKind?
    /// Where along the clicked row the drop-down hangs from, as a fraction
    /// of its width: the click, or the trailing value and chevron when the
    /// row was opened from the keyboard.
    @State private var dropDownAnchorX: CGFloat = 1
    @State private var selectorRowWidth: CGFloat = 0
    #endif
    /// The subtitle options list the profile's preferred language first.
    @ObservedObject private var profilePrefs = ProfilePrefsStore.shared

    private var editions: [PlaybackEditions.Edition] {
        PlaybackEditions.editions(from: versions, variants: variants)
    }

    var body: some View {
        let _ = locale
        if currentVersion != nil, !selectorKinds.isEmpty {
            // Each row anchors its own menu (iOS) or drop-down (Mac); see
            // `selectorButton`.
            selectorCard
                .task { await profilePrefs.hydrateIfNeeded() }
        }
    }

    /// The "Auto" preview, or nil for a bare "Auto". Also nil when the
    /// player follows the device's caption settings, which the detail page
    /// can't predict.
    private var subtitleAutoContext: DetailPlaybackFormatting.SubtitleAutoContext? {
        guard previewsAutoSubtitle,
              !PlayerSettings.shared.subtitleMatchesSystemAppearance else { return nil }
        return DetailPlaybackFormatting.SubtitleAutoContext(
            version: currentVersion,
            selectedAudioTrackIndex: selectedAudioTrackIndex,
            preferredLanguage: subtitleLanguage,
            mode: subtitleMode,
            signature: subtitleSignature,
            showForced: showForcedSubtitles
        )
    }

    private func selectorPresentation(
        for kind: PhonePlaybackSelectorKind
    ) -> PhonePlaybackSelectorOptions {
        PhonePlaybackSelectorOptions(
            kind: kind,
            versions: versions,
            variants: variants,
            currentVersion: currentVersion,
            selectedVersionFileId: selectedVersionFileId,
            selectedAudioTrackIndex: selectedAudioTrackIndex,
            selectedSubtitleTrackIndex: selectedSubtitleTrackIndex,
            preferredSubtitleLanguage: profilePrefs.preferredSubtitleLanguage,
            onSelectVersion: { closeDropDown(); onSelectVersion($0) },
            onSelectEdition: { closeDropDown(); onSelectEdition($0) },
            onSelectAudioTrack: { closeDropDown(); onSelectAudioTrack($0) },
            onSelectSubtitleTrack: { closeDropDown(); onSelectSubtitleTrack($0) }
        )
    }

    /// Closes the Mac drop-down after a pick. An iOS menu closes itself.
    private func closeDropDown() {
        #if os(macOS)
        activeSelector = nil
        #endif
    }

    /// Settings-style rows: icon and label lead, value trails, chevron last.
    /// Rows never truncate and grow to fit the edition selector. At
    /// accessibility text sizes the value moves under the label, where it
    /// has the card's full width instead of whatever the label leaves.
    private var selectorCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(selectorKinds.enumerated()), id: \.element.id) { index, kind in
                if index > 0 {
                    Rectangle()
                        .fill(Color.white.opacity(0.08))
                        .frame(height: 0.5)
                        .padding(.leading, iconWidth + PhonePlaybackSelectorMetrics.iconSpacing)
                }

                selectorButton(kind) {
                    selectorRowContent(kind)
                        .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
                        .contentShape(Rectangle())
                }
            }
        }
        .padding(.horizontal, 14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.white.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.white.opacity(0.10), lineWidth: 0.5)
                )
        )
    }

    @ViewBuilder
    private func selectorRowContent(_ kind: PhonePlaybackSelectorKind) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: PhonePlaybackSelectorMetrics.stackedLineSpacing) {
                HStack(spacing: PhonePlaybackSelectorMetrics.iconSpacing) {
                    selectorIcon(kind)
                    selectorTitle(kind)
                    Spacer(minLength: 12)
                    selectorChevron(kind)
                }
                selectorValue(kind)
                    .lineLimit(3)
            }
            .padding(.vertical, PhonePlaybackSelectorMetrics.stackedVerticalPadding)
        } else {
            HStack(spacing: PhonePlaybackSelectorMetrics.iconSpacing) {
                selectorIcon(kind)
                selectorTitle(kind)

                Spacer(minLength: 12)

                selectorValue(kind)
                    .lineLimit(1)
                    .truncationMode(.middle)

                selectorChevron(kind)
            }
        }
    }

    private func selectorIcon(_ kind: PhonePlaybackSelectorKind) -> some View {
        Image(systemName: kind.icon)
            .siloScaledFont(size: 13, weight: .semibold, relativeTo: .footnote)
            .foregroundColor(.white.opacity(0.55))
            .frame(width: iconWidth, alignment: .leading)
    }

    private func selectorTitle(_ kind: PhonePlaybackSelectorKind) -> some View {
        Text(kind.title)
            .siloScaledFont(size: 14, weight: .medium, relativeTo: .subheadline)
            .foregroundColor(.white.opacity(0.72))
    }

    private func selectorValue(_ kind: PhonePlaybackSelectorKind) -> some View {
        Text(value(for: kind))
            .siloScaledFont(size: 14, weight: .semibold, relativeTo: .subheadline)
            .foregroundColor(.white)
    }

    /// Mac rows open a drop-down below them; iOS rows open a menu.
    #if os(macOS)
    private static let chevronSymbol = "chevron.down"
    #else
    private static let chevronSymbol = "chevron.up.chevron.down"
    #endif

    @ViewBuilder
    private func selectorChevron(_ kind: PhonePlaybackSelectorKind) -> some View {
        if isInteractive(kind) {
            Image(systemName: Self.chevronSymbol)
                .siloScaledFont(size: 11, weight: .bold, relativeTo: .caption2)
                .foregroundColor(.white.opacity(0.35))
        }
    }

    /// Wraps a layout's row/column in a button when that selector can
    /// actually be changed, and leaves it inert when it cannot.
    @ViewBuilder
    private func selectorButton<Content: View>(
        _ kind: PhonePlaybackSelectorKind,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if isInteractive(kind) {
            #if os(iOS)
            // The system menu sizes itself to the options, scrolls a long
            // list, and checks the current one.
            Menu {
                selectorPresentation(for: kind)
            } label: {
                content()
            }
            // Keep Auto at the top even when the menu opens upward.
            .menuOrder(.fixed)
            .menuStyle(.button)
            .buttonStyle(.plain)
            .accessibilityLabel(Text(kind.spokenLabel(value(for: kind))))
            #else
            Button { activeSelector = kind } label: { content() }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(kind.spokenLabel(value(for: kind))))
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { selectorRowWidth = $0 }
                // Opens from the click, not the middle of the wide row.
                .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                    guard selectorRowWidth > 0 else { return }
                    dropDownAnchorX = min(max(tap.location.x / selectorRowWidth, 0), 1)
                })
                .onChange(of: activeSelector) { _, selector in
                    // The next keyboard-opened drop-down starts at the value.
                    if selector == nil { dropDownAnchorX = 1 }
                }
                .popover(
                    isPresented: dropDownBinding(for: kind),
                    attachmentAnchor: .point(UnitPoint(x: dropDownAnchorX, y: 1)),
                    arrowEdge: .bottom
                ) {
                    selectorPresentation(for: kind)
                }
            #endif
        } else {
            content()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(kind.spokenLabel(value(for: kind))))
        }
    }

    #if os(macOS)
    /// Presents `kind`'s drop-down while it is the active selector.
    private func dropDownBinding(for kind: PhonePlaybackSelectorKind) -> Binding<Bool> {
        Binding(
            get: { activeSelector == kind },
            set: { isPresented in
                if !isPresented, activeSelector == kind { activeSelector = nil }
            }
        )
    }
    #endif

    private var selectorKinds: [PhonePlaybackSelectorKind] {
        var kinds: [PhonePlaybackSelectorKind] = []
        if shouldShowEditionSelector {
            kinds.append(.edition)
        }
        if shouldShowVersionValue {
            kinds.append(.version)
        }
        if shouldShowAudioValue {
            kinds.append(.audio)
        }
        if shouldShowSubtitleValue {
            kinds.append(.subtitles)
        }
        return kinds
    }

    private var shouldShowEditionSelector: Bool {
        editions.count > 1
    }

    private var shouldShowVersionValue: Bool {
        currentVersion != nil
    }

    private var shouldEnableVersionSelector: Bool {
        DetailPlaybackFormatting.shouldEnableVersionSelector(
            versions: versions,
            currentVersion: currentVersion,
            variants: variants
        )
    }

    private var shouldShowAudioValue: Bool {
        DetailPlaybackFormatting.shouldShowAudioValue(version: currentVersion)
    }

    private var shouldEnableAudioSelector: Bool {
        DetailPlaybackFormatting.shouldEnableAudioSelector(version: currentVersion)
    }

    private var shouldShowSubtitleValue: Bool {
        DetailPlaybackFormatting.shouldShowSubtitleValue(version: currentVersion)
    }

    private var shouldEnableSubtitleSelector: Bool {
        DetailPlaybackFormatting.shouldEnableSubtitleSelector(version: currentVersion)
    }

    private func isInteractive(_ kind: PhonePlaybackSelectorKind) -> Bool {
        switch kind {
        case .edition:
            return shouldShowEditionSelector
        case .version:
            return shouldEnableVersionSelector
        case .audio:
            return shouldEnableAudioSelector
        case .subtitles:
            return shouldEnableSubtitleSelector
        }
    }

    private func value(for kind: PhonePlaybackSelectorKind) -> String {
        switch kind {
        case .edition:
            let label = DetailPlaybackFormatting.currentEdition(
                versions: versions,
                currentVersion: currentVersion,
                variants: variants
            )?.label ?? currentVersion?.editionDisplayLabel ?? PlaybackEditions.standardLabel
            return PlaybackEditions.displayLabel(label, locale: locale)
        case .version:
            return DetailPlaybackFormatting.versionShortLabel(currentVersion)
        case .audio:
            return DetailPlaybackFormatting.audioValueLabel(
                version: currentVersion,
                selectedAudioTrackIndex: selectedAudioTrackIndex
            )
        case .subtitles:
            return DetailPlaybackFormatting.subtitleValueLabel(
                version: currentVersion,
                selectedSubtitleTrackIndex: selectedSubtitleTrackIndex,
                autoContext: subtitleAutoContext
            )
        }
    }
}

#if os(iOS)
/// Direct-menu Liquid Glass track droplets paired beside the primary Play
/// button on the flat Open iPhone Duo landscape cinema canvas.
///
/// Each selector (Edition, Version, Audio, Subtitles) owns its own interactive
/// Liquid Glass capsule inside a shared `GlassEffectContainer`, so tapping any
/// segment morphs only that droplet into its native SwiftUI `Menu` while its
/// siblings stay anchored beside Play. Retaining the last displayed segments
/// during brief episode-switch fetches avoids flashing a skeleton or making
/// the bar vanish and reappear.
struct PhonePlaybackSelectorPill: View {
    let versions: [FileVersion]
    var variants: [PlaybackVariant]? = nil
    let currentVersion: FileVersion?
    let selectedVersionFileId: Int?
    let selectedAudioTrackIndex: Int?
    let selectedSubtitleTrackIndex: Int?
    var previewsAutoSubtitle = false
    var subtitleLanguage: String? = nil
    var subtitleMode: String? = nil
    var subtitleSignature: SubtitleTrackSignature? = nil
    var showForcedSubtitles = true
    var isLoading = false
    let onSelectVersion: (Int?) -> Void
    let onSelectEdition: (String) -> Void
    let onSelectAudioTrack: (Int?) -> Void
    let onSelectSubtitleTrack: (Int?) -> Void

    private struct SegmentItem: Equatable, Identifiable {
        let kind: PhonePlaybackSelectorKind
        let value: String
        let isInteractive: Bool
        var id: PhonePlaybackSelectorKind { kind }
    }

    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var profilePrefs = ProfilePrefsStore.shared
    @Namespace private var glassNamespace
    /// Last loaded segments kept subtly dimmed during brief episode-switch
    /// fetches so the droplets morph into the new episode's tracks instead of
    /// disappearing into a skeleton and reappearing.
    @State private var cachedSegments: [SegmentItem] = []

    private var editions: [PlaybackEditions.Edition] {
        PlaybackEditions.editions(from: versions, variants: variants)
    }

    private var subtitleAutoContext: DetailPlaybackFormatting.SubtitleAutoContext? {
        guard previewsAutoSubtitle,
              !PlayerSettings.shared.subtitleMatchesSystemAppearance else { return nil }
        return DetailPlaybackFormatting.SubtitleAutoContext(
            version: currentVersion,
            selectedAudioTrackIndex: selectedAudioTrackIndex,
            preferredLanguage: subtitleLanguage,
            mode: subtitleMode,
            signature: subtitleSignature,
            showForced: showForcedSubtitles
        )
    }

    private var selectorKinds: [PhonePlaybackSelectorKind] {
        guard currentVersion != nil else { return [] }
        var kinds: [PhonePlaybackSelectorKind] = []
        if editions.count > 1 {
            kinds.append(.edition)
        }
        kinds.append(.version)
        if DetailPlaybackFormatting.shouldShowAudioValue(version: currentVersion) {
            kinds.append(.audio)
        }
        if DetailPlaybackFormatting.shouldShowSubtitleValue(version: currentVersion) {
            kinds.append(.subtitles)
        }
        return kinds
    }

    private func isInteractive(_ kind: PhonePlaybackSelectorKind) -> Bool {
        switch kind {
        case .edition:
            return editions.count > 1
        case .version:
            return DetailPlaybackFormatting.shouldEnableVersionSelector(
                versions: versions,
                currentVersion: currentVersion,
                variants: variants
            )
        case .audio:
            return DetailPlaybackFormatting.shouldEnableAudioSelector(version: currentVersion)
        case .subtitles:
            return DetailPlaybackFormatting.shouldEnableSubtitleSelector(version: currentVersion)
        }
    }

    private func segmentValue(for kind: PhonePlaybackSelectorKind) -> String {
        guard let currentVersion else { return "" }
        switch kind {
        case .edition:
            let label = DetailPlaybackFormatting.currentEdition(
                versions: versions,
                currentVersion: currentVersion,
                variants: variants
            )?.label ?? currentVersion.editionDisplayLabel
            return PlaybackEditions.displayLabel(label, locale: locale)
        case .version:
            let compactVideo = DetailPlaybackFormatting.versionCompactTokens(currentVersion).joined(separator: " ")
            return compactVideo.isEmpty
                ? DetailPlaybackFormatting.versionShortLabel(currentVersion)
                : compactVideo
        case .audio:
            return DetailPlaybackFormatting.audioCompactValueLabel(
                version: currentVersion,
                selectedAudioTrackIndex: selectedAudioTrackIndex
            ) ?? DetailPlaybackFormatting.audioValueLabel(
                version: currentVersion,
                selectedAudioTrackIndex: selectedAudioTrackIndex
            )
        case .subtitles:
            let fullSub = DetailPlaybackFormatting.subtitleValueLabel(
                version: currentVersion,
                selectedSubtitleTrackIndex: selectedSubtitleTrackIndex,
                autoContext: subtitleAutoContext
            )
            // Trim trailing format tag (e.g. "Auto: English · SRT" → "Auto: English")
            // inside the inline droplet; the direct menu shows every format detail.
            return fullSub.components(separatedBy: " · ").first ?? fullSub
        }
    }

    private var liveSegments: [SegmentItem] {
        guard currentVersion != nil else { return [] }
        return selectorKinds.map { kind in
            SegmentItem(
                kind: kind,
                value: segmentValue(for: kind),
                isInteractive: isInteractive(kind)
            )
        }
    }

    private var displayedSegments: [SegmentItem] {
        if !liveSegments.isEmpty {
            return liveSegments
        }
        return isLoading ? cachedSegments : []
    }

    private var showsInitialLoadingDroplet: Bool {
        displayedSegments.isEmpty && isLoading
    }

    private var isRefreshingCachedSegments: Bool {
        isLoading && liveSegments.isEmpty && !cachedSegments.isEmpty
    }

    private var liquidAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.80)
    }

    private func selectorOptions(for kind: PhonePlaybackSelectorKind) -> PhonePlaybackSelectorOptions {
        PhonePlaybackSelectorOptions(
            kind: kind,
            versions: versions,
            variants: variants,
            currentVersion: currentVersion,
            selectedVersionFileId: selectedVersionFileId,
            selectedAudioTrackIndex: selectedAudioTrackIndex,
            selectedSubtitleTrackIndex: selectedSubtitleTrackIndex,
            preferredSubtitleLanguage: profilePrefs.preferredSubtitleLanguage,
            onSelectVersion: onSelectVersion,
            onSelectEdition: onSelectEdition,
            onSelectAudioTrack: onSelectAudioTrack,
            onSelectSubtitleTrack: onSelectSubtitleTrack
        )
    }

    var body: some View {
        let _ = locale
        glassContainer {
            SelectorDropletFlowLayout(spacing: 8) {
                if showsInitialLoadingDroplet {
                    loadingDroplet
                } else {
                    ForEach(displayedSegments) { item in
                        dropletView(for: item)
                    }
                }
            }
            .animation(liquidAnimation, value: displayedSegments)
            .animation(liquidAnimation, value: showsInitialLoadingDroplet)
            .animation(liquidAnimation, value: isRefreshingCachedSegments)
        }
        .onChange(of: liveSegments, initial: true) { _, segments in
            if !segments.isEmpty {
                cachedSegments = segments
            } else if !isLoading {
                cachedSegments = []
            }
        }
        .onChange(of: isLoading) { _, loading in
            if !loading && liveSegments.isEmpty {
                cachedSegments = []
            }
        }
        .task { await profilePrefs.hydrateIfNeeded() }
    }

    @ViewBuilder
    private func glassContainer<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if #available(iOS 26.0, *) {
            // `spacing: 0` keeps adjacent track capsules visually distinct at
            // rest (no metaball merging across the 8pt gap) while still sharing
            // one container for matched-geometry transitions and menu morphs.
            GlassEffectContainer(spacing: 0) {
                content()
            }
        } else {
            content()
        }
    }

    private var loadingDroplet: some View {
        ProgressView()
            .controlSize(.small)
            .tint(.white.opacity(0.75))
            .frame(width: 52, height: 52)
            .siloGlass(in: Capsule(), tint: .black.opacity(0.24))
            .modifier(LiquidDropletIdentity(id: PhonePlaybackSelectorKind.version, namespace: glassNamespace))
            .accessibilityLabel(Text(.detailPlaybackOptionsLoading))
    }

    @ViewBuilder
    private func dropletView(for item: SegmentItem) -> some View {
        let dimming: Double = isRefreshingCachedSegments ? 0.58 : 1.0
        if item.isInteractive {
            Menu {
                selectorOptions(for: item.kind)
            } label: {
                segmentLabel(kind: item.kind, value: item.value, interactive: true)
                    .opacity(dimming)
            }
            .menuOrder(.fixed)
            .menuStyle(.button)
            .buttonStyle(.plain)
            .disabled(isRefreshingCachedSegments)
            .siloGlass(in: Capsule(), tint: .black.opacity(0.24), interactive: true)
            .modifier(LiquidDropletIdentity(id: item.kind, namespace: glassNamespace))
            .accessibilityLabel(Text(item.kind.spokenLabel(item.value)))
        } else {
            segmentLabel(kind: item.kind, value: item.value, interactive: false)
                .opacity(dimming)
                .siloGlass(in: Capsule(), tint: .black.opacity(0.24))
                .modifier(LiquidDropletIdentity(id: item.kind, namespace: glassNamespace))
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(item.kind.spokenLabel(item.value)))
        }
    }

    private func segmentLabel(kind: PhonePlaybackSelectorKind, value: String, interactive: Bool) -> some View {
        HStack(spacing: 5.5) {
            Image(systemName: kind.icon)
                .siloScaledFont(size: 12, weight: .semibold, relativeTo: .caption)
                .foregroundStyle(Color.white.opacity(interactive ? 0.68 : 0.52))

            Text(value)
                .siloScaledFont(size: 13, weight: .semibold, relativeTo: .footnote)
                .foregroundStyle(Color.white.opacity(interactive ? 0.94 : 0.78))
                .lineLimit(1)
                .truncationMode(.tail)
                .contentTransition(.opacity)

            if interactive {
                Image(systemName: "chevron.down")
                    .siloScaledFont(size: 9.5, weight: .bold, relativeTo: .caption2)
                    .foregroundStyle(Color.white.opacity(0.50))
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 52)
        .contentShape(Capsule())
    }
}

private struct LiquidDropletIdentity<ID: Hashable & Sendable>: ViewModifier {
    let id: ID
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .glassEffectID(id, in: namespace)
                .glassEffectTransition(.matchedGeometry)
        } else {
            content
        }
    }
}

/// Wrapping horizontal flow for Duo track droplets: keeps short droplets compact
/// on one row, wraps additional droplets onto a second row when space runs out,
/// and caps any single long droplet to the available width so its label truncates
/// cleanly instead of overflowing the hero canvas.
struct SelectorDropletFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let sizes = subviews.map { subview in
            subview.sizeThatFits(ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil))
        }
        return Self.computeFrames(itemSizes: sizes, maxWidth: maxWidth, spacing: spacing).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        let sizes = subviews.map { subview in
            subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
        }
        let layout = Self.computeFrames(itemSizes: sizes, maxWidth: maxWidth, spacing: spacing)
        for (index, frame) in layout.frames.enumerated() {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(width: frame.width, height: frame.height)
            )
        }
    }

    struct FlowResult: Equatable {
        let size: CGSize
        let frames: [CGRect]
    }

    static func computeFrames(itemSizes: [CGSize], maxWidth: CGFloat, spacing: CGFloat) -> FlowResult {
        var frames: [CGRect] = []
        frames.reserveCapacity(itemSizes.count)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0

        for rawSize in itemSizes {
            let width = maxWidth.isFinite ? min(rawSize.width, maxWidth) : rawSize.width
            let height = rawSize.height
            if maxWidth.isFinite, x > 0, x + width > maxWidth {
                maxRowWidth = max(maxRowWidth, x - spacing)
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(x: x, y: y, width: width, height: height))
            rowHeight = max(rowHeight, height)
            x += width + spacing
        }
        if x > 0 {
            maxRowWidth = max(maxRowWidth, x - spacing)
        }
        let totalWidth = maxWidth.isFinite ? min(maxRowWidth, maxWidth) : maxRowWidth
        return FlowResult(size: CGSize(width: max(0, totalWidth), height: y + rowHeight), frames: frames)
    }
}
#endif

/// A selector's options: the items of the row's menu on iOS, and the
/// drop-down's rows on the Mac.
private struct PhonePlaybackSelectorOptions: View {
    let kind: PhonePlaybackSelectorKind
    let versions: [FileVersion]
    let variants: [PlaybackVariant]?
    let currentVersion: FileVersion?
    let selectedVersionFileId: Int?
    let selectedAudioTrackIndex: Int?
    let selectedSubtitleTrackIndex: Int?
    let preferredSubtitleLanguage: String?
    let onSelectVersion: (Int?) -> Void
    let onSelectEdition: (String) -> Void
    let onSelectAudioTrack: (Int?) -> Void
    let onSelectSubtitleTrack: (Int?) -> Void

    @Environment(\.locale) private var locale
    #if os(macOS)
    /// Height of the Mac drop-down's rows; nil until first measured.
    @State private var macRowsHeight: CGFloat?
    #endif

    private var editions: [PlaybackEditions.Edition] {
        PlaybackEditions.editions(from: versions, variants: variants)
    }

    private var currentEdition: PlaybackEditions.Edition? {
        DetailPlaybackFormatting.currentEdition(
            versions: versions,
            currentVersion: currentVersion,
            variants: variants
        )
    }

    var body: some View {
        #if os(iOS)
        // The items of the row's native menu.
        optionContent
        #else
        macDropDown
        #endif
    }

    #if os(macOS)
    private static let macDropDownWidth: CGFloat = 400
    private static let macMaxListHeight: CGFloat = 440
    /// Scroll target for the checked row. Optional to match the row's `id`.
    private static let selectedRowID: String? = "selected"

    /// The options, dropping down from the selector row. Choosing one, a
    /// click outside, or Escape closes it. A popover takes its content's
    /// ideal size, which a `List` barely has, so the rows sit in a measured
    /// scroll view: it grows to fit them up to `macMaxListHeight`, then
    /// scrolls, opening at the checked row like a pop-up menu.
    private var macDropDown: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    optionContent
                }
                .padding(6)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                    macRowsHeight = $0
                }
            }
            .onChange(of: macRowsHeight != nil) {
                proxy.scrollTo(Self.selectedRowID, anchor: .center)
            }
        }
        .frame(width: Self.macDropDownWidth)
        .frame(height: macRowsHeight.map { min($0, Self.macMaxListHeight) })
        // The default glass takes on whatever is behind it, and the white
        // Play button just below the selectors washes out the rows.
        .presentationBackground(Color.siloSurfaceVariant.opacity(0.94))
    }
    #endif

    @ViewBuilder
    private var optionContent: some View {
        switch kind {
        case .edition:
            editionOptions
        case .version:
            versionOptions
        case .audio:
            audioOptions
        case .subtitles:
            subtitleOptions
        }
    }

    @ViewBuilder
    private var editionOptions: some View {
        Section {
            if editions.isEmpty {
                optionButton(
                    title: AppLanguage.string(.detailEditionStandard, locale: locale),
                    detail: nil,
                    isSelected: true,
                    isEnabled: false
                ) {}
            } else {
                ForEach(editions) { edition in
                    optionButton(
                        title: PlaybackEditions.displayLabel(edition.label, locale: locale),
                        detail: AppLanguage.string(.detailEditionVersionCount(edition.versions.count), locale: locale),
                        isSelected: currentEdition?.id == edition.id
                    ) {
                        onSelectEdition(edition.id)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var versionOptions: some View {
        Section {
            optionButton(
                title: AppLanguage.string(.detailAuto, locale: locale),
                detail: AppLanguage.string(.detailAutoVersion, locale: locale),
                isSelected: selectedVersionFileId == nil
            ) {
                onSelectVersion(nil)
            }
            ForEach(scopedVersions) { version in
                optionButton(
                    title: DetailPlaybackFormatting.versionPrimaryText(version),
                    detail: DetailPlaybackFormatting.versionSecondaryText(version),
                    isSelected: selectedVersionFileId == version.fileId
                ) {
                    onSelectVersion(version.fileId)
                }
            }
        }
    }

    private var scopedVersions: [FileVersion] {
        DetailPlaybackFormatting.versionSelectorVersions(
            versions: versions,
            currentVersion: currentVersion,
            variants: variants
        )
    }

    @ViewBuilder
    private var audioOptions: some View {
        Section {
            optionButton(
                title: AppLanguage.string(.detailAuto, locale: locale),
                detail: AppLanguage.string(.detailPickerFileDefaultTrack, locale: locale),
                isSelected: selectedAudioTrackIndex == nil
            ) {
                onSelectAudioTrack(nil)
            }
            let options = DetailPlaybackFormatting.audioOptions(
                version: currentVersion,
                selectedAudioTrackIndex: selectedAudioTrackIndex
            )
            if options.isEmpty {
                optionButton(
                    title: AppLanguage.string(.detailUnknown, locale: locale),
                    detail: AppLanguage.string(.detailNoAudioMetadata, locale: locale),
                    isSelected: false,
                    isEnabled: false
                ) {}
            } else {
                ForEach(options) { option in
                    optionButton(
                        title: option.title,
                        detail: option.detail,
                        isSelected: selectedAudioTrackIndex == option.ordinal
                    ) {
                        onSelectAudioTrack(option.ordinal)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var subtitleOptions: some View {
        Section {
            optionButton(
                title: AppLanguage.string(.detailAuto, locale: locale),
                detail: AppLanguage.string(.detailAutoSubtitles, locale: locale),
                isSelected: selectedSubtitleTrackIndex == nil
            ) {
                onSelectSubtitleTrack(nil)
            }
            optionButton(
                title: AppLanguage.string(.detailOff, locale: locale),
                detail: AppLanguage.string(.detailOffDetail, locale: locale),
                isSelected: selectedSubtitleTrackIndex == -1
            ) {
                onSelectSubtitleTrack(-1)
            }
            ForEach(DetailPlaybackFormatting.subtitleOptions(
                version: currentVersion,
                selectedSubtitleTrackIndex: selectedSubtitleTrackIndex,
                preferredLanguage: preferredSubtitleLanguage
            )) { option in
                optionButton(
                    title: option.title,
                    detail: option.detail,
                    isSelected: option.isSelected,
                    isEnabled: option.isSelectable
                ) {
                    if let selectionIndex = option.selectionIndex {
                        onSelectSubtitleTrack(selectionIndex)
                    }
                }
            }
        }
    }

    private func optionButton(
        title: String,
        detail: String?,
        isSelected: Bool,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        #if os(iOS)
        // In a menu, a Toggle draws the system checkmark, and a second Text
        // in its label becomes the item's subtitle.
        Toggle(isOn: Binding(get: { isSelected }, set: { _ in action() })) {
            Text(title)
            if let detail, !detail.isEmpty {
                Text(detail)
            }
        }
        .disabled(!isEnabled)
        #else
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .siloScaledFont(size: 16, weight: .semibold, relativeTo: .callout)
                        .foregroundColor(.siloOnSurface)
                        .lineLimit(2)
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .font(.siloCaption)
                            .foregroundColor(.siloSecondaryText)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark")
                        .siloScaledFont(size: 14, weight: .bold, relativeTo: .subheadline)
                        .foregroundColor(.siloOnSurface)
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(MacSelectorOptionButtonStyle())
        .id(isSelected ? Self.selectedRowID : nil)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.56)
        #endif
    }
}

#if os(macOS)
/// Highlights a Mac drop-down row under the pointer and while pressed.
private struct MacSelectorOptionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration)
    }

    private struct Row: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(highlightOpacity))
                )
                .onHover { isHovered = $0 }
        }

        private var highlightOpacity: Double {
            guard isEnabled else { return 0 }
            if configuration.isPressed { return 0.14 }
            return isHovered ? 0.08 : 0
        }
    }
}
#endif
#endif
