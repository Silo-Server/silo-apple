#if os(tvOS)
import XCTest
@testable import Silo

/// What the rows under the Apple TV player's buttons and the channel list's
/// side menu hold.
@MainActor
final class TVPlayerRowsTests: XCTestCase {
    private func defaults() throws -> SharedDefaults {
        let name = "TVPlayerRowsTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { suite.removePersistentDomain(forName: name) }
        return SharedDefaults(suite: suite, standard: suite)
    }

    private func channel(_ id: Int) -> LiveTVOnNowItem { LiveTVOnNowItem(channel: LiveTVChannel(id: "\(id)", name: "Channel \(id)")) }

    func testRecentChannelsAreKeptNewestFirstForEachProfile() throws {
        let defaults = try defaults()
        let first = LiveTVRecentStore(defaults: defaults, owner: { "server|a" })
        for id in 1...25 { first.note("\(id)") }
        first.note("20")

        XCTAssertEqual(first.load().prefix(3), ["20", "25", "24"])
        XCTAssertEqual(first.load().count, LiveTVRecentStore.limit)
        XCTAssertEqual(LiveTVRecentStore(defaults: defaults, owner: { "server|b" }).load(), [])
        XCTAssertEqual(LiveTVRecentStore(defaults: defaults, owner: { nil }).load(), [])
    }

    func testAChannelCanBeTakenOutOfRecent() throws {
        let defaults = try defaults()
        let store = LiveTVRecentStore(defaults: defaults, owner: { "server|a" })
        for id in 1...3 { store.note("\(id)") }
        store.remove("2")
        store.remove("9")
        XCTAssertEqual(store.load(), ["3", "1"])
    }

    /// The server can be away for a moment. The row stays, and is asked for again.
    func testAFailedReadKeepsTheRowItHad() async throws {
        struct Away: Error {}
        var isAway = false
        var reads = 0
        var service = LiveTVService.live
        service.onNowPage = { _ in
            reads += 1
            if isAway { throw Away() }
            return LiveTVOnNowPage(
                items: (1...3).map { LiveTVOnNowItem(channel: LiveTVChannel(id: "\($0)", name: "News \($0)")) },
                page: .init(hasMore: false), position: .init(offset: 0), lineupRevision: "r", serverTime: .now, timezone: "UTC"
            )
        }
        let store = LiveTVStore(service: service)
        let rows = LiveTVPlayerRows()
        var current = LiveTVChannel(id: "2", name: "News 2")
        current.group = "News"

        rows.refresh(for: current, store: store)
        try await waitUntil { rows.neighbours?.items.count == 3 }
        rows.refresh(for: current, store: store)
        XCTAssertEqual(reads, 1, "It is still good")

        isAway = true
        rows.historyChanged()
        rows.refresh(for: current, store: store)
        try await waitUntil { reads == 2 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(rows.neighbours?.items.count, 3)

        // The profile may have lost these channels, so their names don't stay.
        rows.lineupChanged()
        rows.refresh(for: current, store: store)
        try await waitUntil { rows.neighbours == nil }
    }

    func testAFavoriteShowsOnTheCardsAtOnce() async throws {
        var service = LiveTVService.live
        service.onNowPage = { _ in
            LiveTVOnNowPage(
                items: (1...2).map { LiveTVOnNowItem(channel: LiveTVChannel(id: "\($0)", name: "News \($0)")) },
                page: .init(hasMore: false), position: .init(offset: 0), lineupRevision: "r", serverTime: .now, timezone: "UTC"
            )
        }
        let rows = LiveTVPlayerRows()
        var current = LiveTVChannel(id: "1", name: "News 1")
        current.group = "News"
        rows.refresh(for: current, store: LiveTVStore(service: service))
        try await waitUntil { rows.item("2") != nil }
        rows.mark("2", favorite: true)
        XCTAssertEqual(rows.item("2")?.channel.favorite, true)
        XCTAssertEqual(rows.item("1")?.channel.favorite, false)
    }

    func testAnotherChannelWatchedMakesTheRowsReadAgain() async throws {
        var reads = 0
        var service = LiveTVService.live
        service.onNowPage = { _ in
            reads += 1
            return LiveTVOnNowPage(
                items: (1...3).map { LiveTVOnNowItem(channel: LiveTVChannel(id: "\($0)", name: "News \($0)")) },
                page: .init(hasMore: false), position: .init(offset: 0), lineupRevision: "r", serverTime: .now, timezone: "UTC"
            )
        }
        let store = LiveTVStore(service: service)
        let rows = LiveTVPlayerRows()
        var current = LiveTVChannel(id: "2", name: "News 2")
        current.group = "News"
        rows.refresh(for: current, store: store)
        try await waitUntil { rows.neighbours != nil }
        rows.historyChanged()
        rows.refresh(for: current, store: store)
        try await waitUntil { reads == 2 }
    }

    func testAnOnDeckCardHidesTheStillOfAnUnwatchedEpisode() throws {
        func card(isStill: Bool?, played: Bool = false) throws -> PlayerOnDeckItem {
            let item = try JSONDecoder().decode(SectionItem.self, from: Data(
                #"{"contentId":"e","type":"episode","title":"T","positionSeconds":\#(played ? 60 : 0)}"#.utf8
            ))
            return PlayerOnDeckItem(item: item, artworkUrl: "/still.jpg", artworkIsEpisodeStill: isStill)
        }
        let hides = EpisodeSpoilerSettings(hidesImages: true, hidesOverviews: false)
        XCTAssertTrue(try card(isStill: true).hidesArtwork(using: hides))
        XCTAssertFalse(try card(isStill: false).hidesArtwork(using: hides), "A picture of the series")
        XCTAssertFalse(try card(isStill: true, played: true).hidesArtwork(using: hides))
        XCTAssertFalse(try card(isStill: true).hidesArtwork(using: .off))
    }

    func testALaterEpisodeStaysInTheLibraryThatPlays() throws {
        let player = PlayerViewModel()
        defer { player.cleanup() }
        var request = PlayerViewModel.LoadRequest(
            contentId: "e1", preferredFileId: nil, preferredAudioTrackIndex: nil, preferredSubtitleTrackIndex: nil,
            preferredSidecarSubtitleTrackId: nil, startFromBeginning: false
        )
        request.libraryId = 9
        player.lastLoadRequest = request
        let episode = try JSONDecoder().decode(
            EpisodeListItem.self, from: Data(#"{"contentId":"e4","seasonNumber":1,"episodeNumber":4,"title":"T"}"#.utf8)
        )
        player.playUpcomingEpisode(PlayerNextUpEpisode(episode: episode, seriesId: "s", seriesTitle: "Show"))
        XCTAssertEqual(player.lastLoadRequest?.contentId, "e4")
        XCTAssertEqual(player.lastLoadRequest?.libraryId, 9)
    }

    /// Rows on screen are only drawn again when this changes.
    func testTimeLeftMovesOnEachHalfMinute() {
        let start = Date(timeIntervalSinceReferenceDate: 60)
        XCTAssertEqual(start.addingTimeInterval(29).halfMinute, start.halfMinute)
        XCTAssertNotEqual(start.addingTimeInterval(30).halfMinute, start.halfMinute)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    func testARowShowsTenChannelsOnEitherSideOfTheCurrentOne() throws {
        let items = (100..<150).map(channel)
        let middle = try XCTUnwrap(LiveTVPlayerRows.window(of: items, around: "125", offset: 0, reach: 10))
        XCTAssertEqual(middle.items.map(\.id), (115...135).map(String.init))
        XCTAssertTrue(middle.hasEarlier)

        let start = try XCTUnwrap(LiveTVPlayerRows.window(of: items, around: "102", offset: 0, reach: 10))
        XCTAssertEqual(start.items.first?.id, "100")
        XCTAssertFalse(start.hasEarlier)
        // The page itself begins further down the group.
        XCTAssertEqual(LiveTVPlayerRows.window(of: items, around: "102", offset: 40, reach: 10)?.hasEarlier, true)
        XCTAssertNil(LiveTVPlayerRows.window(of: items, around: "7", offset: 0, reach: 10))
    }

    func testALongSectionOfTheSideMenuHoldsTheNameInUseAndAWayToAll() {
        let few = (1...10).map { "Group \($0)" }
        let many = few + ["Group 11"]
        let names = { (all: [String], inUse: String?) in
            LiveTVListEntry.names(all, inUse: inUse, make: LiveTVListScope.group, more: .everyGroup)
        }
        XCTAssertEqual(names(few, nil).count, 10)
        XCTAssertEqual(names(many, nil), [.everyGroup])
        XCTAssertEqual(names(many, "Group 4"), [.scope(.group("Group 4")), .everyGroup])
        XCTAssertEqual(names([], nil), [])
    }

    func testTheTipGoesAfterThreeHoldsOrWhenItIsHidden() throws {
        let defaults = try defaults()
        let tip = LiveTVListTip(defaults: defaults, owner: { "server|a" })
        tip.noteHold()
        tip.noteHold()
        XCTAssertTrue(tip.isNeeded, "Two holds can be slow presses")
        tip.noteHold()
        XCTAssertFalse(tip.isNeeded)

        let other = LiveTVListTip(defaults: defaults, owner: { "server|b" })
        XCTAssertTrue(other.isNeeded)
        other.hide()
        XCTAssertFalse(other.isNeeded)
    }

    func testTheLiveTimelineCoversTheProgramAndAnEarlierPosition() {
        let now = Date(timeIntervalSince1970: 10_000)
        let program = (start: now.addingTimeInterval(-600), end: now.addingTimeInterval(1_200))
        var rewind = LiveTVRewind(start: 0, live: 1_800, position: 1_800, length: 1_800)

        let span = LiveTVSpan(rewind, program: program, now: now)
        XCTAssertEqual(span.start, 1_200)
        XCTAssertEqual(span.fraction(rewind.live), 1.0 / 3, accuracy: 0.001)
        XCTAssertEqual(span.fraction(0), 0)
        XCTAssertEqual(
            LiveTVSpan(rewind, program: (now, now.addingTimeInterval(600)), now: now).end, 2_400, "A program that begins right now"
        )

        rewind.position = 900
        XCTAssertEqual(LiveTVSpan(rewind, program: program, now: now).start, 900, "The viewer went back past its start")
        XCTAssertEqual(LiveTVSpan(rewind, program: nil, now: now), LiveTVSpan(rewind, program: (now, now), now: now))

        // Picking a place before the program: it has to be seen to move.
        rewind.position = 1_800
        let near = LiveTVSpan(rewind, program: program, now: now, target: 900)
        XCTAssertGreaterThan(near.fraction(900), near.fraction(600))
        XCTAssertEqual(near, LiveTVSpan(rewind, program: program, now: now, target: 600), "The bar itself stands still")
        XCTAssertEqual(LiveTVSpan(rewind, program: program, now: now, target: 1_500), span)
    }

    func testAStarSetDuringAReadStays() async throws {
        var answers: [CheckedContinuation<Void, Never>] = []
        var service = LiveTVService.live
        service.setFavorite = { _, _ in try await Task.sleep(for: .seconds(30)) }
        service.onNowPage = { query in
            // Channels watched on this simulator before are asked for one by one.
            if query.channelId == nil { await withCheckedContinuation { answers.append($0) } }
            return LiveTVOnNowPage(
                items: (1...2).map { LiveTVOnNowItem(channel: LiveTVChannel(id: "\($0)", name: "News \($0)")) },
                page: .init(hasMore: false), position: .init(offset: 0), lineupRevision: "r", serverTime: .now, timezone: "UTC"
            )
        }
        let store = LiveTVStore(service: service)
        var current = LiveTVChannel(id: "1", name: "News 1")
        current.group = "News"
        let rows = store.stream.rows
        rows.refresh(for: current, store: store)
        try await waitUntil { !answers.isEmpty }
        let write = Task { await store.setFavorite(channelId: "2", favorite: true) }
        defer { write.cancel(); store.reset() }
        await Task.yield()
        answers.forEach { $0.resume() }
        try await waitUntil { rows.item("2") != nil }
        XCTAssertEqual(rows.item("2")?.channel.favorite, true)
    }

    func testAHeldSeekCanBeTakenBack() {
        let player = PlayerViewModel()
        defer { player.cleanup() }
        player.duration = 3_600
        player.currentTime = 100
        player.beginHoldSeek(forward: true)
        player.updateScrub(fraction: 0.5)
        player.commitHoldSeek()
        XCTAssertEqual(player.returnPoint, 100)
    }

    func testALongJumpCanBeTakenBackAndASkipCannot() {
        let player = PlayerViewModel()
        defer { player.cleanup() }
        player.duration = 3_600
        player.currentTime = 100
        player.jumpToChapter(at: 110)
        XCTAssertNil(player.returnPoint)

        player.currentTime = 100
        player.jumpToChapter(at: 900)
        XCTAssertEqual(player.returnPoint, 100)
        player.goToReturnPoint()
        XCTAssertNil(player.returnPoint)
    }

    func testTheWayBackBelongsToTheFileItWasIn() throws {
        let player = PlayerViewModel()
        defer { player.cleanup() }
        func version(_ id: Int) throws -> FileVersion {
            try JSONDecoder().decode(FileVersion.self, from: Data(#"{"fileId":\#(id)}"#.utf8))
        }
        player.bindMarkerReconciliationForTesting(
            sessionId: "s", detail: Self.episode("e1", season: 1, number: 1), version: try version(7)
        )
        player.duration = 3_600
        player.currentTime = 100
        player.jumpToChapter(at: 900)
        player.adoptReplannedVersion(try version(7))
        XCTAssertEqual(player.returnPoint, 100)
        player.adoptReplannedVersion(try version(8))
        XCTAssertNil(player.returnPoint, "Another edition has its own times")
    }

    func testTheWayBackRunsOutLikeASkipPill() throws {
        let player = PlayerViewModel()
        defer { player.cleanup() }
        player.duration = 3_600
        player.currentTime = 100
        player.jumpToChapter(at: 900)
        let offer = try XCTUnwrap(player.returnOffer)
        let end = try XCTUnwrap(offer.deadline)
        XCTAssertEqual(offer.progress(at: end.addingTimeInterval(-offer.total)), 0, accuracy: 0.001)
        XCTAssertEqual(offer.progress(at: end.addingTimeInterval(-offer.total / 2)), 0.5, accuracy: 0.001)
        XCTAssertEqual(offer.progress(at: end), 1, accuracy: 0.001)
    }

    func testTheBufferStaysInPlaceWhileASkipIsOnItsWay() {
        XCTAssertEqual(PlayerViewModel.bufferedAhead(of: 110, before: 100, end: 160), 50)
        XCTAssertEqual(PlayerViewModel.bufferedAhead(of: 90, before: 100, end: 160), 70)
        XCTAssertEqual(PlayerViewModel.bufferedAhead(of: 200, before: 100, end: 160), 0, "Past the buffer")
        XCTAssertEqual(PlayerViewModel.bufferedAhead(of: 20, before: 100, end: 160), 0, "Long before it")
    }

    func testAnEpisodeIsNamedByItsSeasonOnlyWhenThatIsAnother() {
        func name(_ season: Int?, _ episode: Int?, end: Int? = nil, labels: String? = nil) -> TVPlayerEpisodeName {
            TVPlayerEpisodeName(
                title: "The Return", season: season, episode: episode, end: end, playingSeason: 1,
                labels: labels, airDate: "2026-11-20", locale: Locale(identifier: "en_US")
            )
        }
        XCTAssertEqual(name(1, 3).mark, "E3")
        XCTAssertEqual(name(1, 3).spoken, "Season 1, Episode 3")
        XCTAssertEqual(name(2, 1).mark, "S2 E1", "Another season than the one playing")
        XCTAssertEqual(name(1, 3, end: 4).mark, "S1·E3–E4")
        XCTAssertEqual(name(2026, 296, labels: EpisodeLabel.airDateLabels).mark, "Nov 20, 2026", "Its number is made up")
        XCTAssertNil(name(nil, nil).mark, "A film")
    }

    func testAWrongPickLeadsBackToWhatPlayed() throws {
        let player = PlayerViewModel()
        defer { player.cleanup() }
        func pick(_ id: String) throws {
            let item = try JSONDecoder().decode(SectionItem.self, from: Data(#"{"contentId":"\#(id)","type":"episode","title":"T"}"#.utf8))
            player.switchTitle { player.playOnDeckItemNow(PlayerOnDeckItem(item: item)) }
        }
        XCTAssertNil(player.titleReturn)
        let version = try JSONDecoder().decode(FileVersion.self, from: Data(#"{"fileId":7}"#.utf8))
        player.bindMarkerReconciliationForTesting(sessionId: "s", detail: Self.episode("e1", season: 1, number: 1), version: version)
        player.currentTime = 754
        try pick("e3")
        XCTAssertEqual(player.titleReturn?.detail.contentId, "e1")
        XCTAssertEqual(player.titleReturn?.position, 754)
        XCTAssertEqual(player.titleReturn?.fileId, 7)
        try pick("e4")
        XCTAssertEqual(player.titleReturn?.detail.contentId, "e1", "Not the first wrong pick")
        player.goToReturnTitle()
        XCTAssertNil(player.titleReturn)
    }

    func testTheWayBackNamesWhatItLeadsTo() {
        let locale = Locale(identifier: "en_US")
        let left = TVTitleReturn(detail: Self.episode("e1", season: 1, number: 1), fileId: nil, libraryId: nil, position: 1)
        XCTAssertEqual(left.name(playing: Self.episode("e3", season: 1, number: 3), locale: locale), "E1")
        XCTAssertEqual(left.name(playing: Self.episode("e9", season: 2, number: 1), locale: locale), "S1 E1")
        XCTAssertEqual(left.name(playing: Self.episode("x", season: 1, number: 1, series: "other"), locale: locale), "Show")
    }

    private static func episode(_ id: String, season: Int, number: Int, series: String = "s") -> WatchDetail {
        WatchDetail(
            contentId: id, type: "episode", title: "T", year: nil, overview: nil, versions: [], subtitles: nil,
            intro: nil, credits: nil, userData: nil, seriesId: series, seriesTitle: "Show", seasonNumber: season,
            episodeNumber: number, effectiveShowForcedSubtitles: nil
        )
    }

    func testThePicturesReadyAreThoseTheRowOpensWith() {
        XCTAssertEqual(PlayerViewModel.chaptersOnScreen(around: 10, count: 30), 9..<17)
        XCTAssertEqual(PlayerViewModel.chaptersOnScreen(around: 0, count: 30), 0..<8)
        XCTAssertEqual(PlayerViewModel.chaptersOnScreen(around: 29, count: 30), 28..<30)
        XCTAssertEqual(PlayerViewModel.chaptersOnScreen(around: 0, count: 1), 0..<1)
    }

    func testTheAnnouncedPictureOfAChapterIsRead() throws {
        let json = """
        { "type": "event", "session_id": "s", "name": "chapter_thumbnail_ready",
          "payload": { "session_id": "s", "file_id": 7, "chapter_index": 3, "thumbnail_url": "/3.jpg", "thumbnail_thumbhash": "abc" } }
        """
        let event = try JSONDecoder().decode(PlaybackRealtimeEventEnvelope.self, from: Data(json.utf8))
        let picture = try XCTUnwrap(PlaybackRealtimeChapterThumbnailReadyPayload(payload: event.payload))
        XCTAssertEqual(event.name, .chapterThumbnailReady)
        XCTAssertEqual([picture.fileId, picture.chapterIndex], [7, 3])
        XCTAssertEqual(picture.url, "/3.jpg")
        XCTAssertEqual(picture.thumbhash, "abc")
    }

    func testTheServersPicturesJoinTheFilesChaptersByTime() {
        let server = [
            PlayerChapterInfo(index: 0, title: "A", time: 0, thumbnailUrl: "/0", thumbnailThumbhash: nil),
            PlayerChapterInfo(index: 1, title: "B", time: 300.04, thumbnailUrl: "/1", thumbnailThumbhash: nil)
        ]
        let file = [0.0, 300, 450].enumerated().map { PlayerChapterInfo(index: $0, title: "File \($0)", time: $1) }
        let joined = PlayerChapterInfo.adding(picturesOf: server, to: file)
        XCTAssertEqual(joined.map(\.thumbnailUrl), ["/0", "/1", nil])
        XCTAssertEqual(joined.map(\.title), ["File 0", "File 1", "File 2"])
        XCTAssertEqual(PlayerChapterInfo.adding(picturesOf: [], to: file), file)
    }

    func testPictureSubtitlesRiseTogetherAndOnlyWhenCovered() {
        let video = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let upper = CGRect(x: 600, y: 880, width: 700, height: 50), lower = CGRect(x: 600, y: 940, width: 700, height: 50)
        let sign = CGRect(x: 600, y: 60, width: 300, height: 50)
        XCTAssertEqual(AetherSubtitleOverlay.imageLift([upper, lower, sign], above: 770, videoRect: video), 220)
        XCTAssertEqual(AetherSubtitleOverlay.imageLift([sign], above: 770, videoRect: video), 0)
        XCTAssertEqual(AetherSubtitleOverlay.imageLift([lower], above: 1_000, videoRect: video), 0)
        XCTAssertEqual(AetherSubtitleOverlay.imageLift([lower], above: nil, videoRect: video), 0)
    }

    func testTheSleepTimerGoesOnWithWhatAnotherPlayerHadLeft() {
        let timer = SleepTimer()
        timer.start(seconds: 95)
        XCTAssertTrue(timer.isActive)
        XCTAssertEqual(timer.remainingSeconds, 95)
        XCTAssertEqual(timer.activePresetMinutes, 2)
        timer.cancel()
    }
}
#endif
