import AVFoundation
import XCTest
@testable import Silo

@MainActor
final class LiveTVStreamTests: XCTestCase {
    func testBrowseStopsAtOneWindowAndDoesNotSendAnOffsetWithACursor() async throws {
        let listing = LiveTVListing(search: "Final", group: "Sports", offset: 80)
        var reads = 0
        let result = try await LiveTVOnNowLoader.load(LiveTVOnNowRequest(listing: listing)) { query in
            var parameters: [String: String] = [:]
            parameters["cursor"] = query.cursor
            query.listing?.apply(to: &parameters)
            XCTAssertEqual(parameters["q"], "Final")
            XCTAssertEqual(parameters["group"], "Sports")
            XCTAssertEqual(parameters["offset"], reads == 0 ? "80" : nil)
            XCTAssertEqual(query.cursor, reads == 0 ? nil : "more")
            XCTAssertEqual(query.limit, reads == 0 ? 40 : 30)
            let range = reads == 0 ? 80..<90 : 90..<120
            reads += 1
            return LiveTVOnNowPage(
                items: range.map { LiveTVOnNowItem(channel: LiveTVChannel(id: String($0), name: "Sports")) },
                page: LiveTVPageInfo(hasMore: true, nextCursor: "more"),
                lineupRevision: "r", serverTime: .now, timezone: "UTC"
            )
        }
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(result.items.last?.channel.id, "119")
        XCTAssertTrue(result.hasMoreChannels)
    }

    func testLiveChannelAndEndedNotification() throws {
        let channel = try HTTPClient.makeJSONDecoder().decode(LiveTVChannel.self, from: Data(
            #"{"id":"ch1","name":"Cinema","mode":"live","logo_tone":"dark"}"#.utf8
        ))
        XCTAssertTrue(channel.isLive)
        XCTAssertEqual(channel.logoTone, "dark")
        XCTAssertFalse(LiveTVChannel(id: "ch2", name: "Movies").isLive)
        let frame = try JSONDecoder().decode(LiveTVRealtime.Frame.self, from: Data(
            #"{"type":"event","channel":"tv","event":"tv.session_ended","data":{"session_id":"s","reason":"access_changed"}}"#.utf8
        ))
        XCTAssertEqual(frame.event(channel: "tv")?.kind, .sessionEnded("s", "access_changed"))
    }

    func testMasterUsesOnlyTheSessionOrigin() throws {
        var session = LiveTVStreamSession(id: "a", channelId: "c", state: "ready",
                                          heartbeatIntervalSeconds: 15, timeshiftWindowSeconds: 0,
                                          masterUrl: "/api/v2/tv/live/s/demo/master.m3u8")
        XCTAssertEqual(try session.media(on: "https://example.org:8443").absoluteString,
                       "https://example.org:8443/api/v2/tv/live/s/demo/master.m3u8")
        // Saved with the path a reverse proxy serves it under.
        XCTAssertEqual(try session.media(on: "https://user@example.org/silo%20tv/").absoluteString,
                       "https://example.org/silo%20tv/api/v2/tv/live/s/demo/master.m3u8")
        for invalid in ["//other.example/master.m3u8", "/api/v2/tv/live/s/../master.m3u8", ""] {
            session.masterUrl = invalid
            XCTAssertThrowsError(try session.media(on: "https://example.org"))
        }
    }

    #if os(iOS) || os(tvOS)
    func testTuningBridgesTheWaitForAMovingPictureWithoutMaskingScheduleGapsOrErrors() {
        let starting = LiveChannelSession.Phase.playing
        XCTAssertEqual(starting.displayed(showsPicture: false), .tuning)
        XCTAssertEqual(starting.displayed(showsPicture: true), .playing)
        for phase in [LiveChannelSession.Phase.nothingPlaying(between: true), .channelGone,
                      .unreachable, .startFailed(transient: false)] {
            XCTAssertEqual(phase.displayed(showsPicture: false), phase)
        }
    }

    private func waitUntil(_ ready: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(ready(), "Timed out", file: file, line: line)
    }

    #if os(iOS)
    func testPictureSwipeChangesOneLevelAndIgnoresShortOrSidewaysDrags() {
        let up = CGSize(width: 13, height: -110)
        let down = CGSize(width: -15, height: 98)
        XCTAssertEqual(LiveTVPictureSwipe(translation: up, fullScreen: false), .expand)
        XCTAssertNil(LiveTVPictureSwipe(translation: up, fullScreen: true))
        XCTAssertEqual(LiveTVPictureSwipe(translation: down, fullScreen: true), .shrink)
        XCTAssertEqual(LiveTVPictureSwipe(translation: down, fullScreen: false), .dock)
        for wide in [true, false] {
            XCTAssertNil(LiveTVPictureSwipe(translation: CGSize(width: 4, height: -20), fullScreen: wide))
            XCTAssertNil(LiveTVPictureSwipe(translation: CGSize(width: -165, height: 86), fullScreen: wide))
        }
    }

    #endif

    func testReturningToLiveDuringHandoffRetiresTheGrantAndSkipsTheSupersededVirtualTune() async throws {
        var pending: CheckedContinuation<Void, Never>?
        var events: [String] = []
        let service = LiveTVStreamService(server: "https://example.org", start: { id, replacing, _, _ in
            XCTAssertNil(replacing)
            events.append("start " + id)
            if id == "one" { await withCheckedContinuation { pending = $0 } }
            return LiveTVStreamSession(id: "s-" + id, channelId: id, state: "starting",
                                       heartbeatIntervalSeconds: 15, timeshiftWindowSeconds: 0)
        }, read: { _ in throw CancellationError() }, heartbeat: { _, _ in throw CancellationError() },
        stop: { events.append("stop " + $0) })
        let player = LiveTVStreamPlayer { service }
        var first = LiveTVChannel(id: "one", name: "One")
        first.mode = "live"
        var second = LiveTVChannel(id: "two", name: "Two")
        second.mode = "live"
        player.tune(first)
        try await waitUntil { pending != nil }
        player.tune(LiveTVChannel(id: "virtual", name: "Cinema"))
        XCTAssertTrue(player.expanded)
        XCTAssertEqual(player.channel?.id, "virtual")
        player.tune(second)
        try await waitUntil { events.last == "start two" }
        pending?.resume()
        try await waitUntil { events.last == "stop s-one" }
        player.ended(id: "s-one", reason: "access_changed")
        XCTAssertEqual(player.channel?.id, second.id)
        XCTAssertNil(player.scheduled)
        await player.stopBeforeSwitch {}
        XCTAssertEqual(events, ["start one", "start two", "stop s-one", "stop s-two"])
    }

    #if os(tvOS)
    func testLivePlayerCanStepAcrossPagesBeforeOpeningAScheduledSession() async throws {
        let scheduler = LiveTVManualScheduler()
        let first = LiveTVChannel(id: "one", name: "News")
        var stream = LiveTVChannel(id: "two", name: "Studio")
        stream.mode = "live"
        let last = LiveTVChannel(id: "three", name: "Cinema")
        let lineup = [first, stream, last]
        var service = LiveTVService.live
        service.supportsLive = { true }
        service.firstPage = {
            LiveTVChannelList(items: [first], page: .init(hasMore: true), lineupRevision: "1")
        }
        var attempts = 0
        service.channels = {
            attempts += 1
            if attempts == 1 { throw LiveTVFixtures.problem("invalid_cursor", status: 400) }
            if attempts == 2 { throw LiveTVFixtures.unreachable }
            return LiveTVChannelList(items: lineup, lineupRevision: "1")
        }
        service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: "1") }
        service.guidePage = { _ in throw CancellationError() }
        service.onNowPage = { _ in throw URLError(.unsupportedURL) }
        service.tune = { _ in XCTFail("A lineup retry must not retune"); throw CancellationError() }
        let store = LiveTVStore(service: service, scheduler: scheduler)
        defer { store.reset() }
        await store.loadLineup()
        XCTAssertNil(store.neighbour(of: stream.id, step: 1))

        store.watchChannel(stream.id)
        for attempt in 1...2 {
            try await waitUntil { scheduler.hasTimer(after: LiveTVStore.lineupRetry) }
            XCTAssertEqual(attempts, attempt)
            XCTAssertNil(store.neighbour(of: stream.id, step: 1))
            scheduler.advance(by: LiveTVStore.lineupRetry + 1)
        }
        try await waitUntil { store.neighbour(of: stream.id, step: 1) == last }
        // A list refresh during playback must preserve both neighbours.
        await store.loadLineup()
        XCTAssertEqual(store.neighbour(of: stream.id, step: -1), first)
        XCTAssertEqual(store.neighbour(of: stream.id, step: 1), last)
        store.watchChannel(nil)
        await store.loadLineup()
        XCTAssertNil(store.neighbour(of: stream.id, step: 1))
    }

    func testStepsUseTheRowsOnScreenAndNoneIsLostPastThem() async throws {
        let channels = (1...60).map { number in
            var channel = LiveTVChannel(id: String(number), name: "Station")
            channel.mode = "live"
            return channel
        }
        let scheduler = LiveTVManualScheduler()
        var service = LiveTVService.live
        service.supportsLive = { true }
        service.firstPage = {
            LiveTVChannelList(items: Array(channels.prefix(40)), page: .init(hasMore: true), lineupRevision: "1")
        }
        var completeReads = 0
        service.channels = {
            completeReads += 1
            return LiveTVChannelList(items: channels, lineupRevision: "1")
        }
        service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: "1") }
        service.guidePage = { _ in throw CancellationError() }
        service.onNowPage = { query in
            LiveTVOnNowPage(items: channels.prefix(40).map { LiveTVOnNowItem(channel: $0) }, page: .init(hasMore: true),
                            lineupRevision: "1", serverTime: scheduler.now, timezone: "UTC")
        }
        let store = LiveTVStore(service: service, scheduler: scheduler)
        defer { store.reset() }
        await store.loadLineup()
        store.showOnNow()
        try await waitUntil { store.onNow?.items.count == 40 }
        store.stream.tune(channels[37], store: store)
        store.watchChannel("38")

        store.stepChannel(1)
        XCTAssertEqual(store.stream.channel?.id, "39")
        store.stepChannel(1)
        XCTAssertEqual(store.stream.channel?.id, "40")
        XCTAssertEqual(completeReads, 0, "A channel that starts must not compete with the whole lineup")

        store.stepChannel(1)
        store.stepChannel(1)
        try await waitUntil { store.stream.channel?.id == "42" }
        XCTAssertEqual(completeReads, 1)
    }

    func testAStepThatWaitsForTheLineupEndsWithThePlayerOrItsPatience() async throws {
        let channels = (1...60).map { number in
            var channel = LiveTVChannel(id: String(number), name: "Station")
            channel.mode = "live"
            return channel
        }
        for leaves in [true, false] {
            let scheduler = LiveTVManualScheduler()
            var lineup: CheckedContinuation<Void, Never>?
            var service = LiveTVService.live
            service.supportsLive = { true }
            service.firstPage = {
                LiveTVChannelList(items: Array(channels.prefix(40)), page: .init(hasMore: true), lineupRevision: "1")
            }
            service.channels = { @MainActor in
                await withCheckedContinuation { lineup = $0 }
                return LiveTVChannelList(items: channels, lineupRevision: "1")
            }
            service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: "1") }
            service.guidePage = { _ in throw CancellationError() }
            service.onNowPage = { _ in
                LiveTVOnNowPage(items: channels.prefix(40).map { LiveTVOnNowItem(channel: $0) }, page: .init(hasMore: true),
                                lineupRevision: "1", serverTime: scheduler.now, timezone: "UTC")
            }
            let store = LiveTVStore(service: service, scheduler: scheduler)
            await store.loadLineup()
            store.showOnNow()
            try await waitUntil { store.onNow?.items.count == 40 }
            store.stream.tune(channels[39], store: store)
            store.watchChannel("40")
            store.stepChannel(1)
            try await waitUntil { lineup != nil }

            if leaves { store.stream.stop() } else { scheduler.sleep(for: LiveTVStore.stepPatience) }
            lineup?.resume()
            try await waitUntil { store.lineupIsComplete }
            XCTAssertEqual(store.stream.channel?.id, leaves ? nil : "40", "The player must not come back by itself")

            store.stream.tune(channels[39], store: store)
            store.stepChannel(1)
            XCTAssertEqual(store.stream.channel?.id, "41", "The old step must not add to a new one")
            store.reset()
        }
    }

    func testLiveSearchPreviewsRespectScopeWithoutApplyingTheDraft() async throws {
        var requests: [LiveTVOnNowQuery] = []
        var service = LiveTVService.live
        service.supportsLive = { true }
        service.onNowPage = { query in
            requests.append(query)
            return LiveTVOnNowPage(items: [], lineupRevision: "1", serverTime: .now, timezone: "UTC")
        }
        let store = LiveTVStore(service: service)
        store.search("Evening")
        store.setFilter(.all, group: "Sports")
        _ = try await store.previewTVSearch("  Match   day  ")
        XCTAssertEqual(requests.last?.listing?.search, "Match day")
        XCTAssertEqual(requests.last?.listing?.group, "Sports")
        XCTAssertEqual(requests.last?.listing?.offset, 0)
        XCTAssertEqual(store.listing.search, "Evening")
        XCTAssertEqual(store.listing.group, "Sports")
        XCTAssertNil(store.onNow)

        store.setFilter(.favorites)
        _ = try await store.previewTVSearch("Sports")
        XCTAssertEqual(requests.last?.favoritesOnly, true)
        XCTAssertNil(requests.last?.listing?.group)
        store.setFilter(.collection("local"))
        _ = try await store.previewTVSearch("")
        XCTAssertEqual(requests.last?.collectionId, "local")
        XCTAssertEqual(requests.last?.favoritesOnly, false)
        _ = try await store.previewTVSearch("Sports", everywhere: true)
        XCTAssertNil(requests.last?.collectionId)
        XCTAssertEqual(store.filter, .collection("local"))
        XCTAssertEqual(store.listing.search, "Evening")
    }

    func testLiveSearchReadsPastChannelNamesToThePrograms() async throws {
        func item(_ id: String, by: String, start: Date? = nil) -> LiveTVOnNowItem {
            var channel = LiveTVChannel(id: id, name: id)
            channel.matched = LiveTVSearchMatch(by: by, programTitle: start == nil ? nil : "News", programStartAt: start)
            return LiveTVOnNowItem(channel: channel)
        }
        let start = Date.now
        var cursors: [String?] = []
        var service = LiveTVService.live
        service.supportsLive = { true }
        service.onNowPage = { query in
            cursors.append(query.cursor)
            let first = query.cursor == nil
            return LiveTVOnNowPage(
                items: first ? [item("name", by: "channel")]
                    : [item("air", by: "program", start: start), item("soon", by: "upcoming", start: start.addingTimeInterval(3600))],
                page: LiveTVPageInfo(hasMore: true, nextCursor: first ? "two" : "three"),
                lineupRevision: "1", serverTime: start, timezone: "UTC"
            )
        }
        let page = try await LiveTVStore(service: service).previewTVSearch("news")
        XCTAssertEqual(cursors, [nil, "two"])
        let found = TVLiveTVSearchResults(page.items)
        XCTAssertEqual(found.channels.map(\.id), ["name"])
        XCTAssertEqual(found.onNow.map(\.id), ["air"])
        XCTAssertEqual(found.later.map(\.id), ["soon"])
    }

    func testPhonePlayerWaitsForTheLiveGrantAndCoverToRetire() async throws {
        var stopping: CheckedContinuation<Void, Never>?
        var started = false
        let service = LiveTVStreamService(server: "https://example.org", start: { id, _, _, _ in
            started = true
            return LiveTVStreamSession(id: "s", channelId: id, state: "starting",
                                       heartbeatIntervalSeconds: 15, timeshiftWindowSeconds: 0)
        }, read: { _ in throw CancellationError() }, heartbeat: { _, _ in throw CancellationError() },
        stop: { _ in await withCheckedContinuation { stopping = $0 } })
        let stream = LiveTVStreamPlayer { service }
        var channel = LiveTVChannel(id: "7", name: "Studio")
        channel.mode = "live"
        stream.tune(channel)
        stream.coverAppeared()
        try await waitUntil { started }
        stream.stop()
        try await waitUntil { stopping != nil }
        XCTAssertTrue(stream.blocksLibraryPlayer)
        stream.coverDismissed()
        XCTAssertTrue(stream.blocksLibraryPlayer)
        stopping?.resume()
        await stream.stopBeforeSwitch {}
        XCTAssertFalse(stream.blocksLibraryPlayer)
        stream.coverAppeared()
        XCTAssertTrue(stream.blocksLibraryPlayer)
    }

    /// SwiftUI says once more that a player closed when its picture is gone.
    /// The channel started meanwhile is another one, and opens its own.
    func testAPlayerThatClosesLateLeavesTheNextChannelOn() {
        for answers in [true, false] {
            let scheduler = LiveTVManualScheduler()
            let stream = LiveTVStreamPlayer(scheduler: scheduler) { throw CancellationError() }
            var one = LiveTVChannel(id: "one", name: "One"), two = LiveTVChannel(id: "two", name: "Two")
            one.mode = "live"
            two.mode = "live"
            stream.tune(one)
            stream.coverAppeared()
            stream.expanded = false
            XCTAssertNil(stream.channel)

            stream.tune(two)
            XCTAssertFalse(stream.expanded, "The player of the last channel closes first")
            stream.expanded = false
            XCTAssertEqual(stream.channel?.id, "two")
            if answers { stream.coverDismissed() } else { scheduler.advance(by: LiveTVStreamPlayer.coverLimit) }
            XCTAssertTrue(stream.expanded, "Also when nobody says that it closed")
            XCTAssertFalse(stream.coverPresented, "Nothing keeps a film away")
            stream.expanded = false
            XCTAssertEqual(stream.channel?.id, "two", "Also when it says so after the closing")

            stream.coverAppeared()
            stream.expanded = false
            XCTAssertNil(stream.channel, "Its own player still ends it")
            stream.reset()
        }
    }

    /// Also while the channel still opens. The next one waits until the server has the stream back.
    func testLeavingThePlayerForTheGuideEndsTheChannel() async throws {
        for whileOpening in [false, true] {
            var events: [String] = []
            var starting: CheckedContinuation<Void, Never>?
            var stopping: CheckedContinuation<Void, Never>?
            let service = LiveTVStreamService(server: "https://example.org", start: { id, replacing, _, _ in
                XCTAssertNil(replacing)
                events.append("start " + id)
                if whileOpening, id == "one" { await withCheckedContinuation { starting = $0 } }
                return LiveTVStreamSession(id: "s-" + id, channelId: id, state: "starting",
                                           heartbeatIntervalSeconds: 15, timeshiftWindowSeconds: 0)
            }, read: { _ in throw CancellationError() }, heartbeat: { _, _ in throw CancellationError() },
            stop: { id in
                if id == "s-one" { await withCheckedContinuation { stopping = $0 } }
                events.append("stop " + id)
            })
            let scheduler = LiveTVManualScheduler()
            let stream = LiveTVStreamPlayer(scheduler: scheduler) { service }
            var one = LiveTVChannel(id: "one", name: "One"), two = LiveTVChannel(id: "two", name: "Two")
            one.mode = "live"
            two.mode = "live"
            stream.tune(one)
            XCTAssertTrue(stream.expanded)
            stream.coverAppeared()
            try await waitUntil { whileOpening ? starting != nil : scheduler.hasTimer(after: LiveTVStreamController.poll) }

            stream.expanded = false
            XCTAssertNil(stream.channel)
            XCTAssertFalse(stream.expanded)
            XCTAssertEqual(stream.phase, .idle)
            XCTAssertFalse(stream.isOpen)
            XCTAssertTrue(stream.blocksLibraryPlayer)
            stream.expanded = false // Cover dismissal write-back.
            stream.coverDismissed()

            stream.tune(two)
            if whileOpening {
                // A start nobody wants any more holds no place on the server yet.
                try await waitUntil { events == ["start one", "start two"] }
                starting?.resume()
            } else {
                try await waitUntil { stopping != nil }
                try await Task.sleep(for: .milliseconds(50))
                XCTAssertEqual(events, ["start one"], "The next channel waits for the stream")
            }
            try await waitUntil { stopping != nil }
            stopping?.resume()
            try await waitUntil { events.contains("stop s-one") && events.contains("start two") }
            XCTAssertEqual(stream.channel?.id, "two")
            await stream.stopBeforeSwitch {}
            XCTAssertEqual(events.last, "stop s-two")
            XCTAssertFalse(stream.blocksLibraryPlayer)
        }
    }

    /// Where a page starts, as the server answers it.
    private func start(of listing: LiveTVListing?, limit: Int, in channels: [LiveTVChannel]) -> Int {
        guard let around = listing?.around, let index = channels.firstIndex(where: { $0.id == around }) else {
            return listing?.offset ?? 0
        }
        return max(0, index - limit / 2)
    }

    func testGuideFromPlayerIncludesALaterChannelAndReusesCurrentPages() async throws {
        let channels = (1...64).map { LiveTVChannel(id: String($0), name: "Station \($0)") }
        var service = LiveTVService.live
        service.supportsLive = { true }
        service.channels = { LiveTVChannelList(items: channels, lineupRevision: "1") }
        service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: "1") }
        var cardReads = 0
        var guideReads = 0
        service.onNowPage = { query in
            if let id = query.channelId {
                let items = channels.filter { $0.id == id }.map { LiveTVOnNowItem(channel: $0) }
                return LiveTVOnNowPage(items: items, lineupRevision: "1", serverTime: .now, timezone: "UTC")
            }
            cardReads += 1
            let offset = self.start(of: query.listing, limit: query.limit, in: channels)
            let items = channels.dropFirst(offset).prefix(query.limit).map { LiveTVOnNowItem(channel: $0) }
            return LiveTVOnNowPage(items: items, page: .init(hasMore: offset + items.count < channels.count),
                                   position: .init(offset: offset), lineupRevision: "1", serverTime: .now, timezone: "UTC")
        }
        service.guidePage = { query in
            if query.cursor == nil { guideReads += 1 }
            let offset = query.cursor.flatMap(Int.init) ?? self.start(of: query.listing, limit: query.limit, in: channels)
            let rows = channels.dropFirst(offset).prefix(query.limit).map { LiveTVGuideRow(channel: $0, cells: []) }
            let end = offset + rows.count
            return LiveTVGuidePage(items: rows, page: .init(hasMore: end < channels.count, nextCursor: String(end)),
                                   lineupRevision: "1", start: query.start, end: query.end, serverTime: .now, timezone: "UTC",
                                   position: .init(offset: offset))
        }
        let remembered = LiveTVGuideViewChoice.remembered()
        defer { remembered.remember() }
        LiveTVGuideViewChoice.onNow.remember()
        let store = LiveTVStore(service: service)
        store.showGuide()
        try await waitUntil { store.guide?.rows.count == 40 }
        store.resumeTVListing(.onNow)
        try await waitUntil { store.onNow?.items.count == 40 }
        store.loadMore(.onNow)
        try await waitUntil { store.onNow?.items.count == 64 }
        store.watchChannel("59")
        store.requestFullGuide(channelID: "59")
        store.resumeTVListing(.fullGuide)
        try await waitUntil { store.guide?.row(for: "59") != nil && store.guideLoad == .loaded }
        XCTAssertEqual(store.fullGuideRequests, 1)
        XCTAssertEqual(store.returnChannelID, "59")
        XCTAssertEqual(store.tvGuideView, .fullGuide)
        store.resumeTVListing(.onNow)
        store.requestFullGuide(channelID: "59")
        store.resumeTVListing(.fullGuide)
        await Task.yield()
        XCTAssertEqual(guideReads, 2)
        XCTAssertEqual(cardReads, 2)
        store.shiftWindow(by: LiveTVGuideLoader.shift)
        try await waitUntil { store.guideLoad == .loaded && !store.followsNow }
        store.requestFullGuide(channelID: "59")
        try await waitUntil { store.guideLoad == .loaded && store.followsNow }
        XCTAssertEqual(store.guide?.start, LiveTVGuideLoader.windowStart(now: store.serverNow))
        XCTAssertNotNil(store.guide?.row(for: "59"))

        store.resumeTVListing(.onNow)
        store.setFilter(.favorites)
        try await waitUntil { store.onNowLoad == .loaded }
        store.tvPanel = .filters
        store.leaveTVGuide()
        XCTAssertNil(store.returnChannelID)
        XCTAssertNil(store.tvPanel)
        // The Full Guide opened from the player is the view Live comes back to.
        XCTAssertEqual(store.tvGuideView, .fullGuide)
        XCTAssertEqual(LiveTVGuideViewChoice.remembered(), .fullGuide)
        store.resumeTVListing(.fullGuide)
        try await waitUntil { store.guide != nil && store.guideLoad == .loaded }
    }
    #endif

    func testAnOffAirChannelCanStepToALiveStreamAndReturnWithoutReusingTheOldTuner() async throws {
        let scheduled = LiveTVChannel(id: "one", name: "News")
        var live = LiveTVChannel(id: "two", name: "Studio")
        live.mode = "live"
        let lineup = [scheduled, live]
        let unavailable = LiveTVFixtures.unavailable(retryAfter: 45, scheduler: LiveTVManualScheduler())
        var events: [String] = []
        var service = LiveTVService.live
        service.supportsLive = { true }
        service.firstPage = nil
        service.channels = { LiveTVChannelList(items: lineup, lineupRevision: "rev") }
        service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: "rev") }
        service.guidePage = { query in
            LiveTVGuidePage(items: [], lineupRevision: "rev", start: query.start, end: query.end,
                            serverTime: .now, timezone: "UTC")
        }
        service.observeEvents = { _ in }
        service.onNowPage = { _ in throw URLError(.unsupportedURL) }
        service.tune = { id in
            events.append("tune " + id)
            return unavailable
        }
        let store = LiveTVStore(service: service)
        let transport = LiveTVStreamService(server: "https://example.org", start: { id, _, _, _ in
            events.append("start " + id)
            return LiveTVStreamSession(id: "s", channelId: id, state: "starting",
                                       heartbeatIntervalSeconds: 15, timeshiftWindowSeconds: 0)
        }, read: { _ in throw CancellationError() }, heartbeat: { _, _ in throw CancellationError() },
        stop: { events.append("stop " + $0) })
        let player = LiveTVStreamPlayer { transport }
        defer { player.stop() }
        await store.loadLineup()
        player.tune(scheduled, store: store)
        try await waitUntil { player.scheduled?.session.canChangeChannel == true && player.phase == .failed }
        let first = try XCTUnwrap(player.scheduled?.session)
        first.channelUp()
        try await waitUntil { events.last == "start two" }
        XCTAssertNil(player.scheduled)
        XCTAssertEqual(player.channel?.id, live.id)
        first.select(scheduled)
        XCTAssertEqual(player.channel?.id, live.id)
        player.tune(scheduled, store: store)
        try await waitUntil { player.scheduled != nil && player.phase == .failed }
        XCTAssertFalse(first === player.scheduled?.session)
        XCTAssertEqual(events, ["tune one", "start two", "stop s", "tune one"])
        await player.stopBeforeSwitch {}
    }

    func testThePlayerBrowsesAndStepsThroughBothChannelModes() async throws {
        let news = LiveTVChannel(id: "one", name: "News", favorite: true)
        var studio = LiveTVChannel(id: "two", name: "Studio")
        studio.mode = "live"
        let lineup = [news, studio]
        var service = LiveTVService.live
        service.supportsLive = { true }
        service.firstPage = nil
        service.channels = { LiveTVChannelList(items: lineup, lineupRevision: "1") }
        service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: "1") }
        service.onNowPage = { query in
            let matches = query.favoritesOnly ? [news] : lineup
            return LiveTVOnNowPage(items: matches.map { LiveTVOnNowItem(channel: $0) },
                                   lineupRevision: "1", serverTime: .now, timezone: "UTC")
        }
        let store = LiveTVStore(service: service)
        await store.loadLineup()
        XCTAssertEqual(store.neighbour(of: news.id, step: 1), studio)
        XCTAssertEqual(store.neighbour(of: studio.id, step: 1), news)
        store.showOnNow()
        try await waitUntil { store.channelBrowserItems(search: "")?.map(\.id) == ["one", "two"] }
        store.setFilter(.favorites)
        try await waitUntil { store.channelBrowserItems(search: "")?.map(\.id) == ["one"] }
        store.clearFilters()
        try await waitUntil { store.channelBrowserItems(search: "")?.map(\.id) == ["one", "two"] }
        store.reset()
    }

    #if os(tvOS)
    /// On Now with the first 40 of 62 channels read.
    private func storeOnTheFirstPage(onGuideRead: @escaping (String?) -> Void = { _ in }) async throws -> LiveTVStore {
        let channels = (1...62).map { LiveTVChannel(id: String($0), name: "Station \($0)") }
        var service = LiveTVService.live
        service.supportsLive = { true }
        service.firstPage = nil
        service.channels = { LiveTVChannelList(items: channels, lineupRevision: "r") }
        service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: "r") }
        service.onNowPage = { query in
            let offset = self.start(of: query.listing, limit: query.limit, in: channels)
            let items = channels.dropFirst(offset).prefix(query.limit).map { LiveTVOnNowItem(channel: $0) }
            return LiveTVOnNowPage(items: items, page: .init(hasMore: offset + items.count < channels.count),
                                   position: .init(offset: offset), lineupRevision: "r", serverTime: .now, timezone: "UTC")
        }
        service.guidePage = { query in
            onGuideRead(query.listing?.around)
            throw CancellationError()
        }
        let store = LiveTVStore(service: service)
        await store.loadLineup()
        store.showOnNow()
        try await waitUntil { store.onNow?.items.count == 40 }
        return store
    }

    // On the phone: LiveTVPlaceTests.
    func testSteppingPastTheFirstPageIncludesTheStationOnOpeningChannels() async throws {
        let store = try await storeOnTheFirstPage()
        store.watchChannel("52")
        store.resumeTVListing(.onNow, at: "52")
        XCTAssertNil(store.channelBrowserItems(search: ""), "Wait for the tuned station before proposing initial focus")
        try await waitUntil { store.channelBrowserItems(search: "")?.contains { $0.id == "52" } == true }
        XCTAssertEqual(store.onNow?.startOffset, 31, "Not every row before it")

        // A new filter starts at its top, also while that channel plays on.
        store.setFilter(.all, group: "News")
        try await waitUntil { store.onNow != nil }
        XCTAssertEqual(store.onNow?.startOffset, 0)
        store.reset()
    }

    /// The player's list keeps a group that holds the channel further down, and
    /// goes back to every channel around it, not to the top.
    func testThePlayersListOpensOnAChannelFarDownAGroupAndWithoutOne() async throws {
        let store = try await storeOnTheFirstPage()
        defer { store.reset() }
        store.setFilter(.all, group: "News")
        store.openPlayerList(at: "52")
        try await waitUntil { store.onNow?.item(for: "52") != nil }
        XCTAssertEqual(store.listing.group, "News")

        store.setKind(.sports)
        try await waitUntil { store.onNow != nil }
        store.openPlayerList(at: "52", filter: .all)
        XCTAssertNil(store.channelBrowserItems(search: ""), "The first page must not show in between")
        try await waitUntil { store.onNow?.item(for: "52") != nil }
        XCTAssertNil(store.listing.group)
        XCTAssertNil(store.listing.kind)
    }

    /// The list opens again in the search it was left in, and forgets it when
    /// the player closes.
    func testThePlayersListKeepsItsSearchUntilThePlayerCloses() async throws {
        let store = try await storeOnTheFirstPage()
        defer { store.reset() }
        let live = LiveTVChannel(id: "52", name: "Channel 52")
        store.stream.tune(live, store: store)
        store.stream.listChoice = LiveTVListChoice(search: "chan")
        store.openPlayerList(at: "52", search: "chan")
        XCTAssertEqual(store.listing.search, LiveTVListing.terms("chan"))
        XCTAssertNil(store.channelBrowserItems(search: ""), "The whole lineup must not show in between")

        store.stream.tune(LiveTVChannel(id: "53", name: "Channel 53"), store: store)
        XCTAssertEqual(store.stream.listChoice?.search, "chan", "Another channel is the same session")
        store.stream.stop()
        XCTAssertNil(store.stream.listChoice)
        store.openPlayerList(at: "52")
        XCTAssertTrue(store.listing.search.isEmpty)
    }

    /// A channel the profile hid is in no list, so none is read again for it.
    func testAHiddenChannelLeavesTheListsAsTheyAre() async throws {
        let store = try await storeOnTheFirstPage()
        defer { store.reset() }
        var hidden = LiveTVChannel(id: "hidden", name: "Hidden", listed: false)
        hidden.mode = "live"
        store.stream.tune(hidden, store: store)
        store.watchChannel(hidden.id)
        store.resumeTVListing(.onNow, at: hidden.id)
        XCTAssertEqual(store.onNowLoad, .loaded, "Channels opened while it is on")
        XCTAssertNotNil(store.channelBrowserItems(search: ""))

        // Left before it had a picture.
        store.stream.stop()
        store.resumeTVListing(.onNow, at: store.returnChannelID)
        XCTAssertEqual(store.returnChannelID, hidden.id)
        XCTAssertEqual(store.onNowLoad, .loaded, "The way back from the player")
        XCTAssertEqual(store.onNow?.startOffset, 0)
        XCTAssertEqual(store.onNow?.items.count, 40)
    }

    /// The profile can show a channel again after it was watched.
    func testAChannelShownAgainIsFoundInTheOtherView() async throws {
        var asked: [String?] = []
        let store = try await storeOnTheFirstPage { asked.append($0) }
        defer { store.reset() }
        var hidden = LiveTVChannel(id: "20", name: "Station 20", listed: false)
        hidden.mode = "live"
        store.stream.tune(hidden, store: store)
        store.stream.stop()
        XCTAssertNotNil(store.onNow?.item(for: "20"), "On Now has it")
        store.resumeTVListing(.fullGuide, at: "20")
        try await waitUntil { !asked.isEmpty }
        XCTAssertEqual(asked.first, "20")

        // Also one that no page read so far holds.
        let later = try await storeOnTheFirstPage()
        defer { later.reset() }
        hidden = LiveTVChannel(id: "52", name: "Station 52", listed: false)
        hidden.mode = "live"
        later.stream.tune(hidden, store: later)
        later.resumeTVListing(.onNow, at: "52")
        try await waitUntil { later.channelBrowserItems(search: "")?.contains { $0.id == "52" } == true }
    }
    #endif

    func testChannelListKeepsProgramDetailsAfterTheFirstLiveGuideWindow() async throws {
        var service = LiveTVService.live
        service.supportsLive = { true }
        let now = Date()
        service.onNowPage = { query in
            let range = query.cursor == nil ? 1...40 : 41...42
            let items = range.map { number in
                let id = String(number)
                let program = LiveTVProgram(id: "p" + id, channelId: id, startAt: now.addingTimeInterval(-60),
                                            endAt: now.addingTimeInterval(900), title: "Program " + id)
                return LiveTVOnNowItem(channel: LiveTVChannel(id: id, name: "Channel " + id),
                                       now: LiveTVOnNowSlot(program: program))
            }
            return LiveTVOnNowPage(items: items, page: .init(hasMore: query.cursor == nil, nextCursor: "rest"),
                                   lineupRevision: "1", serverTime: now, timezone: "UTC")
        }
        let store = LiveTVStore(service: service)
        store.openChannelList()
        defer { store.closeChannelList() }
        try await waitUntil { store.lineupOnNow != nil }
        XCTAssertEqual(store.nowAndNext(for: "42").now?.program?.title, "Program 42")
    }

    func testClearingSearchDoesNotReviveAnEarlierPageOrItsError() async throws {
        for fails in [false, true] {
            var service = LiveTVService.live
            service.supportsLive = { true }
            var pending: CheckedContinuation<Void, Never>?
            var refreshing: CheckedContinuation<Void, Never>?
            var reads = 0
            service.onNowPage = { query in
                reads += 1
                let offset = try XCTUnwrap(query.listing).offset
                if offset > 0 {
                    await withCheckedContinuation { pending = $0 }
                    if fails { throw URLError(.timedOut) }
                } else if reads > 1 {
                    await withCheckedContinuation { refreshing = $0 }
                }
                let items = (offset..<(offset + query.limit)).map {
                    LiveTVOnNowItem(channel: LiveTVChannel(id: String($0), name: "Channel"))
                }
                return LiveTVOnNowPage(items: items, page: .init(hasMore: offset == 0),
                                       lineupRevision: "r", serverTime: .now, timezone: "UTC")
            }
            let store = LiveTVStore(service: service)
            store.showOnNow()
            try await waitUntil { store.onNow?.items.count == 40 }
            store.loadMore(.onNow)
            try await waitUntil { pending != nil }
            store.search("Sports")
            store.search("")
            pending?.resume()
            try await waitUntil { refreshing != nil }
            XCTAssertNil(store.onNow)
            XCTAssertTrue(store.moreFailed.isEmpty)
            refreshing?.resume()
            try await waitUntil { store.onNow?.items.first?.id == "0" }
        }
    }

    func testBrowsingPastFortyKeepsTheLineupThroughRefreshAndRetry() async throws {
        let channels = (1...64).map { LiveTVChannel(id: String($0), name: "Station \($0)") }
        var service = LiveTVService.live
        service.supportsLive = { true }
        var offsets = [Int]()
        var failOnce = true
        service.onNowPage = { query in
            let offset = try XCTUnwrap(query.listing).offset
            offsets.append(offset)
            if offset > 0 && failOnce {
                failOnce = false
                throw URLError(.timedOut)
            }
            let items = channels.dropFirst(offset).prefix(query.limit).map { LiveTVOnNowItem(channel: $0) }
            return LiveTVOnNowPage(items: items, page: .init(hasMore: offset + items.count < channels.count),
                                   lineupRevision: "1", serverTime: .now, timezone: "UTC")
        }
        let store = LiveTVStore(service: service)
        store.showOnNow()
        try await waitUntil { store.onNowLoad == .loaded }
        store.loadMore(.onNow)
        store.loadMore(.onNow)
        try await waitUntil { store.moreFailed.contains(.onNow) }
        XCTAssertEqual(store.onNow?.items.count, 40)
        store.loadMore(.onNow, retry: true)
        try await waitUntil { store.onNow?.items.count == 64 }
        XCTAssertEqual(store.onNow?.hasMoreChannels, false)
        store.showOnNow()
        try await waitUntil { offsets.count == 4 && !store.loadingMore.contains(.onNow) }
        XCTAssertEqual(offsets, [0, 40, 40, 0])
        XCTAssertEqual(store.onNow?.items.map(\.id), channels.map(\.id))
    }

    func testOnNowRebuildsThroughTheRequestedPageAfterARevisionChange() async throws {
        // A program that ends changes what a search finds, not the lineup.
        for lineupChanges in [true, false] {
            var service = LiveTVService.live
            service.supportsLive = { true }
            var revision = "1"
            var offsets: [Int] = []
            service.onNowPage = { query in
                let offset = query.listing?.offset ?? 0
                offsets.append(offset)
                if offset > 0 { revision = "2" }
                let end = min(offset + query.limit, 64)
                let items = (offset..<end).map {
                    LiveTVOnNowItem(channel: LiveTVChannel(id: "\(revision)-\($0)", name: "Station"))
                }
                return LiveTVOnNowPage(items: items, page: .init(hasMore: end < 64),
                                       lineupRevision: lineupChanges ? revision : "1",
                                       searchRevision: lineupChanges ? nil : revision, serverTime: .now, timezone: "UTC")
            }
            let store = LiveTVStore(service: service)
            store.showOnNow()
            try await waitUntil { store.onNow?.items.count == 40 }
            store.loadMore(.onNow)
            try await waitUntil { store.onNow?.items.first?.id == "2-0" && store.loadingMore.isEmpty }
            XCTAssertEqual(offsets, [0, 40, 0])
            XCTAssertEqual(store.onNow?.items.last?.id, "2-63")
            XCTAssertEqual(store.onNow?.hasMoreChannels, false)
            store.reset()
        }
    }

    func testGuideFinishesPagingWhenTheWindowOrLineupChangesDuringTheRead() async throws {
        enum Change: CaseIterable { case window, lineup, search }
        for change in Change.allCases {
            let channels = (1...64).map { LiveTVChannel(id: String($0), name: "Station \($0)") }
            var service = LiveTVService.live
            service.supportsLive = { true }
            var delayed: CheckedContinuation<Void, Never>?
            var shouldHold = true
            var revision = "1"
            service.guidePage = { query in
                let offset = query.cursor.flatMap(Int.init) ?? query.listing?.offset ?? 0
                if shouldHold && offset > 0 {
                    shouldHold = false
                    await withCheckedContinuation { delayed = $0 }
                }
                let rows = channels.dropFirst(offset).prefix(query.limit).map { LiveTVGuideRow(channel: $0, cells: []) }
                let end = offset + rows.count
                var page = LiveTVGuidePage(items: rows, page: .init(hasMore: end < channels.count, nextCursor: String(end)),
                                           lineupRevision: change == .lineup ? revision : "1", start: query.start, end: query.end,
                                           serverTime: .now, timezone: "UTC")
                if change == .search { page.searchRevision = revision }
                return page
            }
            let store = LiveTVStore(service: service)
            store.showGuide()
            try await waitUntil { store.guide?.rows.count == 40 }
            store.loadMore(.fullGuide)
            try await waitUntil { delayed != nil }
            if change == .window { store.shiftWindow(by: LiveTVGuideLoader.shift) } else { revision = "2" }
            delayed?.resume()
            try await waitUntil { store.guideLoad == .loaded && store.guide?.rows.count == 64 && store.loadingMore.isEmpty }
            if change == .search { XCTAssertEqual(store.guide?.searchRevision, "2") }
            if change == .lineup { XCTAssertEqual(store.guide?.lineupRevision, "2") }
            XCTAssertEqual(store.guide?.rows.count, channels.count)
            XCTAssertEqual(store.guide?.hasMoreChannels, false)
            store.reset()
        }
    }

    func testGuideKeepsScrolledRowsAcrossTimeChangesAndDiscardsALatePageWhenSearching() async throws {
        let channels = (1...64).map { LiveTVChannel(id: String($0), name: "Station \($0)") }
        var service = LiveTVService.live
        service.supportsLive = { true }
        var hold = false
        var delayed: CheckedContinuation<Void, Never>?
        service.guidePage = { query in
            let listing = try XCTUnwrap(query.listing)
            let offset = query.cursor.flatMap(Int.init) ?? listing.offset
            if hold && offset > 0 {
                await withCheckedContinuation { delayed = $0 }
            }
            let matches = channels.filter { listing.search.isEmpty || $0.name == listing.search }
            let rows = matches.dropFirst(offset).prefix(query.limit).map { LiveTVGuideRow(channel: $0, cells: []) }
            let end = offset + rows.count
            return LiveTVGuidePage(items: rows, page: .init(hasMore: end < matches.count, nextCursor: String(end)),
                                   lineupRevision: "1", start: query.start, end: query.end, serverTime: .now, timezone: "UTC")
        }
        let store = LiveTVStore(service: service)
        store.showGuide()
        try await waitUntil { store.guide?.rows.count == 40 }
        store.loadMore(.fullGuide)
        try await waitUntil { store.guide?.rows.count == 64 }
        let initial = store.guide?.start
        store.shiftWindow(by: LiveTVGuideLoader.shift)
        try await waitUntil { store.guide?.start != initial && store.guideLoad == .loaded }
        XCTAssertEqual(store.guide?.rows.map(\.id), channels.map(\.id))
        store.setFilter(.favorites)
        try await waitUntil { store.guide?.rows.count == 40 }
        hold = true
        store.loadMore(.fullGuide)
        try await waitUntil { delayed != nil }
        store.search("Station 54")
        delayed?.resume()
        try await waitUntil { store.guideLoad == .loaded }
        XCTAssertEqual(store.guide?.rows.map(\.id), ["54"])
        XCTAssertTrue(store.loadingMore.isEmpty)
    }

    func testPausedStreamKeepsOtherPlayersFromReleasingAudioUntilClosed() async {
        let other = AetherAudioSessionOwnership.Claim()
        let stream = LiveTVStreamPlayer { throw CancellationError() }
        var channel = LiveTVChannel(id: "live", name: "Cinema")
        channel.mode = "live"
        XCTAssertTrue(AetherAudioSessionOwnership.canReleaseSharedSession(excluding: other))
        stream.tune(channel)
        stream.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        stream.player.pause()
        XCTAssertFalse(AetherAudioSessionOwnership.canReleaseSharedSession(excluding: other))
        await stream.stopBeforeSwitch {}
        XCTAssertTrue(AetherAudioSessionOwnership.canReleaseSharedSession(excluding: other))
    }

    private let clock = LiveTVManualScheduler()

    /// Takes every connection and never answers, so that a picture neither
    /// comes nor fails while a test runs.
    private static let silentServer: String = {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(listener, $0, size)
                _ = listen(listener, 16)
                _ = getsockname(listener, $0, &size)
            }
        }
        Thread.detachNewThread {
            while true {
                let connection = accept(listener, nil, nil)
                guard connection >= 0 else { return }
                Thread.detachNewThread {
                    var byte: UInt8 = 0
                    while recv(connection, &byte, 1, 0) > 0 {}
                    close(connection)
                }
            }
        }
        return "https://127.0.0.1:\(UInt16(bigEndian: address.sin_port))"
    }()

    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    private func pass(_ seconds: Int) async {
        for _ in 0..<seconds {
            clock.advance(by: 1)
            await settle()
        }
    }

    /// The answer to a read takes real time, whatever the clock here says.
    private func waitUntilReopened(_ stream: LiveTVStreamPlayer, after item: AVPlayerItem?) async throws {
        await pass(2)
        try await waitUntil { stream.lastItem !== item }
    }

    /// Does what it is told at once. AVPlayer now and then goes back to an
    /// earlier Play for a moment.
    private final class ObedientPlayer: AVPlayer {
        private var told: Float = 0
        var echo: Float?
        var hasPicture = false
        override var rate: Float {
            get { echo ?? told }
            set { told = newValue }
        }
        override var timeControlStatus: TimeControlStatus {
            rate == 0 ? .paused : hasPicture ? .playing : .waitingToPlayAtSpecifiedRate
        }
        override func play() { told = 1 }
        override func pause() { told = 0 }
    }

    /// A live channel that has its address. It gets no picture by itself.
    private func openedPlayer(
        speedTests: BandwidthProbeScheduler? = nil, window: Int = 300, beats: @escaping (LiveTVHeartbeat) -> Void = { _ in },
        starts: @escaping () -> Void
    ) async throws -> LiveTVStreamPlayer {
        let session = LiveTVStreamSession(id: "s", channelId: "live", state: "ready", heartbeatIntervalSeconds: 15,
                                          timeshiftWindowSeconds: window, masterUrl: "/api/v2/tv/live/s/s/master.m3u8")
        let service = LiveTVStreamService(server: Self.silentServer, start: { @MainActor _, _, _, _ in
            starts()
            return session
        }, read: { _ in session }, heartbeat: { @MainActor _, beat in
            beats(beat)
            return session
        }, stop: { _ in }, reportsStalls: { true })
        let stream = LiveTVStreamPlayer(scheduler: clock, player: ObedientPlayer(), speedTests: speedTests) { service }
        var channel = LiveTVChannel(id: "live", name: "Cinema")
        channel.mode = "live"
        stream.tune(channel)
        try await waitUntil { stream.lastItem != nil }
        return stream
    }

    private final class DirectPictureStub: LiveTVDirectPicture {
        var onChange: () -> Void = {}
        var hasPicture = false
        var motion = LiveTVMotion.waiting
        var wasNotReached = false
        var isPlaying: Bool { motion == .moving }
        var timeline: (position: Double, seekable: ClosedRange<Double>)?
        var hasCaptions = false
        var showsCaptions = false
        private(set) var log: [String] = []
        private(set) var switched: [Bool] = []
        func open(_ url: URL, window: Int, plays: Bool, switchesScreen: Bool) {
            log.append("open \(url.lastPathComponent) \(window) \(plays)")
            switched.append(switchesScreen)
            motion = .waiting
        }
        func close() { log.append("close") }
        func play() { log.append("play") }
        func pause() { log.append("pause") }
        var holdsSeeks = false
        var held: [CheckedContinuation<Void, Never>] = []
        func seek(to seconds: Double) async {
            log.append("seek \(Int(seconds))")
            if holdsSeeks { await withCheckedContinuation { held.append($0) } }
        }
        func report(_ next: LiveTVMotion) { motion = next; onChange() }
    }

    func testTheDirectFormNamesItsOwnHDR() {
        let forms = LiveTVForms(hevc: LiveTVHEVC(maxWidth: 3840, maxHeight: 2160, dynamicRanges: ["hdr10"]),
                                direct: LiveTVDirect(videoCodecs: ["hevc"], dynamicRanges: ["hdr10", "hlg"]))
        let direct = forms.capabilities["direct"] as? [String: Any]
        XCTAssertEqual(direct?["dynamic_ranges"] as? [String], ["hdr10", "hlg"])
        XCTAssertEqual(forms.capabilities["dynamic_ranges"] as? [String], ["hdr10"])
    }

    #if os(iOS)
    /// Screen Mirroring sends any picture; only an AirPlay receiver needs a playlist.
    func testAMirroredScreenKeepsTheDirectStream() {
        XCTAssertTrue(LiveTVAirPlay.isOn(ports: [.airPlay], isMirrored: false))
        XCTAssertFalse(LiveTVAirPlay.isOn(ports: [.airPlay], isMirrored: true))
        XCTAssertFalse(LiveTVAirPlay.isOn(ports: [.builtInSpeaker], isMirrored: false))
    }
    #endif

    #if os(tvOS)
    /// The TV is asked for the channel's range, and gets its own mode back.
    func testTheScreenMatchesTheChannelsRange() async throws {
        let tv = try StandInTV()
        defer { tv.remove() }
        let picture = DirectPictureStub()
        let stream = try await directPlayer(picture, window: 0, range: "hlg")
        XCTAssertEqual(picture.switched, [true])
        try await waitUntil { tv.requests == [true] }
        stream.stop()
        XCTAssertEqual(tv.requests, [true, false])
    }

    /// The card that says why a channel stopped can stay for hours.
    func testAChannelThatStoppedGivesTheScreenBack() async throws {
        let tv = try StandInTV()
        defer { tv.remove() }
        let stream = try await directPlayer(DirectPictureStub(), window: 0, range: "hlg")
        defer { stream.reset() }
        try await waitUntil { tv.requests == [true] }
        stream.ended(id: "own", reason: "stopped_by_admin")
        XCTAssertEqual(stream.phase, .failed)
        XCTAssertEqual(tv.requests, [true, false])
    }

    func testTheScreenIsLeftAloneWithBothSwitchesOff() async throws {
        let settings = PlayerSettings.shared
        let rate = settings.channelMatchFrameRate, range = settings.channelMatchDynamicRange
        defer {
            settings.channelMatchFrameRate = rate
            settings.channelMatchDynamicRange = range
        }
        settings.channelMatchFrameRate = false
        settings.channelMatchDynamicRange = false
        let tv = try StandInTV()
        defer { tv.remove() }
        let picture = DirectPictureStub()
        let stream = try await directPlayer(picture, window: 0, range: "hdr10")
        XCTAssertEqual(picture.switched, [false])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(tv.requests, [])
        stream.stop()
    }
    #endif

    func testTheScreenRateIsOfThePicturesShown() {
        func rate(_ frames: Double?, interlaced: Bool = false, smooth: Bool = true) -> Double? {
            LiveTVStreamSession.Playback.Source(frameRate: frames, interlaced: interlaced).screenRate(smooth: smooth)
        }
        XCTAssertEqual(rate(50), 50)
        XCTAssertEqual(rate(59.94), 59.94)
        XCTAssertEqual(rate(25), 50)
        XCTAssertEqual(rate(29.97, interlaced: true), 59.94)
        XCTAssertEqual(rate(25, interlaced: true, smooth: false), 50)
        XCTAssertEqual(rate(23.976), 23.976)
        XCTAssertNil(rate(nil))
        XCTAssertNil(rate(0))
    }

    private func directPlayer(_ picture: any LiveTVDirectPicture, window: Int, laterWindow: Int? = nil, range: String? = nil) async throws -> LiveTVStreamPlayer {
        func session(_ id: String, direct: Bool, later: Bool = false) -> LiveTVStreamSession {
            LiveTVStreamSession(
                id: id, channelId: "live", state: "ready", heartbeatIntervalSeconds: 15,
                timeshiftWindowSeconds: later ? laterWindow ?? window : window,
                masterUrl: direct ? "" : "/api/v2/tv/live/s/\(id)/master.m3u8", delivery: direct ? "direct" : "hls",
                streamUrl: direct ? "/api/v2/tv/live/s/\(id)/stream.ts" : nil,
                playback: .init(source: .init(dynamicRange: range, frameRate: 50)))
        }
        let service = LiveTVStreamService(server: Self.silentServer, start: { _, _, _, forms in
            session(forms.direct == nil ? "hls" : "own", direct: forms.direct != nil)
        }, read: { session($0, direct: $0 == "own") }, heartbeat: { id, _ in session(id, direct: id == "own", later: true) },
           stop: { _ in }, forms: { _ in LiveTVForms(direct: LiveTVDirect(videoCodecs: ["h264"])) })
        let stream = LiveTVStreamPlayer(scheduler: clock, player: ObedientPlayer(), connect: { service }, makeDirect: { picture })
        var channel = LiveTVChannel(id: "live", name: "Cinema")
        channel.mode = "live"
        stream.tune(channel)
        try await waitUntil { stream.isOpen }
        return stream
    }

    func testTheChannelsOwnStreamKeepsItsRewindInThePlayer() async throws {
        let picture = DirectPictureStub()
        let stream = try await directPlayer(picture, window: 300)
        defer { stream.reset() }
        XCTAssertEqual(picture.log, ["open stream.ts 300 true"])
        XCTAssertNil(stream.lastItem)
        XCTAssertEqual(stream.phase, .tuning)
        picture.timeline = (100, 0...108)
        picture.hasCaptions = true
        picture.report(.moving)
        XCTAssertEqual(stream.phase, .playing)
        XCTAssertTrue(stream.hasCaptions)
        XCTAssertEqual(stream.rewind?.live, 100, "The buffer ahead is not what live means")
        stream.toggleDirectCaptions()
        XCTAssertTrue(picture.showsCaptions && stream.showsDirectCaptions)
        stream.skip(by: -30)
        try await waitUntil { picture.log.last == "seek 70" }
        stream.setPaused(true)
        picture.report(.paused)
        stream.setPaused(false)
        XCTAssertEqual(picture.log.suffix(2), ["pause", "play"])
        stream.reset()
        XCTAssertEqual(picture.log.last, "close")
        XCTAssertNil(stream.direct)
    }

    /// Nothing the device keeps is dropped before the window is full, so the first
    /// picture can be reached until then.
    func testTheChannelsOwnStreamRewindsToItsFirstPicture() async throws {
        let picture = DirectPictureStub()
        let stream = try await directPlayer(picture, window: 300)
        defer { stream.reset() }
        picture.timeline = (100, 2...108)
        picture.report(.moving)
        stream.skip(by: -1000)
        try await waitUntil { picture.log.last == "seek 2" }
        XCTAssertEqual(LiveTVRewind.room(kept: 295, of: 300), 5)
        XCTAssertEqual(LiveTVRewind.room(kept: 301, of: 300), LiveTVRewind.margin)
    }

    func testAShortWindowCanBeRewound() async throws {
        let picture = DirectPictureStub()
        let stream = try await directPlayer(picture, window: 20)
        defer { stream.reset() }
        picture.timeline = (100, 88...108)
        picture.report(.moving)
        XCTAssertEqual(stream.rewind?.earliest, 94)
        XCTAssertEqual(LiveTVRewind.room(kept: 4, of: 10), 0)
    }

    func testARewindTheServerTakesAwayIsGoneInAPauseToo() async throws {
        let picture = DirectPictureStub()
        let stream = try await directPlayer(picture, window: 300, laterWindow: 0)
        defer { stream.reset() }
        picture.timeline = (100, 0...108)
        picture.report(.moving)
        XCTAssertNotNil(stream.rewind)
        stream.setPaused(true)
        picture.report(.paused)
        try await waitUntil {
            self.clock.advance(by: 1)
            return stream.rewind == nil
        }
        XCTAssertFalse(stream.canSeek)
        clock.advance(by: 360)
        stream.setPaused(false)
        XCTAssertNil(stream.notice, "It goes on at live, not at the earliest point")
        XCTAssertEqual(picture.log.last, "open stream.ts 0 true")
    }

    /// Space can run out before the window is full.
    func testWhatWasDroppedForSpaceIsNotOffered() async throws {
        let picture = DirectPictureStub()
        let stream = try await directPlayer(picture, window: 1800)
        defer { stream.reset() }
        picture.timeline = (100, 0...108)
        picture.report(.moving)
        XCTAssertEqual(stream.rewind?.earliest, 0)
        stream.setPaused(true)
        picture.report(.paused)
        clock.advance(by: 600)
        picture.timeline = (100, 300...708)
        stream.setPaused(false)
        XCTAssertEqual(stream.notice?.title, .tvLivePausedPastWindow)
        try await waitUntil { picture.log.last == "seek 310" }
    }

    func testAWindowTheServerShortensCountsAtOnce() async throws {
        let picture = DirectPictureStub()
        let stream = try await directPlayer(picture, window: 1800, laterWindow: 300)
        defer { stream.reset() }
        picture.timeline = (1000, 0...1008)
        picture.report(.moving)
        XCTAssertEqual(stream.rewind?.earliest, 0)
        clock.advance(by: 15)
        try await waitUntil {
            picture.report(.moving)
            self.clock.advance(by: 1)
            return stream.rewind?.length == 300
        }
        let rewind = try XCTUnwrap(stream.rewind)
        XCTAssertEqual(rewind.earliest, rewind.live - 290)
    }

    /// Play can come before the player says what can be rewound.
    func testAnEarlyPauseKeepsTheRewind() async throws {
        let picture = DirectPictureStub()
        let stream = try await directPlayer(picture, window: 300)
        defer { stream.reset() }
        picture.report(.moving)
        stream.setPaused(true)
        picture.report(.paused)
        stream.setPaused(false)
        XCTAssertEqual(picture.log, ["open stream.ts 300 true", "pause", "play"])
    }

    /// Opened again after a failure, the engine tells of that failure for a moment.
    func testAStreamOpenedAgainDoesNotStartWithTheOldFailure() async throws {
        let picture = try LiveTVEnginePicture()
        defer { picture.close() }
        let nobody = try XCTUnwrap(URL(string: "http://127.0.0.1:1/stream.ts"))
        picture.open(nobody, window: 0, plays: true, switchesScreen: false)
        for _ in 0..<300 where picture.motion != .failed { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(picture.motion, .failed)
        XCTAssertEqual(picture.engine.state == .loading, false)
        picture.open(nobody, window: 0, plays: true, switchesScreen: false)
        XCTAssertEqual(picture.motion, .waiting)
    }

    #if os(iOS)
    /// The full player closes as the window lifts off. A channel that goes on in
    /// a playlist then loses the window.
    func testAChannelThatLosesItsWindowToAPlaylistGetsItsPlayerBack() async throws {
        let stream = try await directPlayer(LiveTVEnginePicture(), window: 0)
        defer { stream.reset() }
        let window = PictureInPictureCoordinator.shared
        XCTAssertNotNil(stream.direct)
        window.isStartingFromControl = true
        window.handleWillStart()
        window.windowDidLiftOff()
        XCTAssertTrue(window.isLeavingPlayer && window.ownsEngagedSession(stream))
        stream.expanded = false
        stream.live.leaveOutDirect()
        try await waitUntil { stream.direct == nil && stream.isOpen }
        XCTAssertTrue(stream.expanded)
        XCTAssertFalse(window.isEngaged)
    }
    #endif

    func testAnOvertakenGoToLiveChangesNothing() async throws {
        let picture = DirectPictureStub()
        let stream = try await directPlayer(picture, window: 300)
        defer { stream.reset() }
        picture.timeline = (100, 0...108)
        picture.report(.moving)
        picture.holdsSeeks = true
        stream.goLive()
        stream.skip(by: -4)
        try await waitUntil { picture.held.count == 2 }
        picture.timeline = (96, 0...108)
        picture.held.removeFirst().resume()
        try await Task.sleep(for: .milliseconds(50))
        picture.report(.waiting)
        picture.report(.moving)
        XCTAssertEqual(stream.rewind?.live, 100)
        picture.held.removeFirst().resume()
    }

    func testOnlyAMissingAnswerIsNotReached() {
        XCTAssertTrue(LiveTVStreamPlayer.isUnreached(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)))
        XCTAssertFalse(LiveTVStreamPlayer.isUnreached(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotDecodeContentData)))
        XCTAssertFalse(LiveTVStreamPlayer.isUnreached(NSError(domain: "CoreMediaErrorDomain", code: -12927)))
    }

    func testAPauseWithoutRewindGoesOnWhereTheChannelIs() async throws {
        let picture = DirectPictureStub()
        let stream = try await directPlayer(picture, window: 0)
        defer { stream.reset() }
        picture.report(.moving)
        stream.setPaused(true)
        picture.report(.paused)
        stream.setPaused(false)
        XCTAssertEqual(picture.log.suffix(2), ["pause", "open stream.ts 0 true"])
    }

    func testAStreamThePlayerCannotShowGoesOnInAPlaylist() async throws {
        let picture = DirectPictureStub()
        let stream = try await directPlayer(picture, window: 300)
        defer { stream.reset() }
        picture.report(.failed)
        try await waitUntil { stream.lastItem != nil }
        XCTAssertNil(stream.direct)
        XCTAssertEqual(picture.log.last, "close")
    }

    /// The viewer pauses, goes back to the oldest picture and stays paused.
    func testAPlaceChosenWhilePausedCanLeaveTheWindowToo() async throws {
        let stream = try await openedPlayer {}
        defer { stream.reset() }
        let player = try XCTUnwrap(stream.player as? ObedientPlayer)
        let began = clock.now
        stream.timeline = { [clock] _ in
            let live = 1000 + clock.now.timeIntervalSince(began)
            return (live, (live - 300)...live)
        }
        player.hasPicture = true
        await pass(5)
        stream.setPaused(true)
        stream.seek(to: 0)
        XCTAssertGreaterThan(try XCTUnwrap(stream.rewind).behind, 280)
        await pass(30)
        stream.setPaused(false)
        XCTAssertNotNil(stream.notice, "The channel no longer has it")
    }

    #if os(tvOS)
    func testTheRemotePicksAMomentToRewindTo() {
        let rewind = LiveTVRewind(start: 0, live: 600, position: 600, length: 1800)
        var scrub = LiveTVScrub(at: rewind.position)
        XCTAssertEqual(scrub.destination(in: rewind), .infinity)
        scrub.move(by: -30, in: rewind)
        XCTAssertEqual(scrub.destination(in: rewind), 570)
        scrub.move(by: -10_000, in: rewind)
        XCTAssertEqual(scrub.target, rewind.earliest)
        scrub.move(by: 10_000, in: rewind)
        XCTAssertEqual(scrub.destination(in: rewind), .infinity, "The end of the bar is live")

        scrub.run(-1)
        XCTAssertTrue(scrub.waitsForSelect)
        scrub.changeSpeed(by: -1)
        XCTAssertLessThan(scrub.speed, -1)
        for _ in 0..<20 { scrub.changeSpeed(by: 1) }
        XCTAssertEqual(scrub.speed, PlayerViewModel.seekRates.last)
    }

    /// The player can still tell its old place while the first seek lands.
    func testAQuickSecondClickCountsFromWhereTheFirstWent() async throws {
        let stream = try await openedPlayer {}
        defer { stream.reset() }
        let player = try XCTUnwrap(stream.player as? ObedientPlayer)
        stream.timeline = { _ in (1000, 100...1000) }
        player.hasPicture = true
        await pass(5)
        let back = Double(SeekIntervalPreferences.shared.pair(for: .videoPlayer).backward)
        let start = try XCTUnwrap(stream.rewind).position
        let scrubber = LiveTVScrubber(stream: stream)
        let now = ContinuousClock.now

        scrubber.click(.left, at: now)
        await pass(1)
        XCTAssertEqual(try XCTUnwrap(stream.rewind).position, start, accuracy: 0.5, "Read again before the seek landed")
        scrubber.click(.left, at: now.advanced(by: .milliseconds(100)))
        XCTAssertEqual(try XCTUnwrap(scrubber.scrub).target, start - 2 * back, accuracy: 0.5)
    }

    func testQuickClicksMakeOneSeekAfterTheFirst() async throws {
        let stream = try await openedPlayer {}
        defer { stream.reset() }
        let player = try XCTUnwrap(stream.player as? ObedientPlayer)
        stream.timeline = { _ in (1000, 100...1000) }
        player.hasPicture = true
        await pass(5)
        let back = Double(SeekIntervalPreferences.shared.pair(for: .videoPlayer).backward)
        let start = try XCTUnwrap(stream.rewind).position
        let scrubber = LiveTVScrubber(stream: stream)
        let now = ContinuousClock.now

        scrubber.click(.left, at: now)
        XCTAssertNil(scrubber.scrub, "The first goes at once")
        XCTAssertEqual(try XCTUnwrap(stream.rewind).position, start - back, accuracy: 0.5)

        scrubber.click(.left, at: now.advanced(by: .milliseconds(100)))
        scrubber.click(.left, at: now.advanced(by: .milliseconds(200)))
        XCTAssertEqual(try XCTUnwrap(scrubber.scrub).target, start - 3 * back, accuracy: 0.5)
        XCTAssertFalse(scrubber.waitsForSelect)
        XCTAssertEqual(try XCTUnwrap(stream.rewind).position, start - back, accuracy: 0.5, "Not yet")
        // The controls open before the wait is over.
        scrubber.settle()
        XCTAssertNil(scrubber.scrub)
        XCTAssertEqual(try XCTUnwrap(stream.rewind).position, start - 3 * back, accuracy: 0.5)

        scrubber.click(.left, at: now.advanced(by: .seconds(2)))
        XCTAssertNil(scrubber.scrub, "A later one goes at once again")
    }
    #endif

    /// A test would take the bandwidth the picture needs.
    func testSpeedTestsWaitForALiveChannelAndAreCutShortByOne() async throws {
        let time = ManualBufferingQualityClock()
        let server = FakeProbeServer()
        server.hangs = true
        let tests = BandwidthProbeScheduler(server: server, clock: time)
        tests.planSummariesSent = {}
        func wait(_ seconds: TimeInterval) async {
            time.advance(to: time.nowMs + Int(seconds * 1000))
            await settle()
        }
        /// Silo comes back to the front, where a look for a due test follows.
        func comeBack() async {
            tests.setForeground(false)
            tests.setForeground(true)
            await wait(BandwidthProbeScheduler.startDelay)
        }
        tests.networkChanged(BandwidthProbeNetwork(
            isConnected: true, transport: "wifi", usesCellular: false, isMetered: false, key: "home"
        ))
        tests.setActiveServer("server")
        await comeBack()
        XCTAssertTrue(tests.isProbing)

        let stream = try await openedPlayer(speedTests: tests) {}
        defer { stream.reset() }
        try await waitUntil { !tests.isProbing }
        // Long after the start, so that only the channel itself holds them off.
        await wait(BandwidthProbeScheduler.playbackQuietPeriod)
        XCTAssertEqual(stream.phase, .tuning)
        await comeBack()
        XCTAssertEqual(server.modes.count, 1, "It opens")

        let player = try XCTUnwrap(stream.player as? ObedientPlayer)
        player.hasPicture = true
        await pass(2)
        XCTAssertEqual(stream.phase, .playing)
        await comeBack()
        XCTAssertEqual(server.modes.count, 1, "It plays")

        stream.setPaused(true)
        await settle()
        await comeBack()
        XCTAssertEqual(server.modes.count, 2, "A paused channel is like a paused film")
        XCTAssertTrue(tests.isProbing)
        stream.setPaused(false)
        try await waitUntil { !tests.isProbing }

        stream.stop()
        await settle()
        await comeBack()
        XCTAssertEqual(server.modes.count, 3, "Nothing plays any more")

        var next = LiveTVChannel(id: "next", name: "News")
        next.mode = "live"
        stream.tune(next)
        stream.stop()
        await settle()
        await comeBack()
        XCTAssertEqual(server.modes.count, 3, "What the viewer picks next is about to start")
        await wait(BandwidthProbeScheduler.playbackQuietPeriod)
        XCTAssertEqual(server.modes.count, 4, "By itself, once nothing was picked")
        tests.setForeground(false)
    }

    // The channel keeps 300 seconds, and the server closes a paused stream after that.
    func testPlaySaysWhyAPausedChannelComesBackAtLive() async throws {
        for (paused, reason, notice) in [
            (301, "expired", LocalizedStringResource.tvLivePausedTooLong),
            (60, "expired", .tvLiveRestarted),
            (301, "upstream_lost", .tvLiveRestarted),
        ] {
            let stream = try await openedPlayer {}
            stream.setPaused(true)
            await pass(paused)
            stream.ended(id: "s", reason: reason)
            stream.setPaused(false)
            XCTAssertEqual(stream.notice?.title, notice, "\(paused) \(reason)")
            stream.reset()
        }
    }

    // A phone that slept has not heard yet that its session ended. The server
    // can also restart the stream of a session that goes on.
    func testAStreamFoundGoneOnlyAfterPlaySaysWhyItIsAtLive() async throws {
        // Up to a minute of buffer plays on first. Much later it is another loss.
        for (paused, played, notice) in [
            (301, 0, LocalizedStringResource.tvLivePausedTooLong), (301, 90, .tvLivePausedTooLong),
            (60, 0, .tvLiveRestarted), (60, 90, .tvLiveRestarted), (60, 180, nil), (0, 0, nil),
        ] {
            let stream = try await openedPlayer {}
            let player = try XCTUnwrap(stream.player as? ObedientPlayer)
            if paused > 0 {
                stream.setPaused(true)
                await pass(paused)
                stream.setPaused(false)
            }
            player.hasPicture = true
            await pass(played)
            player.hasPicture = false
            let item = stream.lastItem
            stream.playbackFailed(item)
            try await waitUntilReopened(stream, after: item)
            XCTAssertEqual(stream.notice?.title, notice, "\(paused), \(played)")
            stream.reset()
        }
    }

    // MARK: Stalls

    func testAStallIsLeftToThePlayerAndCountedOnceWithItsLength() async throws {
        var beats: [LiveTVHeartbeat] = []
        let stream = try await openedPlayer(beats: { beats.append($0) }) {}
        defer { stream.reset() }
        let player = try XCTUnwrap(stream.player as? ObedientPlayer)
        player.hasPicture = true
        await pass(12)
        for stall in 1...2 {
            player.hasPicture = false
            for _ in 0..<6 {
                await pass(1)
                XCTAssertEqual(player.rate, 1, "The player goes on by itself")
                XCTAssertFalse(stream.paused)
            }
            // The heartbeat of the fifteenth second fell into it.
            if stall == 1 { XCTAssertEqual(beats.last, LiveTVHeartbeat(isPaused: false, stallCount: 1, stalledMs: 2000)) }
            player.hasPicture = true
            await pass(20)
            XCTAssertEqual(beats.last, LiveTVHeartbeat(isPaused: false, stallCount: stall, stalledMs: stall * 6000))
        }
    }

    func testAStallThatNeedsTheChannelReopenedIsStillOne() async throws {
        var beats: [LiveTVHeartbeat] = []
        let stream = try await openedPlayer(beats: { beats.append($0) }) {}
        defer { stream.reset() }
        let player = try XCTUnwrap(stream.player as? ObedientPlayer)
        player.hasPicture = true
        await pass(3)
        let item = stream.lastItem
        player.hasPicture = false
        await pass(4)
        XCTAssertEqual(stream.phase, .reconnecting)
        for _ in 0..<20 where stream.lastItem === item {
            await pass(1)
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(stream.lastItem === item)
        XCTAssertEqual(player.rate, 1)
        await pass(2)
        player.hasPicture = true
        await pass(20)
        XCTAssertEqual(beats.last?.stallCount, 1)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(beats.last?.stalledMs), 10_000)
    }

    func testTheStartAndWhatTheViewerDoesAreNoStalls() async throws {
        var beats: [LiveTVHeartbeat] = []
        let stream = try await openedPlayer(beats: { beats.append($0) }) {}
        defer { stream.reset() }
        let player = try XCTUnwrap(stream.player as? ObedientPlayer)
        stream.timeline = { _ in (100, 0...100) }
        await pass(5)
        player.hasPicture = true
        await pass(5)
        for seeks in [true, false] {
            if seeks {
                stream.skip(by: -30)
            } else {
                stream.setPaused(true)
                await pass(10)
                stream.setPaused(false)
            }
            // The player still says for a moment that it plays.
            await pass(1)
            player.hasPicture = false
            await pass(4)
            player.hasPicture = true
            await pass(16)
            XCTAssertEqual(beats.last, LiveTVHeartbeat(isPaused: false, stallCount: 0, stalledMs: 0), "seeks: \(seeks)")
        }

        // The next one is, until the viewer pauses.
        player.hasPicture = false
        await pass(3)
        stream.setPaused(true)
        await settle()
        let paused = LiveTVHeartbeat(isPaused: true, stallCount: 1, stalledMs: 2000)
        XCTAssertEqual(beats.last, paused)
        await pass(30)
        XCTAssertEqual(beats.last, paused)
    }

    // The channel went on while the picture stood still.
    func testTheWayBackToLiveIsOfferedAfterALongStall() async throws {
        for (seconds, offered) in [(3, false), (7, true)] {
            let stream = try await openedPlayer {}
            defer { stream.reset() }
            let player = try XCTUnwrap(stream.player as? ObedientPlayer)
            let began = clock.now
            var stood = 0
            stream.timeline = { [clock] _ in
                let live = 100 + clock.now.timeIntervalSince(began)
                return (live - Double(stood), 0...live)
            }
            player.hasPicture = true
            await pass(5)
            XCTAssertFalse(stream.behindLive)
            player.hasPicture = false
            for _ in 0..<seconds {
                stood += 1
                await pass(1)
            }
            player.hasPicture = true
            await pass(1)
            XCTAssertEqual(stream.behindLive, offered, "\(seconds)")
            // The stub does not say that it stopped, so a look finds out.
            let behind = try XCTUnwrap(stream.rewind).behind
            XCTAssertEqual(behind, Double(seconds - 1), accuracy: 0.01)
            await pass(30)
            XCTAssertEqual(try XCTUnwrap(stream.rewind).behind, behind, accuracy: 0.01, "Nothing catches up by itself")
            stream.goLive()
            XCTAssertFalse(stream.behindLive)
            XCTAssertEqual(player.rate, 1)
        }
    }

    // No view is on screen here, as when a cover or another scene is rebuilt.
    func testAChannelWhoseStreamEndsOrFailsIsBroughtBackWithoutAView() async throws {
        for name in [AVPlayerItem.failedToPlayToEndTimeNotification, AVPlayerItem.didPlayToEndTimeNotification] {
            let stream = try await openedPlayer {}
            let item = try XCTUnwrap(stream.lastItem)
            NotificationCenter.default.post(name: name, object: AVPlayerItem(asset: AVMutableComposition()))
            await settle()
            XCTAssertEqual(stream.phase, .tuning, "Another player's")
            NotificationCenter.default.post(name: name, object: item)
            await settle()
            XCTAssertEqual(stream.phase, .reconnecting)
            try await waitUntilReopened(stream, after: item)
            stream.reset()
        }
    }

    #if os(iOS)
    /// What iOS says when headphones are unplugged or out of reach.
    private func takeHeadphonesOff() async {
        NotificationCenter.default.post(
            name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue]
        )
        await settle()
    }

    func testOnlyTheCallThatPausedAChannelResumesIt() async throws {
        let stream = try await openedPlayer {}
        defer { stream.reset() }
        stream.interruptionBegan(lostHeadphones: false)
        XCTAssertTrue(stream.paused)
        stream.interruptionEnded(mayResume: true)
        XCTAssertFalse(stream.paused)

        // Not one that comes while the channel is paused already.
        stream.interruptionBegan(lostHeadphones: false)
        stream.interruptionEnded(mayResume: false)
        XCTAssertTrue(stream.paused)
        stream.interruptionBegan(lostHeadphones: false)
        stream.interruptionEnded(mayResume: true)
        XCTAssertTrue(stream.paused)
        stream.togglePause()
        XCTAssertFalse(stream.paused, "The viewer can always resume it")
    }

    func testHeadphonesTakenOffWhileAChannelOpensLeaveItPaused() async throws {
        var answer: CheckedContinuation<Void, Never>?
        let session = LiveTVStreamSession(id: "s", channelId: "live", state: "ready", heartbeatIntervalSeconds: 15,
                                          timeshiftWindowSeconds: 300, masterUrl: "/api/v2/tv/live/s/s/master.m3u8")
        let service = LiveTVStreamService(server: Self.silentServer, start: { @MainActor _, _, _, _ in
            await withCheckedContinuation { answer = $0 }
            return session
        }, read: { _ in session }, heartbeat: { _, _ in session }, stop: { _ in })
        let stream = LiveTVStreamPlayer(scheduler: clock, player: ObedientPlayer()) { service }
        defer { stream.reset() }
        var channel = LiveTVChannel(id: "live", name: "Cinema")
        channel.mode = "live"
        for headset in [false, true] {
            answer = nil
            stream.tune(channel)
            try await waitUntil { answer != nil }
            if headset { stream.setPaused(true) } else { await takeHeadphonesOff() }
            answer?.resume()
            try await waitUntil { stream.lastItem != nil }
            XCTAssertTrue(stream.paused)
            XCTAssertEqual(stream.player.rate, 0)
            stream.togglePause()
            XCTAssertFalse(stream.paused)
            XCTAssertEqual(stream.player.rate, 1)
            stream.stop()
        }
    }

    func testOnlyALastingPlayInTheSmallWindowEndsAPause() async throws {
        let stream = try await openedPlayer {}
        defer { stream.reset() }
        let player = try XCTUnwrap(stream.player as? ObedientPlayer)
        stream.setPaused(true)
        player.echo = 1
        await pass(1)
        XCTAssertTrue(stream.paused, "The Play before the pause")
        player.echo = nil
        await pass(5)
        XCTAssertTrue(stream.paused)
        player.play()
        await pass(1)
        XCTAssertFalse(stream.paused)
    }

    // The stream has failed, so iOS has nothing to pause when the headphones go.
    func testAChannelBeingBroughtBackStaysQuietWithoutHeadphones() async throws {
        for way in ["headphones", "headset button", "ear", "missed notice"] {
            let stream = try await openedPlayer {}
            stream.isOnSpeaker = { false }
            stream.setPaused(true)
            stream.setPaused(false)
            let first = stream.lastItem
            stream.playbackFailed(first)
            try await waitUntilReopened(stream, after: first)
            stream.playbackFailed(stream.lastItem)
            XCTAssertEqual(stream.phase, .reconnecting)
            let item = stream.lastItem
            stream.isOnSpeaker = { true }
            switch way {
            case "headphones": await takeHeadphonesOff()
            case "headset button": stream.setPaused(true)
            case "ear": stream.interruptionBegan(lostHeadphones: true)
            default: break
            }
            await pass(60)
            XCTAssertEqual(stream.player.rate, 0, way)
            XCTAssertFalse(stream.isPlaying, way)
            if way != "missed notice" {
                XCTAssertEqual(stream.phase, .failed, "The next try is the viewer's: \(way)")
                XCTAssertNotEqual(stream.lastItem, item)
            } else {
                XCTAssertTrue(stream.paused)
            }
            stream.reset()
        }
    }

    func testACallThatEndsWithoutTheHeadphonesLeavesTheChannelPaused() async throws {
        let stream = try await openedPlayer {}
        defer { stream.reset() }
        // Bluetooth takes a moment to come back from the call.
        for (backAfter, plays) in [(0, true), (2, true), (Int.max, false)] {
            stream.isOnSpeaker = { false }
            stream.setPaused(true)
            stream.setPaused(false)
            stream.interruptionBegan(lostHeadphones: false)
            var seconds = 0
            stream.isOnSpeaker = { seconds < backAfter }
            stream.interruptionEnded(mayResume: true)
            for _ in 0..<5 {
                seconds += 1
                await pass(1)
            }
            XCTAssertEqual(stream.paused, !plays, "\(backAfter)")
        }
        stream.isOnSpeaker = { false }
        await pass(10)
        XCTAssertTrue(stream.paused, "Later it is the viewer's")
        stream.togglePause()
        XCTAssertFalse(stream.paused)
    }

    func testAChannelThatNeverPlayedIsTriedAgainAfterACall() async throws {
        let stream = try await openedPlayer {}
        defer { stream.reset() }
        stream.playbackFailed(stream.lastItem)
        stream.interruptionBegan(lostHeadphones: false)
        await pass(60)
        XCTAssertEqual(stream.phase, .failed)
        let item = stream.lastItem
        stream.interruptionEnded(mayResume: true)
        try await waitUntilReopened(stream, after: item)
        XCTAssertFalse(stream.paused)
    }

    // iOS may take the headphones away for the call before it says so.
    func testACallOverTheHeadphonesIsNotTakenForTheirLoss() async throws {
        let stream = try await openedPlayer {}
        defer { stream.reset() }
        stream.isOnSpeaker = { false }
        stream.setPaused(true)
        stream.setPaused(false)
        await takeHeadphonesOff()
        XCTAssertTrue(stream.paused)
        stream.interruptionBegan(lostHeadphones: false)
        stream.interruptionEnded(mayResume: true)
        XCTAssertFalse(stream.paused)

        await takeHeadphonesOff()
        await pass(5)
        stream.interruptionBegan(lostHeadphones: false)
        stream.interruptionEnded(mayResume: true)
        XCTAssertTrue(stream.paused, "They were gone before the call")
    }

    /// A scheduled channel in its player, before anything of it plays.
    private func openedScheduledChannel(
        speedTests: BandwidthProbeScheduler? = nil,
        tune: @escaping (String) async throws -> LiveTVTune = { _ in throw LiveTVFixtures.unreachable }
    ) async throws -> (LiveTVStreamPlayer, LiveTVStore, PlayerViewModel) {
        var service = LiveTVService.live
        service.supportsLive = { true }
        service.channels = { LiveTVChannelList(items: [], lineupRevision: "1") }
        service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: "1") }
        service.onNowPage = { _ in throw URLError(.unsupportedURL) }
        service.guidePage = { _ in throw CancellationError() }
        service.tune = tune
        let store = LiveTVStore(service: service, scheduler: clock)
        let stream = LiveTVStreamPlayer(scheduler: clock, speedTests: speedTests) { throw CancellationError() }
        stream.tune(LiveTVChannel(id: "one", name: "One"), store: store)
        try await waitUntil { stream.scheduled != nil }
        return (stream, store, try XCTUnwrap(stream.scheduled?.model))
    }

    /// A scheduled channel whose file has just ended, with its last picture on
    /// screen. The next program is moments away.
    private func scheduledChannelAtTheEndOfItsFile(
        whilePlaying prepare: (LiveTVStreamPlayer) -> Void = { _ in }
    ) async throws -> (LiveTVStreamPlayer, LiveTVStore, PlayerViewModel) {
        let onAir = LiveTVFixtures.onAir(
            "p", fileId: "4217", slotEnd: clock.now.addingTimeInterval(2), position: 3598, scheduler: clock
        )
        let (answers, answer) = AsyncStream<Void>.makeStream()
        let (stream, store, model) = try await openedScheduledChannel { _ in
            for await _ in answers { break }
            return onAir
        }
        // Nothing can start without a server, so the player is not asked to.
        let session = try XCTUnwrap(stream.scheduled?.session)
        session.player = nil
        answer.yield()
        try await waitUntil { session.phase == .playing }
        model.liveChannelPlay = session.play
        model.isLoading = false
        model.duration = 3600
        model.currentTime = 3600
        model.showChannelPicture()
        prepare(stream)
        model.isPlaying = true
        XCTAssertTrue(stream.isPlaying)
        await settle()
        model.handleEndOfFile()
        XCTAssertTrue(model.hasReachedEndOfFile)
        XCTAssertEqual(stream.phase, .playing)
        return (stream, store, model)
    }

    /// A channel left on while the server gives no answer for it loads nothing.
    func testSpeedTestsRunWhileTheServerDoesNotAnswerForAScheduledChannel() async throws {
        let time = ManualBufferingQualityClock()
        let server = FakeProbeServer()
        server.hangs = true
        let tests = BandwidthProbeScheduler(server: server, clock: time)
        tests.planSummariesSent = {}
        tests.setForeground(true)
        tests.networkChanged(BandwidthProbeNetwork(
            isConnected: true, transport: "wifi", usesCellular: false, isMetered: false, key: "home"
        ))
        var answers = false
        let onAir = LiveTVFixtures.onAir(
            "p", fileId: "4217", slotEnd: clock.now.addingTimeInterval(3600), scheduler: clock
        )
        let (stream, store, _) = try await openedScheduledChannel(speedTests: tests) { _ in
            guard answers else { throw LiveTVFixtures.unreachable }
            return onAir
        }
        defer { stream.reset(); store.reset() }
        let session = try XCTUnwrap(stream.scheduled?.session)
        session.player = nil
        try await waitUntil { session.phase == .unreachable }
        XCTAssertEqual(stream.phase, .reconnecting)
        await settle()

        time.advance(to: Int(BandwidthProbeScheduler.playbackQuietPeriod * 1000))
        tests.setActiveServer("server")
        await settle()
        time.advance(to: time.nowMs + Int(BandwidthProbeScheduler.startDelay * 1000))
        await settle()
        XCTAssertTrue(tests.isProbing)

        answers = true
        session.verify()
        try await waitUntil { session.phase == .playing }
        try await waitUntil { !tests.isProbing }
        tests.setForeground(false)
    }

    func testTheEndOfAFileIsNobodysPause() async throws {
        let (stream, store, model) = try await scheduledChannelAtTheEndOfItsFile()
        defer { stream.reset(); store.reset() }
        XCTAssertFalse(stream.paused)
        XCTAssertFalse(stream.behindLive)
        XCTAssertTrue(model.playsWhenLoaded(true))

        stream.togglePause()
        XCTAssertTrue(stream.paused)
        XCTAssertFalse(model.playsWhenLoaded(true), "Pressed in that moment, Pause is for the next program")
        stream.togglePause()
        XCTAssertFalse(stream.paused)
        XCTAssertTrue(model.playsWhenLoaded(true))
    }

    /// The time away begins again at the end of a file, as it always did.
    func testTheTimeAwayStillCountsFromTheEndOfAFile() async throws {
        var notes: [Bool] = []
        let (stream, store, model) = try await scheduledChannelAtTheEndOfItsFile { stream in
            stream.notePlayback = { notes.append($0) }
        }
        defer { stream.reset(); store.reset() }
        XCTAssertFalse(stream.isPlaying)
        await settle()
        XCTAssertEqual(notes, [true, false])
        model.hasReachedEndOfFile = false
        model.isPlaying = true
        await settle()
        XCTAssertEqual(notes, [true, false, true])
    }

    func testSiloLeftAtTheEndOfAFileGoesOnOnlyWhereItMay() async throws {
        let settings = PlayerSettings.shared
        let choice = settings.backgroundPlaybackEnabled
        defer { settings.setBackgroundPlaybackEnabled(choice) }
        for goesOn in [true, false] {
            settings.setBackgroundPlaybackEnabled(goesOn)
            let (stream, store, model) = try await scheduledChannelAtTheEndOfItsFile()
            defer { stream.reset(); store.reset() }
            XCTAssertFalse(stream.paused)
            stream.appLeft()
            XCTAssertEqual(stream.scheduled?.model === model, goesOn, "Without background playback the channel is given back")
            stream.appReturned()
            XCTAssertEqual(stream.channel?.id, "one")
            XCTAssertFalse(stream.paused)
            if goesOn { XCTAssertTrue(model.playsWhenLoaded(true)) }
        }
    }

    func testACallAtTheEndOfAFileIsNotTakenForAPause() async throws {
        // Over headphones that are still there after the call, that the call
        // took before iOS said that it is one, and that are gone after it.
        for (takesHeadphones, haveThemBack) in [(false, true), (true, true), (false, false)] {
            var speaker = false
            let (stream, store, model) = try await scheduledChannelAtTheEndOfItsFile { $0.isOnSpeaker = { speaker } }
            defer { stream.reset(); store.reset() }
            if takesHeadphones { await takeHeadphonesOff() }
            speaker = true
            stream.interruptionBegan(lostHeadphones: false)
            speaker = !haveThemBack
            stream.interruptionEnded(mayResume: true)
            XCTAssertEqual(model.playsWhenLoaded(true), haveThemBack, "taken first: \(takesHeadphones), back: \(haveThemBack)")
            XCTAssertEqual(stream.paused, !haveThemBack)
        }
    }

    func testClosingAScheduledChannelAlsoClosesItsSmallWindow() async throws {
        let (stream, store, model) = try await openedScheduledChannel()
        defer { store.reset() }
        let window = PictureInPictureCoordinator.shared
        window.bind(engine: model.aetherPlaybackController.engine, owner: model)
        window.handleWillStart()
        XCTAssertTrue(window.ownsEngagedSession(model))
        stream.stop()
        XCTAssertFalse(window.isEngaged)
        XCTAssertTrue(model.needsReplacementForPresentation, "Its playback session ends with it")
    }

    func testAScheduledChannelStartsNothingAloudAfterTheHeadphonesWentOff() async throws {
        let (stream, store, model) = try await openedScheduledChannel()
        defer { stream.reset(); store.reset() }
        XCTAssertTrue(model.playsWhenLoaded(true))
        await takeHeadphonesOff()
        XCTAssertFalse(model.playsWhenLoaded(true), "The next program, or the same one after a lost connection")
        XCTAssertTrue(stream.paused)
        stream.togglePause()
        XCTAssertTrue(model.playsWhenLoaded(true), "Play on screen, before anything is there to play")
        await takeHeadphonesOff()
        stream.tune(LiveTVChannel(id: "two", name: "Two"), store: store)
        XCTAssertTrue(model.playsWhenLoaded(true), "A channel the viewer picks plays")
    }

    func testAPhoneLockedDuringADropoutStillBringsTheChannelBack() async throws {
        for hadPicture in [true, false] {
            let stream = try await openedPlayer {}
            defer { stream.reset() }
            let player = try XCTUnwrap(stream.player as? ObedientPlayer)
            if hadPicture {
                player.hasPicture = true
                await pass(2)
                XCTAssertEqual(stream.phase, .playing)
            }
            stream.playbackFailed(stream.lastItem)
            XCTAssertNotEqual(stream.phase, .playing)
            stream.appLeft()
            XCTAssertEqual(stream.phase, hadPicture ? .reconnecting : .idle, "Nobody waits for a channel that never came")
        }
    }

    /// Someone leaves Silo with a channel on, and iOS ends Silo later. The time
    /// away then counts from the last moment the channel stopped.
    func testTheTimeAwayBehindAChannelCountsFromItsLastStop() async throws {
        let suiteName = "LiveTVStreamTests.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let defaults = SharedDefaults(suite: suite, standard: suite)
        let minute: TimeInterval = 60

        let stream = try await openedPlayer {}
        defer { stream.reset() }
        let player = try XCTUnwrap(stream.player as? ObedientPlayer)
        player.hasPicture = true
        await pass(2)
        XCTAssertTrue(stream.isPlaying)

        let preferences = ProfileLaunchPreferences(defaults: defaults)
        preferences.behavior = .afterOneHour
        stream.notePlayback = { [clock] isPlaying in
            // What `noteChannelPlayback` does while nobody looks at Silo.
            if isPlaying {
                preferences.holdAwayInterval(at: clock.now)
            } else {
                preferences.markBackgrounded(at: clock.now)
            }
        }
        /// Asks from an hour after `moment`, if iOS ended Silo now.
        func assertAsks(anHourAfter moment: Date, _ message: String, line: UInt = #line) {
            let next = ProfileLaunchPreferences(defaults: defaults).state
            XCTAssertFalse(next.requiresSelectionAtLaunch(at: moment.addingTimeInterval(59 * minute)), message, line: line)
            XCTAssertTrue(next.requiresSelectionAtLaunch(at: moment.addingTimeInterval(60 * minute)), message, line: line)
        }

        let left = clock.now
        preferences.markBackgrounded(at: left, stillInUse: true)
        await pass(5 * 60)
        assertAsks(anHourAfter: left, "Never interrupted")

        let item = stream.lastItem
        player.hasPicture = false
        let dropout = clock.now
        stream.playbackFailed(item)
        await settle()
        XCTAssertFalse(stream.isPlaying)
        try await waitUntilReopened(stream, after: item)
        player.hasPicture = true
        await pass(2)
        XCTAssertTrue(stream.isPlaying)
        assertAsks(anHourAfter: dropout, "Lost for a moment")
        XCTAssertFalse(
            preferences.requiresSelectionAfterBackground(at: dropout.addingTimeInterval(600 * minute)),
            "It plays again, and Silo is alive"
        )

        // Between two programs a scheduled channel reports the same.
        await pass(60)
        let programChange = clock.now
        stream.notePlayback(false)
        await pass(3)
        stream.notePlayback(true)
        assertAsks(anHourAfter: programChange, "The next program")

        await pass(60)
        let paused = clock.now
        stream.setPaused(true)
        await settle()
        assertAsks(anHourAfter: paused, "Paused for good")
        await pass(10)
        stream.setPaused(false)
        await settle()
        assertAsks(anHourAfter: paused, "Play again")
        XCTAssertFalse(preferences.requiresSelectionAfterBackground(at: paused.addingTimeInterval(600 * minute)))
    }

    func testAChannelClosedInTheSmallWindowWaitsForPlay() async throws {
        var starts = 0
        let stream = try await openedPlayer { starts += 1 }
        defer { stream.reset() }
        var notes: [Bool] = []
        stream.notePlayback = { notes.append($0) }
        // A call comes, and the viewer closes the window during it.
        stream.interruptionBegan(lostHeadphones: false)
        notes = []
        stream.pictureInPictureEnded(away: true)
        XCTAssertEqual(notes, [false], "The time away begins, though nothing stopped playing just now")
        stream.interruptionEnded(mayResume: true)
        XCTAssertTrue(stream.paused)
        stream.togglePause()

        stream.player.pause()
        stream.pictureInPictureEnded(away: true)
        XCTAssertTrue(stream.paused)
        stream.appReturned()
        await Task.yield()
        XCTAssertTrue(stream.paused)
        XCTAssertEqual(stream.channel?.id, "live")
        XCTAssertEqual(starts, 1)
    }
    #endif

    func testProfileSwitchRejectsTunesWhileRetiringAndChangingProfiles() async throws {
        var pending: CheckedContinuation<Void, Never>?
        var starts: [String] = []
        let service = LiveTVStreamService(server: "https://example.org", start: { id, _, _, _ in
            starts.append(id)
            return LiveTVStreamSession(id: id, channelId: id, state: "starting",
                                       heartbeatIntervalSeconds: 15, timeshiftWindowSeconds: 0)
        }, read: { _ in throw CancellationError() }, heartbeat: { _, _ in throw CancellationError() },
        stop: { id in
            if id == "old" { await withCheckedContinuation { pending = $0 } }
        })
        let player = LiveTVStreamPlayer { service }
        var old = LiveTVChannel(id: "old", name: "Old")
        old.mode = "live"
        var next = LiveTVChannel(id: "new", name: "New")
        next.mode = "live"
        player.tune(old)
        try await waitUntil { starts == ["old"] }
        let switching = Task {
            await player.stopBeforeSwitch {
                player.tune(next)
                XCTAssertNil(player.channel)
            }
        }
        try await waitUntil { pending != nil }
        player.tune(next)
        XCTAssertNil(player.channel)
        pending?.resume()
        await switching.value
        XCTAssertEqual(starts, ["old"])
        player.tune(next)
        try await waitUntil { starts == ["old", "new"] }
        await player.stopBeforeSwitch {}
    }

    func testAnotherLoginAndAFilmDoNotWaitForAServerThatDoesNotAnswer() async throws {
        for answersStart in [true, false] {
            var pending: CheckedContinuation<Void, Never>?
            var stopped: [String] = []
            let service = LiveTVStreamService(server: "https://example.org", start: { id, _, _, _ in
                if !answersStart { await withCheckedContinuation { pending = $0 } }
                return LiveTVStreamSession(id: "s-" + id, channelId: id, state: "starting",
                                           heartbeatIntervalSeconds: 15, timeshiftWindowSeconds: 0)
            }, read: { _ in throw CancellationError() }, heartbeat: { _, _ in throw CancellationError() },
            stop: { id in
                if answersStart { await withCheckedContinuation { pending = $0 } }
                stopped.append(id)
            })
            let scheduler = LiveTVManualScheduler()
            let player = LiveTVStreamPlayer(scheduler: scheduler) { service }
            var channel = LiveTVChannel(id: "one", name: "One")
            channel.mode = "live"
            player.tune(channel)
            // The session polls for its picture once its start was answered.
            try await waitUntil { answersStart ? scheduler.hasTimer(after: LiveTVStreamController.poll) : pending != nil }

            var changed = false
            let switching = Task { await player.stopBeforeSwitch { changed = true } }
            try await waitUntil { pending != nil && scheduler.hasTimer(after: LiveTVStreamPlayer.retirementLimit) }
            XCTAssertFalse(changed, "The server gets a moment to answer")
            #if os(tvOS)
            XCTAssertTrue(player.blocksLibraryPlayer)
            #endif
            scheduler.advance(by: LiveTVStreamPlayer.retirementLimit)
            try await waitUntil { changed }
            #if os(tvOS)
            XCTAssertFalse(player.blocksLibraryPlayer)
            #endif
            XCTAssertEqual(stopped, [])

            pending?.resume()
            await switching.value
            try await waitUntil { stopped == ["s-one"] }
        }
    }

    func testEventsAreFollowedWhileAChannelIsOnAndNoLongerWithoutAView() async throws {
        var service = LiveTVService.live
        var open = 0
        service.observeEvents = { _ in
            open += 1
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            open -= 1
        }
        service.onNowPage = { _ in throw CancellationError() }
        let store = LiveTVStore(service: service)
        var channel = LiveTVChannel(id: "one", name: "One")
        channel.mode = "live"
        store.stream.tune(channel, store: store)
        try await waitUntil { open == 1 }
        channel = LiveTVChannel(id: "two", name: "Two")
        channel.mode = "live"
        store.stream.tune(channel, store: store)
        // As when the login expires, with every screen gone.
        store.stream.reset()
        try await waitUntil { open == 0 }
    }

    func testClosingWhileStartIsInFlightDeletesTheLateSession() async {
        let first = expectation(description: "start in flight")
        var pending: CheckedContinuation<Void, Never>?
        var stopped: [String] = []
        let service = LiveTVStreamService(server: "https://example.org", start: { id, _, _, _ in
            await withCheckedContinuation { pending = $0; first.fulfill() }
            return LiveTVStreamSession(id: "late", channelId: id, state: "starting",
                                       heartbeatIntervalSeconds: 15, timeshiftWindowSeconds: 0)
        }, read: { _ in throw CancellationError() }, heartbeat: { _, _ in throw CancellationError() },
        stop: { stopped.append($0) })
        let player = LiveTVStreamPlayer { service }
        var channel = LiveTVChannel(id: "one", name: "One")
        channel.mode = "live"
        player.tune(channel)
        await fulfillment(of: [first], timeout: 3)
        player.reset()
        pending?.resume()
        await player.stopBeforeSwitch {}
        XCTAssertEqual(stopped, ["late"])
        XCTAssertEqual(player.phase, .idle)
        XCTAssertNil(player.channel)
    }

    func testSwitchDuringStartReplacesExactlyThatSessionAndClosingRetiresTheLast() async {
        var events: [String] = []
        var pending: CheckedContinuation<Void, Never>?
        let first = expectation(description: "first start")
        let second = expectation(description: "replacement")
        let service = LiveTVStreamService(server: "https://example.org", start: { channel, replacing, _, _ in
            events.append("start \(channel) replacing \(replacing ?? "-")")
            if channel == "one" {
                await withCheckedContinuation { pending = $0; first.fulfill() }
            } else {
                second.fulfill()
            }
            return LiveTVStreamSession(id: "s-\(channel)", channelId: channel, state: "starting",
                                       heartbeatIntervalSeconds: 15, timeshiftWindowSeconds: 0)
        }, read: { _ in throw CancellationError() }, heartbeat: { _, _ in throw CancellationError() },
        stop: { events.append("stop " + $0) })
        let player = LiveTVStreamPlayer { service }
        var one = LiveTVChannel(id: "one", name: "One")
        var two = LiveTVChannel(id: "two", name: "Two")
        one.mode = "live"
        two.mode = "live"
        player.tune(one)
        XCTAssertTrue(player.expanded)
        #if os(iOS)
        player.expanded = false
        #endif
        await fulfillment(of: [first], timeout: 3)
        player.tune(two)
        XCTAssertTrue(player.expanded)
        pending?.resume()
        await fulfillment(of: [second], timeout: 3)
        player.tune(two)
        XCTAssertTrue(player.expanded)
        await player.stopBeforeSwitch {}
        XCTAssertEqual(events, ["start one replacing -", "start two replacing s-one", "stop s-two"])
        XCTAssertNil(player.channel)
        XCTAssertFalse(player.expanded)
    }
    #endif
}
