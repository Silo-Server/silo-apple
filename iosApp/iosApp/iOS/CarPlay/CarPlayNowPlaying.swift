#if os(iOS)
import CarPlay

/// The Now Playing screen's own controls, beside the system's play, skip and
/// progress: previous chapter, playback speed, next chapter and More (1×, Mark as Finished, Start Over, Stop Listening), with the Chapters list
/// behind the Up Next button. They act on the shared audiobook player, as the
/// phone's full player does.
@MainActor
final class CarPlayNowPlaying: NSObject {
    private let interfaceController: CPInterfaceController
    private let player: AudioPlayerViewModel
    private let onHomeContentChanged: (() -> Void)?
    /// Held weakly: once popped, CarPlay releases it and updates stop.
    private weak var chaptersTemplate: CPListTemplate?
    /// Current paging offset inside `chaptersTemplate`; nil centers on the active chapter.
    private var chaptersOffset: Int?
    private var chaptersBookId: String?
    /// Held weakly: popped automatically if the playing book changes.
    private weak var moreTemplate: CPListTemplate?
    private var moreSessionGeneration: Int?
    private var lastButtonState: (hasChapters: Bool, hasNextChapter: Bool)?
    private var observation: CarPlayObservation<Snapshot>?

    init(
        interfaceController: CPInterfaceController,
        player: AudioPlayerViewModel,
        onHomeContentChanged: (() -> Void)? = nil
    ) {
        self.interfaceController = interfaceController
        self.player = player
        self.onHomeContentChanged = onHomeContentChanged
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
        lastButtonState = nil
        CPNowPlayingTemplate.shared.remove(self)
    }

    /// Shows Now Playing: back to it when it is already in the stack (under
    /// Chapters, say), pushed otherwise.
    func show() {
        let nowPlaying = CPNowPlayingTemplate.shared
        guard interfaceController.topTemplate !== nowPlaying else { return }
        if interfaceController.templates.contains(where: { $0 === nowPlaying }) {
            CarPlayTemplates.pop(to: nowPlaying, on: interfaceController)
        } else if interfaceController.templates.count == CarPlayTemplates.maximumDepth - 1 {
            // Replace a deep detail page so Chapters and More still fit.
            interfaceController.popTemplate(animated: false) { [weak self] success, _ in
                MainActor.assumeIsolated {
                    guard success, let self, self.observation != nil, self.player.context != nil else { return }
                    CarPlayTemplates.push(CPNowPlayingTemplate.shared, on: self.interfaceController)
                }
            }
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
        let hasChapters = snapshot.chapterCount > 0 && !snapshot.isLoading
        let hasNextChapter = hasChapters && !snapshot.isLastChapter
        CPNowPlayingTemplate.shared.isUpNextButtonEnabled = hasChapters
        if lastButtonState?.hasChapters != hasChapters || lastButtonState?.hasNextChapter != hasNextChapter {
            lastButtonState = (hasChapters, hasNextChapter)
            updateButtons(hasChapters: hasChapters, hasNextChapter: hasNextChapter)
        }
        if snapshot.contentId != chaptersBookId {
            chaptersBookId = snapshot.contentId
            chaptersOffset = nil
        }
        if let chaptersTemplate {
            CarPlayTemplates.show(
                [chaptersSection()],
                in: chaptersTemplate,
                emptyTitle: AppLanguage.string(.rowPageEmpty)
            )
        }
        if let moreTemplate,
           let generation = moreSessionGeneration,
           player.activeSessionGeneration != generation,
           interfaceController.topTemplate === moreTemplate {
            CarPlayTemplates.pop(to: CPNowPlayingTemplate.shared, on: interfaceController)
        }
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

    /// The book's other actions, pushed as a list over Now Playing so all
    /// actions fit alongside a native Back button (CarPlay's action
    /// sheet caps at three actions and would drop Cancel) and without racing
    /// modal dismissal against stack pops.
    private func showMore() {
        guard let contentId = player.context?.contentId else { return }
        let generation = player.activeSessionGeneration
        let capturedOwner = player.activePlaybackAuth
        let capturedIdentity = capturedOwner != nil
            ? capturedOwner.flatMap(Self.requestIdentity(for:))
            : HTTPRequestIdentity.activeProfile()

        let reset = CPListItem(
            text: LocaleFormat.rate(1),
            detailText: AppLanguage.string(.playerHudPickerPlaybackSpeed),
            image: Self.symbol("arrow.counterclockwise.circle")
        )
        reset.handler = { [weak self] _, completion in
            MainActor.assumeIsolated {
                guard let self, self.player.activeSessionGeneration == generation,
                      self.player.context?.contentId == contentId,
                      self.interfaceController.topTemplate === self.moreTemplate else { return }
                self.player.setPlaybackRate(1)
                CarPlayTemplates.pop(to: CPNowPlayingTemplate.shared, on: self.interfaceController)
            }
            completion()
        }

        let finished = CPListItem(
            text: AppLanguage.string(.detailAudiobookMarkFinished),
            detailText: nil,
            image: Self.symbol("checkmark.circle")
        )
        finished.handler = { [weak self] _, completion in
            MainActor.assumeIsolated {
                self?.markFinished(
                    contentId: contentId,
                    generation: generation,
                    owner: capturedOwner,
                    identity: capturedIdentity
                )
            }
            completion()
        }

        let startOverItem = CPListItem(
            text: AppLanguage.string(.detailStartOver),
            detailText: nil,
            image: Self.symbol("arrow.counterclockwise")
        )
        startOverItem.handler = { [weak self] _, completion in
            MainActor.assumeIsolated {
                self?.startOver(contentId: contentId, generation: generation)
            }
            completion()
        }

        let stop = CPListItem(
            text: AppLanguage.string(.audiobookPlayerStopListening),
            detailText: nil,
            image: Self.symbol("stop.circle")
        )
        stop.handler = { [weak self] _, completion in
            MainActor.assumeIsolated {
                self?.stopListening(contentId: contentId, generation: generation)
            }
            completion()
        }

        let template = CPListTemplate(title: player.title, sections: [CPListSection(items: [reset, finished, startOverItem, stop])])
        guard pushOverNowPlaying(template) else { return }
        moreTemplate = template
        moreSessionGeneration = generation
    }

    /// Closes the book first, so its final position is saved before it is
    /// marked finished and cannot mark it unfinished again. Uses the owner
    /// captured before closing so a concurrent profile switch cannot retarget
    /// the write.
    private func markFinished(
        contentId: String,
        generation: Int,
        owner: CapturedOrdinaryRequestAuth?,
        identity: HTTPRequestIdentity?
    ) {
        guard player.activeSessionGeneration == generation, player.context?.contentId == contentId else {
            return
        }
        Task { [weak self] in
            let mutationOwner: CapturedOrdinaryRequestAuth?
            if let owner {
                mutationOwner = owner
            } else {
                let captured = await TokenStore.shared.captureOrdinaryRequestAuth()
                if let captured {
                    guard let identity,
                          let capturedIdentity = Self.requestIdentity(for: captured),
                          Self.sameProfile(capturedIdentity, identity) else {
                        return
                    }
                }
                mutationOwner = captured
            }
            guard let self,
                  self.player.activeSessionGeneration == generation,
                  self.player.context?.contentId == contentId else {
                return
            }
            let targetIdentity = mutationOwner != nil
                ? mutationOwner.flatMap(Self.requestIdentity(for:))
                : identity
            // Finished goes to the audiobook that was playing; its book's
            // page and cards show it too.
            let bookId = self.player.context?.workId
            let finishedBefore = LastPlayedAudiobookStore.book(for: targetIdentity)?.startedAt ?? Date()
            await AudioPlaybackStore.shared.close()
            guard let mutationOwner else {
                guard self.observation != nil,
                      Self.matchesActiveProfile(targetIdentity) else { return }
                CarPlayTemplates.showAlert(
                    AppLanguage.string(.settingsProfilePrefsUnreachable),
                    on: self.interfaceController
                )
                return
            }
            let outcome = await PersonalStateSync.outcome {
                try await PersonalStateSync.set(.watched, contentId: contentId, to: true, owner: mutationOwner)
            }
            switch outcome {
            case .applied:
                LastPlayedAudiobookStore.clear(
                    contentId: contentId,
                    for: targetIdentity,
                    notNewerThan: finishedBefore
                )
                if Self.matchesActiveProfile(targetIdentity) {
                    PersonalStateSync.invalidateItemState(contentId: contentId, seriesId: bookId)
                    self.onHomeContentChanged?()
                }
            case .failed, .held:
                guard self.observation != nil,
                      Self.matchesActiveProfile(targetIdentity) else { return }
                let message = PersonalStateNotice(outcome)?.title
                    ?? AppLanguage.string(.settingsProfilePrefsUnreachable)
                CarPlayTemplates.showAlert(message, on: self.interfaceController)
            case .skipped:
                break
            }
        }
    }

    private func startOver(contentId: String, generation: Int) {
        guard player.activeSessionGeneration == generation, player.context?.contentId == contentId else {
            return
        }
        if interfaceController.topTemplate === moreTemplate {
            CarPlayTemplates.pop(to: CPNowPlayingTemplate.shared, on: interfaceController)
        }
        Task { [weak self] in
            guard let self,
                  self.player.activeSessionGeneration == generation,
                  self.player.context?.contentId == contentId else {
                return
            }
            let outcome = await AudioPlaybackStore.shared.restart(contentId: contentId)
            if case .failed(let error) = outcome, self.observation != nil {
                CarPlayTemplates.showAlert(CarPlayTemplates.playbackFailureMessage(error), on: self.interfaceController)
            }
        }
    }

    private func stopListening(contentId: String, generation: Int) {
        guard player.activeSessionGeneration == generation, player.context?.contentId == contentId else {
            return
        }
        Task { [weak self] in
            guard let self,
                  self.player.activeSessionGeneration == generation,
                  self.player.context?.contentId == contentId else {
                return
            }
            await AudioPlaybackStore.shared.close()
        }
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
        chaptersOffset = nil
        chaptersBookId = player.context?.contentId
        let template = CPListTemplate(title: AppLanguage.string(.detailAudiobookChapters), sections: [])
        CarPlayTemplates.show([chaptersSection()], in: template, emptyTitle: AppLanguage.string(.rowPageEmpty))
        guard pushOverNowPlaying(template) else { return }
        chaptersTemplate = template
    }

    /// The chapters around the current one, paging forward with a wrap-around
    /// More row when a book has more chapters than the car displays.
    private func chaptersSection() -> CPListSection {
        let chapters = player.chapters
        let current = player.currentChapter
        let locale = AppLanguage.formattingLocale
        let page = CarPlayChapterWindow.window(
            count: chapters.count,
            currentIndex: chapters.firstIndex { $0.id == current?.id },
            offset: chaptersOffset,
            maximumItemCount: CPListTemplate.maximumItemCount
        )
        var items = chapters[page.range].map { chapter in
            let item = CPListItem(
                text: chapter.displayTitle(locale: locale),
                detailText: PlayerTimeFormatter.formatHMS(chapter.startSeconds)
            )
            item.isPlaying = chapter.id == current?.id
            item.handler = { [weak self] _, completion in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.player.jumpToChapter(chapter)
                    if self.interfaceController.topTemplate === self.chaptersTemplate {
                        CarPlayTemplates.pop(to: CPNowPlayingTemplate.shared, on: self.interfaceController)
                    }
                }
                completion()
            }
            return item
        }
        if let nextOffset = page.nextOffset {
            items.append(CarPlayTemplates.moreItem { [weak self] completion in
                guard let self, let template = self.chaptersTemplate else { return completion() }
                self.chaptersOffset = nextOffset
                CarPlayTemplates.show(
                    [self.chaptersSection()],
                    in: template,
                    emptyTitle: AppLanguage.string(.rowPageEmpty)
                )
                completion()
            })
        }
        return CPListSection(items: items)
    }

    private static func requestIdentity(for auth: CapturedOrdinaryRequestAuth) -> HTTPRequestIdentity? {
        guard let profileId = auth.profileId, !profileId.isEmpty,
              let localAccountId = auth.account.localAccountId, !localAccountId.isEmpty else {
            return nil
        }
        return HTTPRequestIdentity(
            serverId: auth.account.serverId,
            serverURL: auth.account.serverURL,
            profileId: profileId,
            clientFamily: AppleDeviceIdentity.current.clientFamily,
            localAccountId: localAccountId
        )
    }

    private static func sameProfile(_ lhs: HTTPRequestIdentity, _ rhs: HTTPRequestIdentity) -> Bool {
        lhs.serverId == rhs.serverId
            && lhs.localAccountId == rhs.localAccountId
            && lhs.profileId == rhs.profileId
    }

    private static func matchesActiveProfile(_ identity: HTTPRequestIdentity?) -> Bool {
        guard let identity, let active = HTTPRequestIdentity.activeProfile() else {
            return false
        }
        return sameProfile(active, identity)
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

/// The chapters a list shows when the car limits its length: starts just
/// before the current chapter and pages through every chapter with a
/// wrap-around `nextOffset` when they exceed `maximumItemCount`.
enum CarPlayChapterWindow {
    static func range(count: Int, currentIndex: Int?, limit: Int) -> Range<Int> {
        let limit = max(1, limit)
        guard count > limit else { return 0..<count }
        let start = min(max(0, (currentIndex ?? 0) - 2), count - limit)
        return start..<(start + limit)
    }

    static func window(
        count: Int,
        currentIndex: Int?,
        offset: Int?,
        maximumItemCount: Int
    ) -> (range: Range<Int>, nextOffset: Int?) {
        let limit = max(1, maximumItemCount)
        guard count > limit else { return (0..<max(0, count), nil) }
        let pageSize = max(1, limit - 1)
        let start: Int
        if let offset, offset >= 0, offset < count {
            start = offset
        } else {
            start = range(count: count, currentIndex: currentIndex, limit: pageSize).lowerBound
        }
        let end = min(count, start + pageSize)
        return (start..<end, end < count ? end : 0)
    }
}
#endif
