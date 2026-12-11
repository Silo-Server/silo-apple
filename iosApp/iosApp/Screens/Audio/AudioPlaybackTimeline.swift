import Foundation

enum AudioPlaybackTimeline {
    /// `tracks` must be in book order, as `AudiobookPlaybackContext` builds them.
    static func trackIndex(at globalTime: Double, tracks: [AudioPlaybackTrack]) -> Int? {
        guard !tracks.isEmpty else { return nil }
        let clamped = max(0, globalTime)
        for track in tracks {
            let start = track.startOffsetSeconds
            let end = start + max(0, track.durationSeconds)
            if clamped >= start && clamped < end {
                return track.index
            }
        }
        return tracks.last?.index
    }

    static func localTime(for globalTime: Double, in track: AudioPlaybackTrack) -> Double {
        let local = globalTime - track.startOffsetSeconds
        return min(max(0, local), max(0, track.durationSeconds))
    }

    static func globalTime(for localTime: Double, in track: AudioPlaybackTrack) -> Double {
        track.startOffsetSeconds + min(max(0, localTime), max(0, track.durationSeconds))
    }

    /// The chapter the playhead at `globalTime` is inside: the last one that
    /// starts at or before it, and the first of several sharing that start.
    /// Nil before the first chapter. `chapters` must be sorted by
    /// `startSeconds`, as `AudiobookPlaybackContext` builds them.
    static func chapter(at globalTime: Double, in chapters: [AudioPlaybackChapter]) -> AudioPlaybackChapter? {
        // Binary search for the first chapter that starts after the playhead.
        var low = 0
        var high = chapters.count
        while low < high {
            let mid = (low + high) / 2
            if chapters[mid].startSeconds <= globalTime {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low > 0 else { return nil }
        var index = low - 1
        while index > 0, chapters[index - 1].startSeconds == chapters[index].startSeconds {
            index -= 1
        }
        return chapters[index]
    }

    /// Zero-based index of the chapter containing `globalTime`, or nil before
    /// the first chapter.
    static func chapterIndex(at globalTime: Double, in chapters: [AudioPlaybackChapter]) -> Int? {
        guard let active = chapter(at: globalTime, in: chapters) else { return nil }
        return chapters.firstIndex(where: { $0.id == active.id })
    }

    /// Global end time of the chapter at `index`, honoring an explicit
    /// `endSeconds` when valid (for books with inter-chapter gaps or trailing
    /// silence after the final chapter). Equal-start siblings do not collapse
    /// the chapter's end to zero; the fallback cap is the next strictly later
    /// chapter start (or `totalDuration`).
    static func chapterEnd(
        at index: Int,
        in chapters: [AudioPlaybackChapter],
        totalDuration: Double
    ) -> Double {
        guard chapters.indices.contains(index) else { return max(0, totalDuration) }
        let start = chapters[index].startSeconds
        let fallbackEnd: Double = if let nextLaterStart = chapters[(index + 1)...].first(where: { $0.startSeconds > start })?.startSeconds {
            nextLaterStart
        } else {
            max(start, totalDuration)
        }
        if let explicitEnd = chapters[index].endSeconds,
           explicitEnd.isFinite,
           explicitEnd > start {
            return min(explicitEnd, fallbackEnd)
        }
        return fallbackEnd
    }

    /// Raw audio duration of the chapter at `index`.
    static func chapterDuration(
        at index: Int,
        in chapters: [AudioPlaybackChapter],
        totalDuration: Double
    ) -> Double {
        guard chapters.indices.contains(index) else { return 0 }
        return max(0, chapterEnd(at: index, in: chapters, totalDuration: totalDuration) - chapters[index].startSeconds)
    }

    /// Raw audio seconds left in the active chapter at `globalTime`.
    static func chapterRemaining(
        at globalTime: Double,
        in chapters: [AudioPlaybackChapter],
        totalDuration: Double
    ) -> Double? {
        guard let index = chapterIndex(at: globalTime, in: chapters) else { return nil }
        let end = chapterEnd(at: index, in: chapters, totalDuration: totalDuration)
        return max(0, end - max(0, globalTime))
    }

    /// Completion fraction (0...1) within the active chapter at `globalTime`.
    static func chapterProgress(
        at globalTime: Double,
        in chapters: [AudioPlaybackChapter],
        totalDuration: Double
    ) -> Double? {
        guard let index = chapterIndex(at: globalTime, in: chapters) else { return nil }
        let start = chapters[index].startSeconds
        let length = chapterDuration(at: index, in: chapters, totalDuration: totalDuration)
        guard length > 0 else { return 0 }
        return min(max((globalTime - start) / length, 0), 1)
    }

    /// Wall-clock listening duration adjusted for playback speed.
    static func speedAdjustedDuration(_ rawSeconds: Double, rate: Double) -> Double {
        guard rawSeconds.isFinite, rawSeconds > 0 else { return 0 }
        let clampedRate = rate.isFinite && rate > 0 ? max(rate, 0.25) : 1.0
        return rawSeconds / clampedRate
    }

    /// True when the chapter at `index` precedes the active chapter.
    static func isChapterCompleted(
        at index: Int,
        currentChapterIndex: Int?,
        globalTime: Double,
        in chapters: [AudioPlaybackChapter],
        totalDuration: Double
    ) -> Bool {
        guard chapters.indices.contains(index) else { return false }
        if let currentChapterIndex {
            return index < currentChapterIndex
        }
        let end = chapterEnd(at: index, in: chapters, totalDuration: totalDuration)
        return end > chapters[index].startSeconds && globalTime >= end
    }
}

/// Pure boundary evaluation for "sleep at end of chapter" during natural
/// playback ticks.
enum AudioEndOfChapterSleepPolicy {
    enum Outcome: Equatable {
        case remaining(Int)
        case fire
        case cancel
    }

    /// Fires slightly before the raw boundary so the first syllable of the
    /// next chapter never leaks through between 10 Hz ticks.
    static let boundaryLeadSeconds: Double = 0.15

    static func evaluate(
        currentTime: Double,
        currentChapterID: String?,
        targetChapterID: String,
        chapters: [AudioPlaybackChapter],
        totalDuration: Double,
        playbackRate: Double
    ) -> Outcome {
        guard let targetIndex = chapters.firstIndex(where: { $0.id == targetChapterID }) else {
            return .cancel
        }
        let chapterEnd = AudioPlaybackTimeline.chapterEnd(
            at: targetIndex,
            in: chapters,
            totalDuration: totalDuration
        )
        if currentChapterID != targetChapterID || currentTime >= chapterEnd - boundaryLeadSeconds {
            return .fire
        }
        let rawRemaining = max(0, chapterEnd - currentTime)
        let effective = AudioPlaybackTimeline.speedAdjustedDuration(rawRemaining, rate: playbackRate)
        return .remaining(Int(ceil(effective)))
    }
}

/// Filters transient engine clock ticks during startup, track loads, and seeks
/// so the playhead and active chapter never flash to `0:00` or a stale
/// pre-seek position before Aether lands at the target.
enum AudioPlayheadTickFilter {
    /// Small backward clock jitter tolerated during steady playback, matching
    /// the video player's `isUnexpectedBackwardPlaybackTime` threshold.
    static let backwardJitterTolerance: Double = 0.75

    /// Active seek settle window: rejects ticks that are still nearer `origin`
    /// than `target` until the engine crosses the midpoint or a safety timeout
    /// clears the filter.
    struct SeekWindow: Equatable, Sendable {
        let origin: Double
        let target: Double
    }

    enum Decision: Equatable, Sendable {
        /// Drop the tick and keep the current playhead and chapter.
        case ignore
        /// Accept the tick as the new playhead. When `clearsSeekWindow` is
        /// true, the seek has landed and the caller should clear its seek
        /// window and timeout.
        case accept(clearsSeekWindow: Bool)
    }

    static func evaluate(
        candidate: Double,
        currentTime: Double,
        seekWindow: SeekWindow?
    ) -> Decision {
        guard candidate.isFinite, candidate >= 0, currentTime.isFinite else {
            return .ignore
        }
        // Guard against unexpected backward jumps, including Aether's
        // transient `0.0` clock tick emitted right after a resumed track
        // starts playing before the first decoded audio packet at
        // `startSeconds` lands.
        if candidate + backwardJitterTolerance < currentTime {
            return .ignore
        }
        // After an explicit seek moves the playhead from `origin` to `target`,
        // drop queued pre-seek ticks that are still nearer `origin` than
        // `target`.
        if let seekWindow {
            if abs(candidate - seekWindow.origin) < abs(candidate - seekWindow.target) {
                return .ignore
            }
            return .accept(clearsSeekWindow: true)
        }
        return .accept(clearsSeekWindow: false)
    }
}
