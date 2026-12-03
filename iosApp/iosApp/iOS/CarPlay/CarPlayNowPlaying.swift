#if os(iOS)
import CarPlay

/// The Now Playing screen's own controls, beside the system's play, skip and
/// progress: previous chapter, playback speed, next chapter and More (Mark as Finished, Start Over, Stop Listening), with the Chapters list
/// behind the Up Next button. They act on the shared audiobook player, as the
/// phone's full player does.
@MainActor
final class CarPlayNowPlaying: NSObject {
    private let interfaceController: CPInterfaceController
    private let player: AudioPlayerViewModel
    /// Held weakly: once popped, CarPlay releases it and updates stop.
    private weak var chaptersTemplate: CPListTemplate?
    private var observation: CarPlayObservation<Snapshot>?

    init(interfaceController: CPInterfaceController, player: AudioPlayerViewModel) {
        self.interfaceController = interfaceController
        self.player = player
        super.init()
    }

    func connect() {
        let nowPlaying = CPNowPlayingTemplate.shared
        nowPlaying.add(self)
        nowPlaying.upNextTitle = AppLanguage.string(.detailAudiobookChapters)
        nowPlaying.isAlbumArtistButtonEnabled = false
        observation = CarPlayObservation { [weak self] in
            guard let player = self?.player else { return Snapshot() }
            return Snapshot(
                contentId: player.context?.contentId,
                isLoading: player.isLoading,
                chapterCount: player.chapters.count,
                currentChapterId: player.currentChapter?.id,
                isLastChapter: player.currentChapter.map { $0.id == player.chapters.last?.id } ?? false
            )
        } onChange: { [weak self] snapshot in
            self?.playerDidChange(snapshot)
        }
    }

    func disconnect() {
        observation?.cancel()
        observation = nil
        CPNowPlayingTemplate.shared.remove(self)
    }

    /// Shows Now Playing: back to it when it is already in the stack (under
    /// Chapters, say), pushed otherwise.
    func show() {
        let nowPlaying = CPNowPlayingTemplate.shared
        guard interfaceController.topTemplate !== nowPlaying else { return }
        if interfaceController.templates.contains(where: { $0 === nowPlaying }) {
            CarPlayTemplates.pop(to: nowPlaying, on: interfaceController)
        } else {
            CarPlayTemplates.push(nowPlaying, on: interfaceController)
        }
    }

    /// The Chapters list, opened only while Now Playing is on top so a second
    /// tap cannot stack another.
    private func pushOverNowPlaying(_ template: CPListTemplate) -> Bool {
        guard interfaceController.topTemplate === CPNowPlayingTemplate.shared else { return false }
        return CarPlayTemplates.push(template, on: interfaceController)
    }

    // MARK: - State

    private struct Snapshot: Equatable {
        var contentId: String?
        var isLoading = false
        var chapterCount = 0
        var currentChapterId: String?
        var isLastChapter = false
    }

    private func playerDidChange(_ snapshot: Snapshot) {
        CPNowPlayingTemplate.shared.isUpNextButtonEnabled = snapshot.chapterCount > 0
        updateButtons(
            hasChapters: snapshot.chapterCount > 0,
            hasNextChapter: snapshot.chapterCount > 0 && !snapshot.isLastChapter
        )
        chaptersTemplate?.updateSections([chaptersSection()])
        // A start closes the previous book first; only a book closed with
        // nothing starting leaves Now Playing.
        if snapshot.contentId == nil, !snapshot.isLoading { leaveClosedBook() }
    }

    private func updateButtons(hasChapters: Bool, hasNextChapter: Bool) {
        let previous = CPNowPlayingImageButton(image: Self.symbol("backward.end.fill")) { [weak self] _ in
            MainActor.assumeIsolated { self?.player.previousChapter() }
        }
        previous.isEnabled = hasChapters
        let speed = CPNowPlayingPlaybackRateButton { [weak self] _ in
            MainActor.assumeIsolated { self?.selectNextRate() }
        }
        let next = CPNowPlayingImageButton(image: Self.symbol("forward.end.fill")) { [weak self] _ in
            MainActor.assumeIsolated { self?.player.nextChapter() }
        }
        next.isEnabled = hasNextChapter
        let more = CPNowPlayingMoreButton { [weak self] _ in
            MainActor.assumeIsolated { self?.showMore() }
        }
        CPNowPlayingTemplate.shared.updateNowPlayingButtons([previous, speed, next, more])
    }

    // MARK: - More

    /// The book's other actions, as on the phone's player and book page.
    private func showMore() {
        guard let contentId = player.context?.contentId else { return }
        let finished = CPAlertAction(title: AppLanguage.string(.detailAudiobookMarkFinished), style: .default) { [weak self] _ in
            MainActor.assumeIsolated { self?.markFinished(contentId) }
        }
        let startOver = CPAlertAction(title: AppLanguage.string(.detailStartOver), style: .default) { [weak self] _ in
            MainActor.assumeIsolated { self?.startOver(contentId) }
        }
        let stop = CPAlertAction(title: AppLanguage.string(.audiobookPlayerStopListening), style: .destructive) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopListening() }
        }
        let cancel = CPAlertAction(title: AppLanguage.string(.commonCancel), style: .cancel) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissMore() }
        }
        let sheet = CPActionSheetTemplate(title: player.title, message: nil, actions: [finished, startOver, stop, cancel])
        CarPlayTemplates.present(sheet, on: interfaceController)
    }

    private func dismissMore() {
        CarPlayTemplates.dismiss(on: interfaceController)
    }

    /// Closes the book first, so its final position is saved before it is
    /// marked finished and cannot mark it unfinished again.
    private func markFinished(_ contentId: String) {
        dismissMore()
        Task { [player] in
            await player.close()
            _ = await PersonalStateSync.outcome {
                try await PersonalStateSync.set(.watched, contentId: contentId, to: true)
            }
        }
    }

    private func startOver(_ contentId: String) {
        dismissMore()
        Task { _ = await AudioPlaybackStore.shared.start(contentId: contentId, restart: true) }
    }

    private func stopListening() {
        dismissMore()
        Task { [player] in await player.close() }
    }

    /// A closed book leaves nothing to show: back to the screen it was
    /// started from.
    private func leaveClosedBook() {
        let templates = interfaceController.templates
        guard let index = templates.firstIndex(where: { $0 === CPNowPlayingTemplate.shared }), index > 0 else { return }
        CarPlayTemplates.pop(to: templates[index - 1], on: interfaceController)
    }

    /// Steps to the next of the player's speeds, wrapping to the slowest.
    private func selectNextRate() {
        let rates = AudioPlayerViewModel.availableRates
        let next = rates.first { $0 > player.playbackRate + 0.001 } ?? rates.first ?? 1
        player.setPlaybackRate(next)
    }

    // MARK: - Chapters

    private func showChapters() {
        let template = CPListTemplate(title: AppLanguage.string(.detailAudiobookChapters), sections: [chaptersSection()])
        guard pushOverNowPlaying(template) else { return }
        chaptersTemplate = template
    }

    /// The chapters around the current one, as many as the car allows.
    private func chaptersSection() -> CPListSection {
        let chapters = player.chapters
        let current = player.currentChapter
        let locale = AppLanguage.formattingLocale
        let window = CarPlayChapterWindow.range(
            count: chapters.count,
            currentIndex: chapters.firstIndex { $0.id == current?.id },
            limit: CPListTemplate.maximumItemCount
        )
        let items = chapters[window].map { chapter in
            let item = CPListItem(
                text: chapter.displayTitle(locale: locale),
                detailText: PlayerTimeFormatter.formatHMS(chapter.startSeconds)
            )
            item.isPlaying = chapter.id == current?.id
            item.handler = { [weak self] _, completion in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.player.jumpToChapter(chapter)
                    CarPlayTemplates.pop(on: self.interfaceController)
                }
                completion()
            }
            return item
        }
        return CPListSection(items: items)
    }

    private static func symbol(_ name: String) -> UIImage {
        UIImage(systemName: name) ?? UIImage()
    }
}

extension CarPlayNowPlaying: CPNowPlayingTemplateObserver {
    nonisolated func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        MainActor.assumeIsolated { showChapters() }
    }
}

/// The chapters a list shows when the car limits its length: a window
/// that starts just before the current chapter.
enum CarPlayChapterWindow {
    static func range(count: Int, currentIndex: Int?, limit: Int) -> Range<Int> {
        let limit = max(1, limit)
        guard count > limit else { return 0..<count }
        let start = min(max(0, (currentIndex ?? 0) - 2), count - limit)
        return start..<(start + limit)
    }
}
#endif
