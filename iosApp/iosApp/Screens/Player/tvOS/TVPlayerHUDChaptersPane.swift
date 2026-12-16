#if os(tvOS)
import SwiftUI

struct HUDChaptersPane: View {
    let viewModel: PlayerViewModel
    let previews: ServerTrickplaySheets?

    @Environment(\.locale) private var locale
    @FocusState private var focusedChapter: Int?
    @State private var currentIndex: Int?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                // Keep all focus targets mounted. Only visible cards ask for images.
                HStack(spacing: 10) {
                    ForEach(Array(viewModel.chapters.enumerated()), id: \.offset) { index, chapter in
                        let title = chapter.title ?? AppLanguage.string(
                            .optionsChapterNumbered(LocaleFormat.integer(index + 1, locale: locale)), locale: locale
                        )
                        let time = PlayerTimeFormatter.formatHMS(chapter.time)
                        Button {
                            viewModel.jumpToChapter(at: chapter.time)
                            viewModel.closeHUD()
                        } label: {
                            HUDChapterCard(
                                chapter: chapter, title: title, time: time, number: index + 1,
                                isCurrent: currentIndex == index, previews: previews
                            )
                        }
                        .buttonStyle(HUDRowButtonStyle(cornerRadius: 18, isSelected: currentIndex == index))
                        .focused($focusedChapter, equals: index)
                        .accessibilityLabel(Text(verbatim: "\(title), \(time)"))
                        .accessibilityValue(currentIndex == index ? Text(.playerHudCurrentlyPlaying) : Text(verbatim: ""))
                        .id(index)
                    }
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
