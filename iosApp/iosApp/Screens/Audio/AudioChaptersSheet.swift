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
        let chapters = player.chapters
        let currentID = player.currentChapter?.id
        NavigationStack {
            ScrollViewReader { proxy in
                List(chapters.indices, id: \.self) { offset in
                    let chapter = chapters[offset]
                    let entry = AudioChapterEntry.entry(for: chapter, at: offset, in: player, locale: locale)
                    AudioChapterRow(entry: entry, accent: player.palette.accent) {
                        player.jumpToChapter(chapter)
                        dismiss()
                    }
                    .id(chapter.id)
                    .listRowBackground(entry.isCurrent ? player.palette.accent.opacity(0.12) : Color.clear)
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

    static func chapterDurationLabel(_ seconds: Double, locale: Locale) -> String {
        AudioFullPlayerView.compactDurationLabel(seconds, locale: locale)
    }
}

/// One chapter's place in the book, as the chapter lists show it.
struct AudioChapterEntry: Identifiable {
    let chapter: AudioPlaybackChapter
    /// 1-based; `chapters` is sorted, so its offset is the chapter number.
    let number: Int
    let isCurrent: Bool
    let isCompleted: Bool
    /// "12:04", or empty when the length is unknown.
    let duration: String

    var id: AudioPlaybackChapter.ID { chapter.id }

    @MainActor
    static func entry(
        for chapter: AudioPlaybackChapter,
        at offset: Int,
        in player: AudioPlayerViewModel,
        locale: Locale
    ) -> AudioChapterEntry {
        let chapters = player.chapters
        let total = player.duration
        return AudioChapterEntry(
            chapter: chapter,
            number: offset + 1,
            isCurrent: chapter.id == player.currentChapter?.id,
            isCompleted: AudioPlaybackTimeline.isChapterCompleted(
                at: offset,
                currentChapterIndex: player.currentChapterIndex,
                globalTime: player.currentTime,
                in: chapters,
                totalDuration: total
            ),
            duration: AudioChaptersSheet.chapterDurationLabel(
                AudioPlaybackTimeline.chapterDuration(at: offset, in: chapters, totalDuration: total),
                locale: locale
            )
        )
    }
}

/// A chapter row: a waveform on the current chapter, a check on finished
/// ones, else the number; then the title, length and start time. The
/// sheet's rows sit in a `List`; `isCompact` draws the smaller, self-padded
/// rows of the player's inline inspector.
struct AudioChapterRow: View {
    let entry: AudioChapterEntry
    let accent: Color
    var isCompact = false
    let action: () -> Void

    @Environment(\.locale) private var locale

    var body: some View {
        Button(action: action) {
            HStack(spacing: isCompact ? 12 : 14) {
                marker
                    .font(.footnote.weight(entry.isCompleted && !entry.isCurrent ? .semibold : .medium))
                    .frame(width: 24)
                    .accessibilityHidden(true)

                Text(entry.chapter.displayTitle(locale: locale))
                    .font((isCompact ? Font.subheadline : .body).weight(entry.isCurrent ? .semibold : .regular))
                    .foregroundStyle(
                        entry.isCurrent
                            ? accent
                            : (entry.isCompleted ? Color.siloOnSurface.opacity(0.62) : Color.siloOnSurface)
                    )
                    .lineLimit(1)

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 2) {
                    if !entry.duration.isEmpty {
                        Text(verbatim: entry.duration)
                            .font((isCompact ? Font.caption : .footnote).weight(.medium))
                            .foregroundStyle(entry.isCurrent ? accent.opacity(0.9) : Color.siloSecondaryText)
                    }
                    Text(verbatim: PlayerTimeFormatter.formatHMS(entry.chapter.startSeconds, locale: locale))
                        .font(isCompact ? .caption2 : .caption)
                        .foregroundStyle(Color.siloSecondaryText.opacity(0.7))
                }
                .monospacedDigit()
            }
            .padding(.horizontal, isCompact ? 14 : 0)
            .padding(.vertical, isCompact ? 10 : 0)
            .background {
                if isCompact && entry.isCurrent {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(accent.opacity(0.14))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(
            entry.isCurrent
                ? Text(.playerChaptersA11YNowPlaying)
                : (entry.isCompleted ? Text(.detailAudiobookFinished) : Text(verbatim: ""))
        )
    }

    @ViewBuilder
    private var marker: some View {
        if entry.isCurrent {
            Image(systemName: "waveform")
                .foregroundStyle(accent)
        } else if entry.isCompleted {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Color.siloSecondaryText.opacity(0.7))
        } else {
            Text(verbatim: LocaleFormat.integer(entry.number, locale: locale))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }
}
