#if os(tvOS)
import SwiftUI

struct HUDChaptersPane: View {
    let viewModel: PlayerViewModel
    let previews: ServerTrickplaySheets?

    init(viewModel: PlayerViewModel, previews: ServerTrickplaySheets?) {
        self.viewModel = viewModel
        // Chapter times span the entire file, including scenes the channel
        // has yet to air. Only the scrubber limits previews to the live point.
        self.previews = viewModel.isLiveChannelPlayback ? nil : previews
    }

    private static let edgeFade: CGFloat = 14

    @Environment(\.locale) private var locale
    @FocusState private var focusedChapter: Int?
    @State private var currentIndex: Int?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                // Keep all focus targets mounted. Only visible cards ask for images.
                TVChannelClock(player: viewModel) { channel in
                    HStack(spacing: 10) {
                        ForEach(Array(viewModel.chapters.enumerated()), id: \.offset) { index, chapter in
                            card(chapter, at: index, later: channel?.hasAired(chapter.time) == false)
                        }
                    }
                }
            }
            // The first and last card rest beside the fade, not under it.
            .contentMargins(.horizontal, Self.edgeFade, for: .scrollContent)
            .mask {
                HStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                        .frame(width: Self.edgeFade)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: Self.edgeFade)
                }
            }
            .defaultFocus($focusedChapter, currentIndex)
            .modifier(HUDPaneEntry {
                let index = viewModel.chapters.lastIndex { $0.time <= viewModel.currentTime } ?? 0
                proxy.scrollTo(index, anchor: .center)
                focusedChapter = index
            })
        }
        .frame(height: 210)
        .padding(16)
        .tvPlayerGlassPanel(isDialog: false)
        .mediaLayoutDirection()
        .background {
            HUDCurrentChapterIndexReader(viewModel: viewModel, index: $currentIndex)
        }
    }

    private func card(_ chapter: PlayerChapterInfo, at index: Int, later: Bool) -> some View {
        let title = chapter.title ?? AppLanguage.string(
            .optionsChapterNumbered(LocaleFormat.integer(index + 1, locale: locale)), locale: locale
        )
        let time = PlayerTimeFormatter.formatHMS(chapter.time)
        let current = currentIndex == index
        return Button {
            // The chapter action also goes through the channel's seek limit.
            viewModel.jumpToChapter(at: chapter.time)
            viewModel.closeHUD()
        } label: {
            HUDChapterCard(
                chapter: chapter, title: title, time: time, number: index + 1,
                isCurrent: current, later: later, previews: previews
            )
        }
        .buttonStyle(HUDRowButtonStyle(cornerRadius: 18, isSelected: current))
        .focused($focusedChapter, equals: index)
        .accessibilityLabel(Text(verbatim: "\(title), \(time)"))
        .accessibilityValue(later ? Text(.tvPlayerNotAired) : current ? Text(.playerHudCurrentlyPlaying) : Text(verbatim: ""))
        .accessibilityHint(later ? Text(.tvPlayerGoLive) : Text(verbatim: ""))
        .id(index)
    }
}

/// Keep the playback clock out of the scrolling view's body.
private struct HUDCurrentChapterIndexReader: View {
    let viewModel: PlayerViewModel
    @Binding var index: Int?

    var body: some View {
        let current = viewModel.chapters.lastIndex(where: { $0.time <= viewModel.currentTime })
        Color.clear
            .accessibilityHidden(true)
            .onChange(of: current, initial: true) { _, newValue in
                index = newValue
            }
    }
}

private struct HUDChapterCard: View {
    let chapter: PlayerChapterInfo
    let title: String
    let time: String
    let number: Int
    let isCurrent: Bool
    let later: Bool
    let previews: ServerTrickplaySheets?

    @Environment(\.isFocused) private var isFocused
    @State private var visible = false
    @State private var thumbnail: CGImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 256, height: 144)
                } else {
                    LinearGradient(colors: [Color(white: 0.27), Color(white: 0.1)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                        .overlay {
                            Text(verbatim: LocaleFormat.localized(String(format: "%02d", number)))
                                .font(.system(size: 48, weight: .bold, design: .rounded))
                                .opacity(later ? 0.45 : 1)
                        }
                }
                Text(time)
                    .monospacedDigit()
                    .font(.system(size: 18, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.7), in: Capsule())
                    .padding(8)
            }
            .foregroundStyle(.white)
            .frame(width: 256, height: 144)
            .overlay(alignment: .topLeading) {
                if later {
                    Label {
                        Text(.tvPlayerNotAired).lineLimit(1)
                    } icon: {
                        Image(systemName: "clock")
                    }
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.75), in: Capsule())
                    .padding(8)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            HStack(spacing: 8) {
                if isCurrent { Image(systemName: "play.fill").font(.system(size: 16)) }
                Text(title).lineLimit(1)
            }
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(isFocused ? .black : .white)
            .frame(width: 256, alignment: .leading)
        }
        .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
        .task(id: PreviewKey(time: chapter.time, sheets: visible ? previews.map(ObjectIdentifier.init) : nil)) {
            thumbnail = nil
            guard visible, let previews else { return }
            let image = await previews.chapterThumbnail(at: chapter.time)
            if !Task.isCancelled { thumbnail = image }
        }
    }

    private struct PreviewKey: Equatable {
        let time: Double
        let sheets: ObjectIdentifier?
    }
}

extension ServerTrickplaySheets {
    /// The one-second scrub deadline can pass while a sheet is downloading.
    /// Let a visible card await that same download without starting another.
    func chapterThumbnail(at time: Double) async -> CGImage? {
        if let image = await thumbnail(atSourceTime: time) { return image }
        guard !Task.isCancelled, await awaitSheet(atSourceTime: time), !Task.isCancelled else { return nil }
        return await thumbnail(atSourceTime: time, waitingForDownload: false)
    }
}
#endif
