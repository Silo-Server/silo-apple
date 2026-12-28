#if os(tvOS)
import SwiftUI

enum TVPlaybackDetail: Hashable, Identifiable {
    case chapters, info
    var id: Self { self }
}

enum TVPlayerMenu: Hashable {
    case info, audio, subtitles, catchUp, playback

    var title: LocalizedStringResource {
        switch self {
        case .info: .optionsTabInfo
        case .audio: .optionsTabAudio
        case .subtitles: .optionsTabSubtitles
        case .catchUp: .watchCompanionButton
        case .playback: .playerHudPlayback
        }
    }

    var symbol: String {
        switch self {
        case .info: "info.circle"
        case .audio: "speaker.wave.2"
        case .subtitles: "captions.bubble"
        case .catchUp: "sparkles"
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
        case .catchUp, .playback: 1040 + 80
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
        if player.companionButton != nil { controls.append(.catchUp) }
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
        HUDInfoPane(viewModel: viewModel)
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
        case .catchUp:
            TVCompanionReader(viewModel: viewModel, companion: viewModel.companion)
                .playerMenuPosition()
        case .playback:
            HUDVideoPane(viewModel: viewModel)
                .playerMenuPosition()
                .hiddenBehindPlayerDialog(viewModel.tvPlaybackDetail != nil)
                .tvFocusCover(item: viewModel.tvPlaybackDetail) { detail in
                    Group {
                        switch detail {
                        case .chapters:
                            HUDChaptersPane(viewModel: viewModel, previews: viewModel.chapterPreviews)
                                .playerMenuPosition()
                        case .info:
                            infoPanel
                        }
                    }
                    .ignoresSafeArea()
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
    func playerMenuPosition() -> some View {
        padding(.horizontal, TVPlayerControls.transportHorizontalInset)
            .padding(.bottom, 256)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
    }

    /// Hides a player menu while a dialog opened from it is up. Never fully
    /// clear: tvOS takes focus off a view that is, before the dialog is on
    /// screen, and closing the dialog then lands on the menu's first row.
    func hiddenBehindPlayerDialog(_ isHidden: Bool) -> some View {
        opacity(isHidden ? 0.02 : 1)
    }

    /// A dialog opened from a player menu, in the place the menu holds.
    func playerDialogCover<Item: Identifiable, Dialog: View>(
        item: Item?,
        @ViewBuilder content: @escaping (Item) -> Dialog
    ) -> some View {
        modifier(PlayerDialogCover(item: item, dialog: content))
    }
}

/// The dialog can be wider than the menu under it, and preferences do not
/// leave a cover, so the menu reports the dialog's width.
private struct PlayerDialogCover<Item: Identifiable, Dialog: View>: ViewModifier {
    let item: Item?
    @ViewBuilder let dialog: (Item) -> Dialog

    @State private var dialogWidth: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .background { Color.clear.preference(key: TVPlayerMenuWidth.self, value: item == nil ? 0 : dialogWidth) }
            .tvFocusCover(item: item) { item in
                dialog(item)
                    .fixedSize(horizontal: false, vertical: true)
                    .onPreferenceChange(TVPlayerMenuWidth.self) { dialogWidth = $0 }
                    .playerMenuPosition()
                    .ignoresSafeArea()
            }
    }
}
#endif
