#if os(iOS)
import Foundation

/// What this phone's own server says about the channel a TV is on: its logo and
/// the picture of its program. Empty when the phone's profile cannot see the
/// channel. The remote then has only the TV's text.
@MainActor
@Observable
final class SiloControlChannelInfo {
    private(set) var item: LiveTVOnNowItem?
    @ObservationIgnored private var channelID: String?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private let read: @MainActor (_ channelID: String) async throws -> LiveTVOnNowPage

    /// A logo's address lasts only a while.
    private static let longestWait: TimeInterval = 10 * 60
    private static let retry: TimeInterval = 15

    init(read: @escaping @MainActor (_ channelID: String) async throws -> LiveTVOnNowPage = {
        try await SiloAPI.shared.apiV2Client.liveTVOnNowPage(LiveTVOnNowQuery(limit: 1, channelId: $0, backdropWidth: 640))
    }) {
        self.read = read
    }

    /// Nil where the program has none, and for a program with no listing.
    var picture: String? { clean(item?.now?.summary?.backdropUrl) ?? clean(item?.now?.program.imageUrl) }
    var poster: String? { clean(item?.now?.summary?.posterUrl) }

    /// The program's poster over its picture. Without a poster, the picture.
    var artwork: SiloControlRemoteArtworkSelection {
        func slot(_ url: String?) -> SiloControlArtworkSlot? {
            url.map { SiloControlArtworkSlot(url: $0, isEpisode: false, watchState: nil, isEpisodeStill: false) }
        }
        return SiloControlRemoteArtworkSelection(
            background: slot(picture ?? poster), foreground: slot(poster ?? picture),
            foregroundAspectRatio: poster == nil ? 16.0 / 9.0 : 2.0 / 3.0
        )
    }

    private func clean(_ url: String?) -> String? { url?.isEmpty == false ? url : nil }

    /// Reads again when the program ends.
    func follow(_ id: String?) {
        guard id != channelID else { return }
        channelID = id
        reading?.cancel()
        item = nil
        guard let id else { return }
        reading = Task { [weak self] in
            while !Task.isCancelled {
                guard let wait = await self?.load(id) else { return }
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    /// Returns how long the answer is good for. Nil ends it.
    private func load(_ id: String) async -> TimeInterval? {
        do {
            let page = try await read(id)
            guard !Task.isCancelled else { return nil }
            item = page.items.first { $0.id == id }
            let end = item?.now?.program.endAt ?? item?.next?.program.startAt
            return min(Self.longestWait, max(Self.retry, end?.timeIntervalSince(page.serverTime) ?? Self.longestWait))
        } catch {
            guard !Task.isCancelled else { return nil }
            guard [.notFound, .disabled].contains(LiveTVRefusal(error)) else { return Self.retry }
            item = nil
            return nil
        }
    }
}
#endif
