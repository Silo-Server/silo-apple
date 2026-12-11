import SwiftUI

/// Chapter list presented from the full player. Completed chapters show a
/// checkmark, the current chapter is tinted with the cover accent, each row
/// surfaces its duration alongside the start timestamp, and the list opens
/// scrolled to the active chapter.
struct AudioChaptersSheet: View {
    let player: AudioPlayerViewModel

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    var body: some View {
        let currentID = player.currentChapter?.id
        let currentIndex = player.currentChapterIndex
        let chapters = player.chapters
        let totalDuration = player.duration
        NavigationStack {
            ScrollViewReader { proxy in
                // `chapters` is already sorted, so the offset is the chapter number.
                List(Array(chapters.enumerated()), id: \.element.id) { offset, chapter in
                    let isCurrent = chapter.id == currentID
                    let isCompleted = AudioPlaybackTimeline.isChapterCompleted(
                        at: offset,
                        currentChapterIndex: currentIndex,
                        globalTime: player.currentTime,
                        in: chapters,
                        totalDuration: totalDuration
                    )
                    let durationSeconds = AudioPlaybackTimeline.chapterDuration(
                        at: offset,
                        in: chapters,
                        totalDuration: totalDuration
                    )
                    chapterRow(
                        chapter,
                        number: offset + 1,
                        isCurrent: isCurrent,
                        isCompleted: isCompleted,
                        durationSeconds: durationSeconds
                    )
                    .id(chapter.id)
                    .listRowBackground(
                        isCurrent
                            ? player.palette.accent.opacity(0.12)
                            : Color.clear
                    )
                }
                .listStyle(.plain)
                #if !os(tvOS)
                .scrollContentBackground(.hidden)
                .siloSheetBackground(legacyColor: .siloSurface)
                #endif
                .onAppear {
                    if let currentID {
                        proxy.scrollTo(currentID, anchor: .center)
                    }
                }
            }
            .navigationTitle(Text(.optionsChapters))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(.commonDone) { dismiss() }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
        .preferredColorScheme(.dark)
    }

    private func chapterRow(
        _ chapter: AudioPlaybackChapter,
        number: Int,
        isCurrent: Bool,
        isCompleted: Bool,
        durationSeconds: Double
    ) -> some View {
        let durationLabel = Self.chapterDurationLabel(durationSeconds, locale: locale)
        return Button {
            player.jumpToChapter(chapter)
            dismiss()
        } label: {
            HStack(spacing: 14) {
                if isCurrent {
                    Image(systemName: "waveform")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(player.palette.accent)
                        .frame(width: 24)
                        .accessibilityHidden(true)
                } else if isCompleted {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.siloSecondaryText.opacity(0.7))
                        .frame(width: 24)
                        .accessibilityHidden(true)
                } else {
                    Text(verbatim: LocaleFormat.integer(number, locale: locale))
                        .font(.footnote.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 24)
                        .accessibilityHidden(true)
                }

                Text(chapter.displayTitle(locale: locale))
                    .font(.body.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(
                        isCurrent
                            ? player.palette.accent
                            : (isCompleted ? Color.siloOnSurface.opacity(0.62) : Color.siloOnSurface)
                    )
                    .lineLimit(1)

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 2) {
                    if !durationLabel.isEmpty {
                        Text(verbatim: durationLabel)
                            .font(.footnote.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(isCurrent ? player.palette.accent.opacity(0.9) : Color.siloSecondaryText)
                    }
                    Text(verbatim: PlayerTimeFormatter.formatHMS(chapter.startSeconds, locale: locale))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(Color.siloSecondaryText.opacity(0.72))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(accessibilityState(isCurrent: isCurrent, isCompleted: isCompleted))
    }

    private func accessibilityState(isCurrent: Bool, isCompleted: Bool) -> Text {
        if isCurrent { return Text(.playerChaptersA11YNowPlaying) }
        if isCompleted { return Text(.detailAudiobookFinished) }
        return Text(verbatim: "")
    }

    static func chapterDurationLabel(_ seconds: Double, locale: Locale) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        let runtime = PlayerTimeFormatter.formatRuntime(seconds, locale: locale)
        if !runtime.isEmpty { return runtime }
        return PlayerTimeFormatter.formatHMS(seconds, locale: locale)
    }
}
