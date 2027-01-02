import XCTest
@testable import Silo

/// The profile's Live TV state and the gate in front of it.
@MainActor
final class LiveTVStoreTests: XCTestCase {
    /// A server of two channels and one collection that the test edits.
    private final class Server {
        var channels = [
            LiveTVChannel(id: "one", number: "1", name: "One"),
            LiveTVChannel(id: "two", number: "2", name: "Two", favorite: true),
        ]
        var collections = [LiveTVCollection(id: "kids", name: "Kids", channelIds: ["two"], hidden: false)]
        var revision = "rev-1"
        var settings = LiveTVSettings()
        var guideQueries: [LiveTVGuideQuery] = []
        var onNowQueries: [LiveTVOnNowQuery] = []
        var onNowFailure: Error?
        var favoriteWrites: [String] = []
        var hiddenWrites: [String] = []
        var lastChannelWrites: [String] = []
        var failure: Error?
        /// This device's clock, and how far the server's is ahead of it.
        var deviceNow: () -> Date = { LiveTVManualScheduler.epoch }
        var zone = "Europe/Berlin"
        var utcOffsets: [LiveTVUTCOffset]?
        /// The handlers of the event sockets opened so far, and which were closed.
        var sockets: [@MainActor (LiveTVEvent) -> Void] = []
        var closedSockets: [Int] = []
        var serverAhead: TimeInterval = 0
        var capabilityRefreshes = 0

        var service: LiveTVService {
            LiveTVService(
                channels: { [unowned self] in
                    if let failure = self.failure { throw failure }
                    return LiveTVChannelList(items: self.channels, lineupRevision: self.revision)
                },
                collections: { [unowned self] includeHidden in
                    LiveTVCollectionList(
                        items: self.collections.filter { includeHidden || !$0.hidden }, lineupRevision: self.revision
                    )
                },
                guidePage: { [unowned self] query in
                    self.guideQueries.append(query)
                    // Each row: an hour on now, then an hour that follows.
                    let rows = self.channels.map { channel in
                        LiveTVGuideRow(channel: channel, cells: [0, 1].map { slot in
                            let from = query.start.addingTimeInterval(Double(slot) * 3600)
                            let to = min(query.end, from.addingTimeInterval(3600))
                            return LiveTVGuideCell(
                                startAt: from, endAt: to, status: "program",
                                program: LiveTVProgram(
                                    id: "\(channel.id)-\(slot)", channelId: channel.id, startAt: from, endAt: to,
                                    title: "\(channel.name) \(slot)"
                                )
                            )
                        }.filter { $0.endAt > $0.startAt })
                    }
                    return LiveTVGuidePage(
                        items: rows, lineupRevision: self.revision, start: query.start, end: query.end,
                        serverTime: self.deviceNow().addingTimeInterval(self.serverAhead), timezone: self.zone,
                        utcOffsets: self.utcOffsets
                    )
                },
                onNowPage: { [unowned self] query in
                    self.onNowQueries.append(query)
                    if let failure = self.onNowFailure { throw failure }
                    let now = self.deviceNow().addingTimeInterval(self.serverAhead)
                    let items = self.channels.filter { query.channelId == nil || $0.id == query.channelId }.map { channel in
                        let slots = [0, 1].map { slot in
                            LiveTVOnNowSlot(program: LiveTVFixtures.program(
                                "\(channel.id)-\(slot)", channelId: channel.id,
                                start: now.addingTimeInterval(Double(slot) * 3600), end: now.addingTimeInterval(Double(slot + 1) * 3600)
                            ))
                        }
                        return LiveTVOnNowItem(channel: channel, now: slots[0], next: slots[1])
                    }
                    return LiveTVOnNowPage(items: items, lineupRevision: self.revision, serverTime: now, timezone: self.zone,
                                           utcOffsets: self.utcOffsets)
                },
                program: { _ in throw LiveTVFixtures.notFound },
                channel: { _ in throw LiveTVFixtures.notFound },
                tune: { _ in throw LiveTVFixtures.notFound },
                setFavorite: { [unowned self] channelId, favorite in
                    if let failure = self.failure { throw failure }
                    self.favoriteWrites.append("\(channelId):\(favorite)")
                    if let index = self.channels.firstIndex(where: { $0.id == channelId }) {
                        self.channels[index].favorite = favorite
                    }
                    self.revision += "+"
                },
                setCollectionHidden: { [unowned self] collectionId, hidden in
                    self.hiddenWrites.append("\(collectionId):\(hidden)")
                    if let index = self.collections.firstIndex(where: { $0.id == collectionId }) {
                        let old = self.collections[index]
                        self.collections[index] = LiveTVCollection(
                            id: old.id, name: old.name, channelIds: old.channelIds, hidden: hidden
                        )
                    }
                    self.revision += "+"
                },
                readSettings: { [unowned self] in self.settings },
                writeLastChannel: { [unowned self] in self.lastChannelWrites.append($0) },
                refreshCapability: { [unowned self] in self.capabilityRefreshes += 1 },
                observeEvents: { [weak self] onEvent in
                    guard let index = self?.sockets.count else { return }
                    self?.sockets.append(onEvent)
                    // Open until the store cancels it, or the test is over.
                    while !Task.isCancelled, self != nil { try? await Task.sleep(for: .milliseconds(5)) }
                    self?.closedSockets.append(index)
                }
            )
        }
    }

    private var server: Server!
    private var scheduler: LiveTVManualScheduler!
    private var store: LiveTVStore!

    override func setUp() async throws {
        server = Server()
        scheduler = LiveTVManualScheduler()
        server.deviceNow = { [scheduler] in scheduler?.now ?? LiveTVManualScheduler.epoch }
        store = LiveTVStore(service: server.service, scheduler: scheduler)
    }

    // MARK: Capability

    func testTheEntryShowsOnlyWhenTheFeatureIsOnAndAllowedForTheProfile() async {
        func enabled(state: String, allowed: Bool?) async -> Bool {
            let gate = LiveTVFeatureStore { LiveTVCapabilities(revision: "r", state: state, allowed: allowed) }
            await gate.refresh()
            return gate.isEnabled
        }

        let on = await enabled(state: "available", allowed: true)
        let childWithNoChannels = await enabled(state: "available", allowed: false)
        let off = await enabled(state: "disabled", allowed: true)
        let noAnswerOnAllowed = await enabled(state: "available", allowed: nil)
        XCTAssertTrue(on)
        XCTAssertFalse(childWithNoChannels)
        XCTAssertFalse(off)
        XCTAssertFalse(noAnswerOnAllowed)
    }

    func testAProfileSwitchHidesTheEntryUntilTheNewProfileIsProbed() async {
        var allowed = true
        let gate = LiveTVFeatureStore { LiveTVCapabilities(revision: "r", state: "available", allowed: allowed) }
        await gate.refresh()
        XCTAssertTrue(gate.isEnabled)

        gate.reset()
        XCTAssertFalse(gate.isEnabled)
        XCTAssertFalse(gate.isKnownUnavailable, "unknown is not off: open screens must not close on it")

        allowed = false
        await gate.refresh()
        XCTAssertFalse(gate.isEnabled)
        XCTAssertTrue(gate.isKnownUnavailable)
    }

    func testAnAccessChangeRejectsAnEarlierGrantEvenIfTheNewProbeFails() async {
        var calls = 0
        var pending: CheckedContinuation<Void, Never>?
        let gate = LiveTVFeatureStore {
            calls += 1
            if calls == 1 { return LiveTVCapabilities(revision: "off", state: "disabled", allowed: false) }
            guard calls == 2 else { throw LiveTVFixtures.unreachable }
            await withCheckedContinuation { pending = $0 }
            return LiveTVCapabilities(revision: "old", state: "available", allowed: true)
        }
        await gate.refresh()
        let older = Task { await gate.refresh() }
        await waitForLineup { pending != nil }

        gate.invalidateRead()
        await gate.refresh()
        pending?.resume()
        await older.value

        XCTAssertTrue(gate.isKnownUnavailable)
    }

    func testAFailedProbeKeepsTheLastAnswer() async {
        var fail = false
        let gate = LiveTVFeatureStore {
            if fail { throw LiveTVFixtures.unreachable }
            return LiveTVCapabilities(revision: "r", state: "available", allowed: true)
        }
        await gate.refresh()
        fail = true
        await gate.refresh()

        XCTAssertTrue(gate.isEnabled)
    }

    func testARefusalImmediatelyDisablesLiveTVEvenWhenTheProbeFails() async {
        var fails = false
        let gate = LiveTVFeatureStore {
            if fails { throw LiveTVFixtures.unreachable }
            return LiveTVCapabilities(revision: "r", state: "available", allowed: true)
        }
        await gate.refresh()
        fails = true
        gate.noteRefusal(LiveTVFixtures.problem("capability_disabled", status: 409))
        XCTAssertTrue(gate.isKnownUnavailable)
        await gate.refresh()
        XCTAssertTrue(gate.isKnownUnavailable)
    }

    func testTheCapabilityDocumentDecodesFromTheWire() throws {
        let json = #"{"revision":"8f","state":"available","allowed":true,"supported_modes":["scheduled"],"timeshift_window_seconds":0}"#
        let capabilities = try HTTPClient.makeJSONDecoder().decode(LiveTVCapabilities.self, from: Data(json.utf8))
        XCTAssertTrue(capabilities.isAvailable)
    }

    func testStallsAreReportedOnlyWhereTheServerSaysItTakesThem() async throws {
        for (flag, reports) in [(#","live_stall_reports":true"#, true), (#","live_stall_reports":false"#, false), ("", false)] {
            let json = #"{"revision":"8f","state":"available","allowed":true,"supported_modes":["live"]"# + flag + "}"
            let capabilities = try HTTPClient.makeJSONDecoder().decode(LiveTVCapabilities.self, from: Data(json.utf8))
            let gate = LiveTVFeatureStore { capabilities }
            await gate.refresh()
            XCTAssertEqual(gate.reportsStalls, reports, flag)
            gate.reset()
            XCTAssertFalse(gate.reportsStalls)
        }
    }

    func testProgramReadsTakeArtworkSizesOnlyWhereTheServerSaysSo() async throws {
        for (flag, takes) in [(#","program_details":true"#, true), ("", false)] {
            let json = #"{"revision":"8f","state":"available","allowed":true,"supported_modes":["scheduled"]"# + flag + "}"
            let capabilities = try HTTPClient.makeJSONDecoder().decode(LiveTVCapabilities.self, from: Data(json.utf8))
            let gate = LiveTVFeatureStore { capabilities }
            await gate.refresh()
            XCTAssertEqual(gate.hasProgramDetails, takes, flag)
            gate.reset()
            XCTAssertFalse(gate.hasProgramDetails)
        }
    }

    func testTheLiveBufferIsOfferedOnlyWhereTheServerNamesItsDefault() async throws {
        for (modes, member, offered) in [
            (#"["live"]"#, #","live_buffer_default_seconds":0"#, 0), (#"["live"]"#, #","live_buffer_default_seconds":10"#, 10),
            (#"["live"]"#, "", nil), (#"["scheduled"]"#, #","live_buffer_default_seconds":5"#, nil),
        ] as [(String, String, Int?)] {
            let json = #"{"revision":"8f","state":"available","allowed":true,"supported_modes":"# + modes + member + "}"
            let capabilities = try HTTPClient.makeJSONDecoder().decode(LiveTVCapabilities.self, from: Data(json.utf8))
            let gate = LiveTVFeatureStore { capabilities }
            await gate.refresh()
            XCTAssertEqual(gate.bufferDefaultSeconds, offered, modes + member)
        }
    }

    func testRefusalsAreToldApartByWhatTheClientDoesAboutThem() {
        XCTAssertEqual(LiveTVRefusal(LiveTVFixtures.problem("capability_disabled", status: 409)), .disabled)
        XCTAssertEqual(LiveTVRefusal(LiveTVFixtures.problem("not_found", status: 404)), .notFound)
        XCTAssertEqual(LiveTVRefusal(LiveTVFixtures.problem("invalid_cursor", status: 400)), .invalidCursor)
        XCTAssertNil(LiveTVRefusal(LiveTVFixtures.problem("validation_failed", status: 422)))
        XCTAssertNil(LiveTVRefusal(LiveTVFixtures.unreachable))
    }

    // MARK: A search that is not finished

    #if os(iOS) || os(tvOS)
    /// A server that reads what is coming up until `readyAt`. Until then it
    /// finds channels only.
    private func searchingStore(readyAt: Date, reads: @escaping (_ view: String) -> Void) -> LiveTVStore {
        var service = server.service
        let clock = scheduler!
        service.supportsLive = { true }
        service.onNowPage = { query in
            if query.listing?.search.isEmpty == false { reads("on now") }
            let ready = query.listing?.search != "comet" || clock.now >= readyAt
            return LiveTVOnNowPage(items: ready ? [LiveTVOnNowItem(channel: LiveTVChannel(id: "one", name: "One"))] : [],
                                   lineupRevision: "rev-1", serverTime: clock.now, timezone: "UTC", searchPartial: !ready)
        }
        service.guidePage = { query in
            reads("guide")
            var page = LiveTVGuidePage(items: [], lineupRevision: "rev-1", start: query.start, end: query.end,
                                       serverTime: clock.now, timezone: "UTC")
            page.searchPartial = clock.now < readyAt
            return page
        }
        return LiveTVStore(service: service, scheduler: scheduler)
    }

    private func pass(_ seconds: Double) async {
        for _ in 0..<Int(seconds * 2) {
            scheduler.advance(by: 0.5)
            await settle()
        }
    }

    func testASearchTheServerHasNotFinishedIsAskedAgainUntilItHas() async {
        var reads = 0
        let store = searchingStore(readyAt: scheduler.now.addingTimeInterval(4)) { _ in reads += 1 }
        defer { store.reset() }
        store.showOnNow()
        await pass(1)
        store.search("comet")
        await settle()
        XCTAssertEqual(store.onNow?.items.count, 0)
        XCTAssertTrue(store.isCheckingPrograms, "Nothing found is not an answer yet")
        XCTAssertEqual(reads, 1)
        await pass(6)
        XCTAssertEqual(store.onNow?.items.map(\.id), ["one"])
        XCTAssertFalse(store.isCheckingPrograms)
        XCTAssertEqual(reads, 3)
        await pass(10)
        XCTAssertEqual(reads, 3, "It is finished")
    }

    func testASearchThatNeverFinishesStopsAfterHalfAMinute() async {
        var reads = 0
        let store = searchingStore(readyAt: .distantFuture) { _ in reads += 1 }
        defer { store.reset() }
        store.showOnNow()
        await pass(1)
        store.search("comet")
        await pass(29)
        XCTAssertTrue(store.isCheckingPrograms)
        await pass(3)
        XCTAssertFalse(store.isCheckingPrograms)
        let asked = reads
        XCTAssertLessThanOrEqual(asked, 21)
        await pass(15)
        XCTAssertEqual(reads, asked)
        // Another search starts anew.
        store.search("one")
        await settle()
        XCTAssertFalse(store.isCheckingPrograms)
        store.search("comet")
        await settle()
        XCTAssertTrue(store.isCheckingPrograms)
    }

    func testTheGuideAsksAgainToo() async {
        var views: [String] = []
        let store = searchingStore(readyAt: scheduler.now.addingTimeInterval(4)) { views.append($0) }
        defer { store.reset() }
        store.showGuide()
        await pass(1)
        views = []
        store.search("comet")
        await settle()
        XCTAssertTrue(store.isCheckingPrograms)
        await pass(6)
        XCTAssertFalse(store.isCheckingPrograms)
        XCTAssertEqual(views, ["guide", "guide", "guide"])
    }
    #endif

    #if os(tvOS)
    func testThePreviewOfASearchFillsInWhatIsFoundLater() async throws {
        let store = searchingStore(readyAt: scheduler.now.addingTimeInterval(4)) { _ in }
        defer { store.reset() }
        var shown: [(items: Int, checking: Bool)] = []
        let search = Task { try await store.previewTVSearch("comet") { shown.append(($0.items.count, $0.searchPartial == true)) } }
        await pass(6)
        try await search.value
        XCTAssertEqual(shown.map(\.items), [0, 0, 0, 1])
        XCTAssertEqual(shown.map(\.checking), [true, true, true, false])
    }

    func testALaterProgramFoundBySearchOpensTheWholeGuideAtItsTime() async throws {
        await openGuide()
        store.search("one")
        await settle()
        let now = store.serverNow
        let near = now.addingTimeInterval(3600)
        let entry = store.showTVProgram(on: "one", at: near)
        await settle()
        XCTAssertEqual(entry.channelID, "one")
        XCTAssertEqual(entry.time, near)
        XCTAssertEqual(store.tvGuideView, .fullGuide)
        XCTAssertEqual(store.listing.search, "")
        XCTAssertTrue(store.followsNow)
        XCTAssertEqual(store.windowStart, LiveTVGuideLoader.windowStart(now: now))

        let far = now.addingTimeInterval(20 * 3600)
        _ = store.showTVProgram(on: "one", at: far)
        await settle()
        XCTAssertFalse(store.followsNow)
        XCTAssertEqual(store.windowStart, LiveTVGuideLoader.windowStart(now: far))
        XCTAssertEqual(server.guideQueries.last?.start, store.windowStart)
    }
    #endif

    // MARK: Profile state

    func testAProfileSwitchClearsEverythingTheProfileHad() async {
        server.settings = LiveTVSettings(timeZoneIsSet: true, lastChannelId: "two")
        await openGuide()
        scheduler.advance(by: 1)
        await settle()
        store.setFilter(.favorites)
        XCTAssertEqual(store.channels.count, 2)
        XCTAssertEqual(store.settings.lastChannelId, "two")

        store.reset()

        XCTAssertTrue(store.channels.isEmpty)
        XCTAssertTrue(store.collections.isEmpty)
        XCTAssertNil(store.lineupRevision)
        XCTAssertNil(store.guide)
        XCTAssertNil(store.windowStart)
        XCTAssertEqual(store.filter, .all)
        XCTAssertNil(store.settings.lastChannelId)
        XCTAssertFalse(store.settings.timeZoneIsSet)
        XCTAssertNil(store.startChannelId)
    }

    func testTheGuideShowsTheDevicesZoneUntilTheViewerChoseOne() async {
        await openGuide()
        await settle()
        XCTAssertEqual(store.guide?.timezone, "Europe/Berlin")
        XCTAssertEqual(store.displayTimeZone, TimeZone.current)

        server.settings.timeZoneIsSet = true
        await store.loadSettings()
        XCTAssertEqual(store.displayTimeZone.identifier, "Europe/Berlin")
    }

    func testWatchOpensTheLastChannelElseTheFirstListed() async {
        await openGuide()
        XCTAssertEqual(store.startChannelId, "one")

        server.settings.lastChannelId = "two"
        await store.loadSettings()
        XCTAssertEqual(store.startChannelId, "two")
    }

    func testChannelUpAndDownWrapAroundTheListedLineup() async {
        server.channels.append(LiveTVChannel(id: "hidden", name: "Hidden", listed: false))
        await openGuide()

        XCTAssertEqual(store.neighbour(of: "two", step: 1)?.id, "one")
        XCTAssertEqual(store.neighbour(of: "one", step: -1)?.id, "two")
        // An unlisted channel still tunes, and steps into the listed lineup.
        XCTAssertEqual(store.neighbour(of: "hidden", step: 1)?.id, "one")
    }

    // MARK: Writes

    func testAFavoriteFlipsAtOnceAndReloadsTheListsItMoved() async {
        await openGuide()

        await store.setFavorite(channelId: "one", favorite: true)

        XCTAssertEqual(server.favoriteWrites, ["one:true"])
        XCTAssertEqual(store.channel("one")?.favorite, true)
        XCTAssertEqual(store.lineupRevision, "rev-1+")
    }

    /// The player's list can be filtered to others than the channel it plays.
    func testAWatchedChannelOutsideTheListsKeepsItsFavorite() async {
        var service = server.service
        let start = scheduler.now
        service.onNowPage = { _ in
            LiveTVOnNowPage(items: [LiveTVOnNowItem(channel: LiveTVChannel(id: "far", name: "Far"))],
                            lineupRevision: "rev-1", serverTime: start, timezone: "UTC")
        }
        let player = LiveTVStore(service: service, scheduler: scheduler)
        player.watchChannel("far")
        await waitForLineup { player.watchedChannel("far") != nil }
        XCTAssertNil(player.channel("far"))
        await player.setFavorite(channelId: "far", favorite: true)
        XCTAssertEqual(player.watchedChannel("far")?.favorite, true)
    }

    func testARefusedFavoriteFlipsBackAndSaysSo() async {
        await openGuide()
        server.failure = LiveTVFixtures.unreachable

        await store.setFavorite(channelId: "one", favorite: true)

        XCTAssertEqual(store.channel("one")?.favorite, false)
        XCTAssertEqual(store.actionFailure, .favorite)
    }

    func testHidingACollectionOffersUndoAndUndoShowsItAgain() async {
        await openGuide()
        store.setFilter(.collection("kids"))
        let kids = store.collections[0]

        await store.hideCollection(kids)

        XCTAssertEqual(server.hiddenWrites, ["kids:true"])
        XCTAssertTrue(store.collections.isEmpty)
        XCTAssertEqual(store.filter, .all, "a hidden collection cannot stay the filter")
        XCTAssertEqual(store.hiddenCollection?.id, "kids")

        await store.undoHide()

        XCTAssertEqual(server.hiddenWrites, ["kids:true", "kids:false"])
        XCTAssertEqual(store.collections.map(\.id), ["kids"])
        XCTAssertNil(store.hiddenCollection)
    }

    func testTheManageViewListsHiddenCollectionsToo() async {
        await openGuide()
        await store.hideCollection(store.collections[0])

        await store.loadManageableCollections()

        XCTAssertEqual(store.manageableCollections?.map(\.id), ["kids"])
        XCTAssertEqual(store.manageableCollections?.first?.hidden, true)
    }

    func testTheLastChannelIsWrittenOnceAndNotWhenAlreadyHeld() async {
        await openGuide()

        await store.rememberChannel("two")
        await store.rememberChannel("two")

        XCTAssertEqual(server.lastChannelWrites, ["two"])
        XCTAssertEqual(store.settings.lastChannelId, "two")
    }

    // MARK: Revisions

    func testMismatchedLineupDoesNotReplaceTheLastCoherentPair() async {
        var service = server.service
        var revision = "rev-1"
        service.collections = { _ in LiveTVCollectionList(items: [], lineupRevision: revision) }
        let store = LiveTVStore(service: service, scheduler: scheduler)
        await store.loadLineup()
        server.revision = "rev-2"
        server.channels.removeLast()
        await store.loadLineup()
        XCTAssertEqual(store.lineupRevision, "rev-1")
        XCTAssertEqual(store.channels.count, 2)
        revision = "rev-2"
        scheduler.advance(by: LiveTVStore.lineupRetry + 1)
        await waitForLineup { store.lineupRevision == "rev-2" }
        XCTAssertEqual(store.channels.count, 1)
    }

    func testClosingManageIgnoresAReadThatFinishesLater() async {
        var service = server.service
        var continuation: CheckedContinuation<LiveTVCollectionList, Error>?
        service.collections = { _ in try await withCheckedThrowingContinuation { continuation = $0 } }
        let store = LiveTVStore(service: service, scheduler: scheduler)
        let load = Task { await store.loadManageableCollections() }
        await waitForLineup { continuation != nil }
        store.closeManageableCollections()
        continuation?.resume(returning: LiveTVCollectionList(items: [], lineupRevision: "rev-1"))
        await load.value
        XCTAssertNil(store.manageableCollections)
    }

    private func waitForLineup(_ ready: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !ready(), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(ready())
    }

    func testAnotherRevisionFromAGuideOrTuneAnswerReloadsTheLists() async {
        await openGuide()
        await settle()
        server.channels.removeLast()
        server.revision = "rev-2"

        store.note(lineupRevision: "rev-2")
        scheduler.advance(by: 1)
        await settle()

        XCTAssertEqual(store.channels.map(\.id), ["one"])
    }

    func testAFailedReadOfANewLineupKeepsTheOldRevisionAndIsTriedAgain() async {
        await openGuide()
        await settle()
        server.failure = LiveTVFixtures.unreachable

        store.note(lineupRevision: "rev-2")
        scheduler.advance(by: 1)
        await waitForLineup { self.scheduler.hasTimer(after: LiveTVStore.lineupRetry) }
        // The lists are the old ones, so the revision they were read under
        // stays the held one: a later event naming rev-2 still reads as news.
        XCTAssertEqual(store.lineupRevision, "rev-1")
        XCTAssertTrue(LiveTVEventDecision.decide(
            LiveTVEvent(kind: .collectionsChanged, lineupRevision: "rev-2"),
            heldRevision: store.lineupRevision
        ).reloadLineup)

        server.failure = nil
        server.channels.removeLast()
        server.revision = "rev-2"
        scheduler.advance(by: LiveTVStore.lineupRetry + 1)
        await waitForLineup { self.store.lineupRevision == "rev-2" }

        XCTAssertEqual(store.lineupRevision, "rev-2")
        XCTAssertEqual(store.channels.map(\.id), ["one"])
    }

    // MARK: The window and the clock

    func testTheWindowFollowsTheClockUntilTheViewerBrowsesAway() async {
        await openGuide()
        await settle()
        let opened = try? XCTUnwrap(store.windowStart)

        // Left open, or in the background, for four hours.
        scheduler.sleep(for: 4 * 3600)
        store.followClock()
        await settle()

        XCTAssertEqual(store.windowStart, opened?.addingTimeInterval(4 * 3600))
        XCTAssertEqual(server.guideQueries.last?.start, store.windowStart)

        // Later: the viewer is browsing, and the window stays where they put it.
        store.shiftWindow(by: LiveTVGuideLoader.shift)
        await settle()
        let browsed = store.windowStart
        scheduler.sleep(for: 3600)
        store.followClock()
        XCTAssertEqual(store.windowStart, browsed)

        // Now: it follows again.
        store.showNow()
        XCTAssertEqual(store.windowStart, opened?.addingTimeInterval(5 * 3600))
        scheduler.sleep(for: 3600)
        store.followClock()
        XCTAssertEqual(store.windowStart, opened?.addingTimeInterval(6 * 3600))
    }

    func testTheClockLeavesTheWindowWhileTheViewerLooksAtAnotherTime() async {
        await openGuide()
        await settle()
        let opened = store.windowStart

        store.holdsGuideWindow = true
        scheduler.sleep(for: 3600)
        store.followClock()
        await settle()
        XCTAssertEqual(store.windowStart, opened)

        // Nothing in it is worth holding once all of it has aired.
        scheduler.sleep(for: LiveTVGuideLoader.window)
        store.followClock()
        XCTAssertEqual(store.windowStart, opened?.addingTimeInterval(3600 + LiveTVGuideLoader.window))
    }

    #if os(tvOS)
    func testAHeldWindowLetsGoOnceTheTimeTheViewerLookedAtHasCome() async {
        await openGuide()
        await settle()
        let opened = store.windowStart
        store.holdsGuideWindow = true
        store.tvPlace = TVLiveTVListingEntry(time: scheduler.now.addingTimeInterval(2 * 3600), wasAhead: true)

        scheduler.sleep(for: 3600)
        store.followClock()
        XCTAssertEqual(store.windowStart, opened)
        scheduler.sleep(for: 3600)
        store.followClock()
        XCTAssertEqual(store.windowStart, opened?.addingTimeInterval(2 * 3600))
    }
    #endif

    func testAWindowPlacedByAWrongDeviceClockMovesOnceTheServersTimeIsKnown() async {
        // This device's clock is five hours behind the server's.
        server.serverAhead = 5 * 3600

        await openGuide()
        await settle()
        await settle()

        XCTAssertEqual(
            store.windowStart,
            LiveTVGuideLoader.windowStart(now: scheduler.now.addingTimeInterval(5 * 3600))
        )
        XCTAssertEqual(store.guide?.start, store.windowStart)
    }

    // MARK: Access

    func testAccessIsReadAgainWhenTheLineupChangesAndWhenTheAppComesBack() async {
        await openGuide()
        await settle()
        XCTAssertEqual(server.capabilityRefreshes, 0)

        // A grant taken away changes the profile's lineup.
        store.handle(LiveTVEvent(kind: .collectionsChanged, lineupRevision: "rev-2"))
        XCTAssertEqual(server.capabilityRefreshes, 1)
        // An event that changes nothing for this profile asks nothing.
        store.handle(LiveTVEvent(kind: .collectionsChanged, lineupRevision: "rev-1"))
        XCTAssertEqual(server.capabilityRefreshes, 1)

        store.cameToFront()
        XCTAssertEqual(server.capabilityRefreshes, 2)
    }

    // MARK: Now and next for a player

    func testAPlayersChannelIsReadByItselfAndNotWithTheWholeGuide() async {
        store.watchChannel("two")
        await settle()

        XCTAssertEqual(server.onNowQueries, [LiveTVOnNowQuery(limit: 1, channelId: "two", upcoming: 5)])
        XCTAssertEqual(server.guideQueries, [])
        let found = store.nowAndNext(for: "two")
        XCTAssertEqual(found.now?.program?.id, "two-0")
        XCTAssertEqual(found.next?.program?.id, "two-1")
        XCTAssertNil(store.guide, "the guide's own window is not read or moved for a player")
        XCTAssertNil(store.windowStart)
    }

    func testAFailedReadOfAPlayersChannelIsTriedAgainAndAWithdrawnOneIsNot() async {
        // Something in front of the server answered. The channel is not gone.
        server.onNowFailure = APIv2Error.httpStatus(404)
        store.watchChannel("two")
        await settle()
        XCTAssertNil(store.nowAndNext(for: "two").now)

        server.onNowFailure = nil
        scheduler.advance(by: LiveTVOnNowRefresh.floor)
        await settle()
        XCTAssertEqual(store.nowAndNext(for: "two").now?.program?.id, "two-0")

        server.onNowFailure = LiveTVFixtures.notFound
        store.refreshWatchedChannel()
        scheduler.advance(by: 1)
        await settle()
        XCTAssertNil(store.nowAndNext(for: "two").now)
        let asked = server.onNowQueries.count
        scheduler.advance(by: LiveTVOnNowRefresh.idle)
        await settle()
        XCTAssertEqual(server.onNowQueries.count, asked)
    }

    func testAGuideReadAsksForSummaries() async {
        await openGuide()
        await settle()

        XCTAssertEqual(server.guideQueries.map(\.includeSummary), [true])
    }

    // MARK: The profile's zone outside the guide

    func testAPlayerKnowsTheProfilesZoneWithoutTheGuideOpen() async {
        server.settings = LiveTVSettings(timeZoneIsSet: true)
        await store.openLineup()
        store.watchChannel("two")
        await settle()

        XCTAssertEqual(store.displayTimeZone.identifier, "Europe/Berlin")
    }

    func testAZoneThisDeviceDoesNotKnowIsShownAtTheServersOffset() async {
        server.settings = LiveTVSettings(timeZoneIsSet: true)
        server.zone = "Mars/Olympus_Mons"
        server.utcOffsets = [LiveTVUTCOffset(from: LiveTVManualScheduler.epoch, utcOffsetSeconds: 19_800)]
        await store.openLineup()
        store.watchChannel("two")
        await settle()

        XCTAssertEqual(store.displayTimeZone.secondsFromGMT(), 19_800)

        // Without the offsets the device's zone is all there is.
        XCTAssertEqual(
            LiveTVTimeZone.display(guideZone: "Mars/Olympus_Mons", isSet: true, device: TimeZone(identifier: "Asia/Tokyo")!),
            TimeZone(identifier: "Asia/Tokyo")
        )
    }

    func testTheEndsTimeIsWrittenInTheZoneItIsGiven() {
        let now = Date(timeIntervalSince1970: 1_767_377_045) // 18:04:05 UTC
        let locale = Locale(identifier: "en_US")
        let berlin = PlayerEndTime.appending(
            to: "x", now: now, remaining: 3600, speed: 1, locale: locale, timeZone: TimeZone(identifier: "Europe/Berlin")!
        )
        let tokyo = PlayerEndTime.appending(
            to: "x", now: now, remaining: 3600, speed: 1, locale: locale, timeZone: TimeZone(identifier: "Asia/Tokyo")!
        )
        XCTAssertTrue(berlin.contains("8:04"), berlin)
        XCTAssertTrue(tokyo.contains("4:04"), tokyo)
    }

    // MARK: The events socket

    func testAProfileSwitchClosesTheOldSocketAndOpensOneForScreensThatStayUp() async {
        store.activate()
        await settle()
        XCTAssertEqual(server.sockets.count, 1)

        // The guide stays mounted through the switch (a sidebar root, a tab).
        store.reset()
        await settle()
        XCTAssertEqual(server.closedSockets, [0])
        XCTAssertEqual(server.sockets.count, 2)

        // The new socket's events reach the store.
        await openGuide()
        await settle()
        server.channels.removeLast()
        server.revision = "rev-2"
        server.sockets[1](LiveTVEvent(kind: .collectionsChanged, lineupRevision: "rev-2"))
        scheduler.advance(by: 1)
        await settle()
        XCTAssertEqual(store.channels.map(\.id), ["one"])

        // The screen that was up all along leaves: its one count closes it.
        store.deactivate()
        await settle()
        XCTAssertEqual(server.closedSockets, [0, 1])
    }

    func testAProfileSwitchWithNoScreenUpOpensNoSocket() async {
        store.activate()
        store.deactivate()
        await settle()

        store.reset()
        await settle()

        XCTAssertEqual(server.sockets.count, 1)
        XCTAssertEqual(server.closedSockets, [0])
    }

    // MARK: The wire

    func testAGuidePageAndATuneDecodeWithAndWithoutTheNewerMembers() throws {
        let decoder = HTTPClient.makeJSONDecoder()
        let page = """
        {"items":[],"lineup_revision":"r","start":"2026-03-28T23:00:00.000Z","end":"2026-03-29T03:00:00.000Z",
         "server_time":"2026-03-28T23:10:00.000Z","timezone":"Europe/Berlin",
         "utc_offsets":[{"from":"2026-03-28T23:00:00.000Z","utc_offset_seconds":3600},
                        {"from":"2026-03-29T01:00:00.000Z","utc_offset_seconds":7200}]}
        """
        XCTAssertEqual(try decoder.decode(LiveTVGuidePage.self, from: Data(page.utf8)).utcOffsets?.map(\.utcOffsetSeconds), [3600, 7200])
        let older = """
        {"items":[],"lineup_revision":"r","start":"2026-03-28T23:00:00.000Z","end":"2026-03-29T03:00:00.000Z",
         "server_time":"2026-03-28T23:10:00.000Z","timezone":"UTC"}
        """
        XCTAssertNil(try decoder.decode(LiveTVGuidePage.self, from: Data(older.utf8)).utcOffsets)

        let tune = """
        {"status":"on_air","server_time":"2026-01-02T18:04:05.000Z","lineup_revision":"r","file_id":"4217",
         "media_item_id":"episode:the-long-voyage-s02e05","start_position_seconds":2045,
         "slot_end_at":"2026-01-02T18:30:00.000Z",
         "program":{"id":"prog-1","channel_id":"ch-000","start_at":"2026-01-02T17:30:00.000Z",
                    "end_at":"2026-01-02T18:30:00.000Z","title":"The Long Voyage"}}
        """
        let decoded = try decoder.decode(LiveTVTune.self, from: Data(tune.utf8))
        XCTAssertEqual(LiveTVOnAir(answer: decoded, receivedAt: Date())?.mediaItemId, "episode:the-long-voyage-s02e05")
    }

    func testWatchedStationAdvancesAcrossClipsWithoutPollingOrUsingGuideBlocks() async throws {
        let start = scheduler.now
        let channel = server.channels[0]
        let slots = (0...3).map { index in
            LiveTVOnNowSlot(program: LiveTVFixtures.program(
                "clip-\(index)", channelId: channel.id, start: start.addingTimeInterval(Double(index) * 10),
                end: start.addingTimeInterval(Double(index + 1) * 10)
            ))
        }
        var queries: [LiveTVOnNowQuery] = []
        var service = server.service
        service.onNowPage = { query in
            queries.append(query)
            let item = LiveTVOnNowItem(channel: channel, now: slots[0], next: slots[1], upcoming: Array(slots.dropFirst()))
            return LiveTVOnNowPage(items: [item], lineupRevision: "rev-1", serverTime: start, timezone: "UTC")
        }
        let player = LiveTVStore(service: service, scheduler: scheduler)
        player.showGuide()
        await waitForLineup { player.guide != nil }
        player.watchChannel(channel.id)
        await waitForLineup { player.nowAndNext(for: channel.id).now?.program?.id == "clip-0" }
        XCTAssertEqual(queries, [LiveTVOnNowQuery(limit: 1, channelId: channel.id, upcoming: 5)])
        scheduler.advance(by: 10)
        let pair = player.nowAndNext(for: channel.id)
        XCTAssertEqual(pair.now?.program?.id, "clip-1")
        XCTAssertEqual(pair.next?.program?.id, "clip-2")
        let selected = try XCTUnwrap(pair.now)
        XCTAssertEqual(player.nextBlock(after: selected, at: scheduler.now)?.program?.id, "clip-2")
        player.watchedProgramChanged()
        scheduler.advance(by: 10)
        XCTAssertEqual(player.nowAndNext(for: channel.id).next?.program?.id, "clip-3")
        player.watchChannel(nil)
        scheduler.advance(by: 60)
        await settle()
        XCTAssertEqual(queries.count, 1)
    }

    func testDetailsRespectMissingNextAndRejectAnUnrelatedFutureGuide() async throws {
        var service = server.service
        let channel = server.channels[0]
        let now = scheduler.now
        let start = LiveTVGuideLoader.windowStart(now: now)
        let current = LiveTVFixtures.program("one-0", channelId: channel.id, start: start, end: start.addingTimeInterval(3600))
        service.onNowPage = { _ in
            let item = LiveTVOnNowItem(channel: channel, now: LiveTVOnNowSlot(program: current))
            return LiveTVOnNowPage(items: [item], lineupRevision: "rev-1", serverTime: now, timezone: "UTC")
        }
        let player = LiveTVStore(service: service, scheduler: scheduler)
        player.showGuide()
        await waitForLineup { player.guide != nil }
        let selected = try XCTUnwrap(player.nowAndNext(for: channel.id).now)
        XCTAssertEqual(player.nextBlock(after: selected, at: now)?.program?.id, "one-1")
        player.watchChannel(channel.id)
        await waitForLineup { player.currentItem(for: channel.id, at: now) != nil }
        XCTAssertNil(player.nextBlock(after: selected, at: now))
        XCTAssertNil(player.nowAndNext(for: channel.id).next)
        player.watchChannel(nil)
        player.shiftWindow(by: LiveTVGuideLoader.shift * 2)
        await waitForLineup { (player.guide?.start ?? now) > now }
        XCTAssertNil(player.nextBlock(after: selected, at: now))
    }

    func testAGapKeepsItsGuideBlockAndNamesTheNextSlot() async {
        var service = server.service
        let channel = server.channels[0]
        let now = scheduler.now
        let later = LiveTVFixtures.program("later", channelId: channel.id, start: now.addingTimeInterval(30),
                                           end: now.addingTimeInterval(300))
        service.onNowPage = { _ in
            let item = LiveTVOnNowItem(channel: channel, next: LiveTVOnNowSlot(program: later))
            return LiveTVOnNowPage(items: [item], lineupRevision: "rev-1", serverTime: now, timezone: "UTC")
        }
        service.guidePage = { query in
            let gap = LiveTVGuideCell(startAt: query.start, endAt: query.end, status: "unavailable")
            return LiveTVGuidePage(items: [LiveTVGuideRow(channel: channel, cells: [gap])], lineupRevision: "rev-1",
                                   start: query.start, end: query.end, serverTime: now, timezone: "UTC")
        }
        let player = LiveTVStore(service: service, scheduler: scheduler)
        player.showGuide()
        await waitForLineup { player.guide != nil }
        player.watchChannel(channel.id)
        await waitForLineup { player.nowAndNext(for: channel.id).next?.program?.id == "later" }
        XCTAssertEqual(player.nowAndNext(for: channel.id).now?.hasListing, false)
        player.reset()
    }

    func testStaleHiddenOnNowGapDoesNotHideARefreshedGuideProgram() async {
        var service = server.service
        let channel = server.channels[0]
        let now = scheduler.now
        service.onNowPage = { _ in
            LiveTVOnNowPage(items: [LiveTVOnNowItem(channel: channel)],
                            lineupRevision: "rev-1", serverTime: now, timezone: "UTC")
        }
        let player = LiveTVStore(service: service, scheduler: scheduler)
        player.showOnNow()
        await waitForLineup { player.onNow != nil }
        player.showGuide()
        await waitForLineup { player.guide != nil }
        player.handle(LiveTVEvent(kind: .guideChanged, lineupRevision: "rev-1"))
        scheduler.advance(by: 1)
        await waitForLineup { self.server.guideQueries.count >= 2 }
        XCTAssertEqual(player.nowAndNext(for: channel.id).now?.program?.id, "one-0")
    }

    /// Opens the Full Guide as its screens do.
    private func openGuide() async {
        await store.openLineup()
        store.showGuide()
    }

    /// Lets the store's own reload tasks run to their end.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(20))
    }
}
