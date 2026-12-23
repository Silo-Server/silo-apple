#if os(tvOS)
import Foundation

/// Reads what a start needs while Play has focus, so the press doesn't wait
/// for it: the item's watch detail (fresh progress, versions) and the
/// player's settings.
@MainActor
final class PlaybackStartWarmup {
    static let shared = PlaybackStartWarmup()

    /// Progress another device saved since this read can be missed, so it is
    /// renewed while Play keeps focus and not used once older than this.
    static let maxAge: Duration = .seconds(30)
    /// A detail page left open stops asking after this many reads.
    static let maxReads = 10

    private var read: (value: PlayerViewModel.WatchDetailRead, contentId: String, libraryId: Int?, at: ContinuousClock.Instant)?
    private var task: Task<Void, Never>?

    private init() {}

    func playFocused(contentId: String, libraryId: Int?) {
        task?.cancel()
        task = Task { @MainActor [weak self] in
            for _ in 0..<Self.maxReads {
                guard let self, !Task.isCancelled else { return }
                let pending = self.renew(contentId: contentId, libraryId: libraryId)
                async let settings = PlayerSettings.shared.refreshFromServerIfStale()
                // A failed read must not be handed to the press, which would
                // otherwise make its own.
                if (try? await pending.task.value) == nil, !Task.isCancelled { self.read = nil }
                _ = await settings
                try? await Task.sleep(for: Self.maxAge - .seconds(5))
            }
        }
    }

    func playLostFocus() {
        task?.cancel()
        task = nil
    }

    /// The read for this item if it is recent, handed over once.
    func takeRead(contentId: String, libraryId: Int?) -> PlayerViewModel.WatchDetailRead? {
        playLostFocus()
        defer { read = nil }
        guard let read, read.contentId == contentId, read.libraryId == libraryId,
              ContinuousClock.now - read.at < Self.maxAge,
              read.value.isCurrent(contentId: contentId, libraryId: libraryId) else {
            read?.value.task.cancel()
            return nil
        }
        return read.value
    }

    private func renew(contentId: String, libraryId: Int?) -> PlayerViewModel.WatchDetailRead {
        read?.value.task.cancel()
        let pending = PlayerViewModel.WatchDetailRead(contentId: contentId, libraryId: libraryId)
        read = (pending, contentId, libraryId, .now)
        return pending
    }
}
#endif
