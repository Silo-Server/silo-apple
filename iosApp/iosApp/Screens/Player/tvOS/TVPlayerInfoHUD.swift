#if os(tvOS)
import SwiftUI

enum TVPlaybackDetail: Hashable {
    case chapters, info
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

    /// Space for the widest dialog each menu can present. Info sits above
    /// the timeline and Chapters uses the full width below the notices.
    var trailingClearance: CGFloat {
        switch self {
        case .info: 0
        case .audio: 570 + 80
        case .subtitles: 720 + 80
        case .playback: 1040 + 80
        }
    }

    @MainActor
    static func controls(for player: PlayerViewModel) -> [Self] {
        var controls: [Self] = []
        if player.audioTracks.count > 1 { controls.append(.audio) }
        // A trackless stream may still offer search, translation or transcription.
        if !player.subtitleTracks.isEmpty || player.subtitleSearchEnabled
            || SubtitleTranslateMenu.hasActionableSource(player) {
            controls.append(.subtitles)
        }
        controls.append(.playback)
        return controls
    }
}

/// Down during playback opens Info. The other menus open above the timeline,
/// with the transport visible but outside the focus graph until dismissal.
struct TVPlayerInfoHUD: View {
    let viewModel: PlayerViewModel
    @State private var showSubtitleSearchMenu = false
    @State private var showAITranslateMenu = false

    private var subtitleMenuPresented: Bool {
        showSubtitleSearchMenu || showAITranslateMenu
    }

    var body: some View {
        panel
            .focusSection()
            .onExitCommand {
                if viewModel.tvPlaybackDetail != nil {
                    viewModel.tvPlaybackDetail = nil
                } else {
                    viewModel.closeHUD()
                }
            }
            .disabled(subtitleMenuPresented)
            .opacity(subtitleMenuPresented ? 0 : 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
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
        VStack(alignment: .leading, spacing: 22) {
            HUDInfoPane(viewModel: viewModel)
            PlaybackIssueButton(viewModel: viewModel)
        }
            .padding(30)
            .frame(width: 1100)
            .tvPlayerGlassPanel(isDialog: false)
            .padding(.top, 60)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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
                .disabled(viewModel.tvPlaybackDetail != nil)
                .opacity(viewModel.tvPlaybackDetail == nil ? 1 : 0)
                .overlay {
                    switch viewModel.tvPlaybackDetail {
                    case .chapters:
                        HUDChaptersPane(viewModel: viewModel, previews: viewModel.chapterPreviews)
                            .playerMenuPosition()
                    case .info:
                        infoPanel
                    case nil:
                        EmptyView()
                    }
                }
                .onChange(of: viewModel.chapters.isEmpty) { _, empty in
                    if empty && viewModel.tvPlaybackDetail == .chapters {
                        viewModel.tvPlaybackDetail = nil
                    }
                }
        }
    }
}

private extension View {
    func playerMenuPosition() -> some View {
        padding(.horizontal, TVPlayerControls.transportHorizontalInset)
            .padding(.bottom, 256)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
    }
}
#endif
