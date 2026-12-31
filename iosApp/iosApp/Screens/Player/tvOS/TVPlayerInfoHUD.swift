#if os(tvOS)
import SwiftUI

enum TVPlaybackDetail: Hashable, Identifiable {
    case chapters
    var id: Self { self }
}

enum TVPlayerMenu: Hashable {
    case info, audio, subtitles, playback

    var title: LocalizedStringResource {
        switch self {
        case .info: .optionsTabInfo
        case .audio: .optionsTabAudio
        case .subtitles: .optionsTabSubtitles
        case .playback: .playerHudPlayback
        }
    }

    var symbol: String {
        switch self {
        case .info: "info.circle"
        case .audio: "speaker.wave.2"
        case .subtitles: "captions.bubble"
        case .playback: "slider.horizontal.3"
        }
    }

    @MainActor
    static func controls(for player: PlayerViewModel) -> [Self] {
        var controls: [Self] = []
        // A trackless stream may still offer search, translation or transcription.
        if !player.subtitleTracks.isEmpty || player.subtitleSearchEnabled
            || SubtitleTranslateMenu.hasActionableSource(player) {
            controls.append(.subtitles)
        }
        if player.audioTracks.count > 1 { controls.append(.audio) }
        controls.append(.playback)
        return controls
    }
}

/// Info opens over everything. The other menus open above their button, with
/// the controls visible but outside the focus graph until dismissal.
struct TVPlayerInfoHUD: View {
    let viewModel: PlayerViewModel
    @State private var showSubtitleSearchMenu = false
    @State private var showAITranslateMenu = false
    @Environment(\.locale) private var locale

    private var subtitleMenuPresented: Bool {
        showSubtitleSearchMenu || showAITranslateMenu
    }

    var body: some View {
        panel
            .focusSection()
            .onExitCommand {
                viewModel.closeHUD()
            }
            .hiddenBehindPlayerDialog(subtitleMenuPresented)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .tvFocusCover(isPresented: subtitleMenuPresented) {
                if showAITranslateMenu {
                    SubtitleTranslateMenu(
                        viewModel: viewModel,
                        onDismiss: { showAITranslateMenu = false },
                        onJobStarted: { viewModel.closeHUD() }
                    )
                } else if showSubtitleSearchMenu {
                    SubtitleSearchMenu(
                        viewModel: viewModel,
                        onDismiss: { showSubtitleSearchMenu = false },
                        onDownloaded: { viewModel.closeHUD() }
                    )
                }
            }
            .onChange(of: needsDismissal, initial: true) { _, dismiss in
                // A provider probe or track refresh can remove the presenting button.
                if dismiss { viewModel.closeHUD() }
            }
    }

    private var needsDismissal: Bool {
        !subtitleMenuPresented && viewModel.tvMenu != .info
            && !TVPlayerMenu.controls(for: viewModel).contains(viewModel.tvMenu)
    }

    private var infoPanel: some View {
        let metadata = viewModel.metadata
        let title = metadata.primaryTitle.isEmpty ? viewModel.title : metadata.primaryTitle
        let facts = [
            [metadata.seriesTitle, metadata.episodeTag].compactMap { $0 },
            [metadata.year.map { LocaleFormat.integer($0, locale: locale) },
             viewModel.duration > 0 ? PlayerTimeFormatter.formatRuntime(viewModel.duration) : nil].compactMap { $0 },
            channelFacts
        ]
        return TVPlayerDetailsSheet(
            title: title,
            lines: facts.filter { !$0.isEmpty }.map { $0.joined(separator: " · ") }, // i18n-ignore: punctuation between facts
            overview: metadata.overview, stats: { viewModel.playbackStats }, onClose: viewModel.closeHUD
        )
    }

    private var channelFacts: [String] {
        guard let program = viewModel.liveChannelPlay?.program else { return [] }
        let store = LiveTVStore.shared
        return [store.stream.channel?.displayName,
                store.format(locale: locale).zonedTimeRange(program.startAt, program.endAt)].compactMap { $0 }
    }

    @ViewBuilder private var panel: some View {
        switch viewModel.tvMenu {
        case .info:
            infoPanel
        case .audio:
            HUDAudioPane(viewModel: viewModel)
                .playerMenuPosition()
        case .subtitles:
            HUDSubtitlesPane(
                viewModel: viewModel,
                showSubtitleSearchMenu: $showSubtitleSearchMenu,
                showAITranslateMenu: $showAITranslateMenu
            )
            .playerMenuPosition()
        case .playback:
            HUDVideoPane(viewModel: viewModel)
                .playerMenuPosition()
                .hiddenBehindPlayerDialog(viewModel.tvPlaybackDetail != nil)
                .tvFocusCover(item: viewModel.tvPlaybackDetail) { _ in
                    HUDChaptersPane(viewModel: viewModel, previews: viewModel.chapterPreviews)
                    .playerMenuPosition()
                    .onExitCommand { viewModel.tvPlaybackDetail = nil }
                }
                .onChange(of: viewModel.chapters.isEmpty) { _, empty in
                    if empty && viewModel.tvPlaybackDetail == .chapters {
                        viewModel.tvPlaybackDetail = nil
                    }
                }
        }
    }
}

extension View {
    /// Over the timeline, above the button that opened it, and inside the
    /// margins where the button is too far to the side.
    func playerMenuPosition() -> some View { modifier(TVPlayerMenuPosition()) }

    /// Hides a player menu while a dialog opened from it is up. Never fully
    /// clear: tvOS takes focus off a view that is, before the dialog is on
    /// screen, and closing the dialog then lands on the menu's first row.
    func hiddenBehindPlayerDialog(_ isHidden: Bool) -> some View {
        opacity(isHidden ? 0.02 : 1).environment(\.isBehindPlayerDialog, isHidden)
    }

    /// A dialog opened from a player menu, in the place the menu holds.
    func playerDialogCover<Item: Identifiable, Dialog: View>(
        item: Item?,
        @ViewBuilder content: @escaping (Item) -> Dialog
    ) -> some View {
        modifier(PlayerDialogCover(item: item, dialog: content))
    }
}

private struct TVPlayerMenuPosition: ViewModifier {
    @State private var width: CGFloat = 0
    @Environment(\.layoutDirection) private var direction

    func body(content: Content) -> some View {
        GeometryReader { proxy in
            content
                .environment(\.layoutDirection, direction)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                .padding(.leading, max(TVPlayerMetrics.margin, min(
                    TVPlayerMenuAnchor.shared.x, proxy.size.width - TVPlayerMetrics.margin - width
                )))
                .padding(.bottom, TVPlayerMetrics.menuBottom)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
        .ignoresSafeArea()
        // Buttons run left to right in every language. The menu itself doesn't.
        .mediaLayoutDirection()
    }
}

private struct PlayerDialogCover<Item: Identifiable, Dialog: View>: ViewModifier {
    let item: Item?
    @ViewBuilder let dialog: (Item) -> Dialog

    func body(content: Content) -> some View {
        content
            .tvFocusCover(item: item) { item in
                dialog(item)
                    .fixedSize(horizontal: false, vertical: true)
                    .playerMenuPosition()
            }
    }
}
#endif
