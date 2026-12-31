import AetherEngine
import AVFoundation
import UIKit
import XCTest
@testable import Silo

/// Which playback facts reach the buffering controller as a stall, and which
/// as one of the spec's exclusions (seek, pause, end, reload, outage).
final class BufferingSignalMapperTests: XCTestCase {
    private typealias Transport = AetherPlaybackController.NativeTransport
    private typealias Snapshot = BufferingSignalMapper.Snapshot

    private static let avPlaying = Transport(status: .playing, waitingReason: nil)
    private static let avPaused = Transport(status: .paused, waitingReason: nil)
    private static func avWaiting(_ reason: AVPlayer.WaitingReason?) -> Transport {
        Transport(status: .waitingToPlayAtSpecifiedRate, waitingReason: reason)
    }

    /// Playing on the software route unless a case says otherwise.
    private static func snapshot(
        load: Bool = true,
        play: Bool = true,
        phase: PlaybackPhase = .playing,
        buffering: Bool = false,
        native: Transport? = nil,
        seek: Bool = false,
        reload: Bool = false,
        end: Bool = false,
        trouble: Bool = false,
        bufferedMs: Int? = nil,
        frozen: Bool = false,
        silent: Bool = false,
        metered: Bool = false
    ) -> Snapshot {
        Snapshot(
            hasActiveLoad: load, wantsToPlay: play, phase: phase, engineBuffering: buffering,
            nativeTransport: native, seekInFlight: seek, reloadInProgress: reload, reachedEnd: end,
            connectionTrouble: trouble, bufferedAheadMs: bufferedMs, playheadFrozen: frozen,
            upstreamSilent: silent, readerMetered: metered
        )
    }

    func testEachStateMapsToItsControllerCall() {
        let cases: [(String, Snapshot, [BufferingSignalMapper.Call])] = [
            ("no load, viewer playing", Self.snapshot(load: false), [.waiting(.reload)]),
            ("no load, viewer paused", Self.snapshot(load: false, play: false), [.paused]),
            ("end of media", Self.snapshot(native: Self.avPlaying, end: true), [.ended]),
            ("ended phase", Self.snapshot(phase: .ended), [.ended]),
            ("end of media, viewer paused", Self.snapshot(play: false, end: true), [.ended]),
            ("viewer paused while starved",
             Self.snapshot(play: false, phase: .rebuffering, native: Self.avWaiting(.toMinimizeStalls)), [.paused]),
            ("seek in flight", Self.snapshot(native: Self.avWaiting(.toMinimizeStalls), seek: true), [.waiting(.seek)]),
            ("seeking phase", Self.snapshot(phase: .seeking), [.waiting(.seek)]),
            ("no item to play", Self.snapshot(phase: .loading, native: Self.avWaiting(.noItemToPlay)), [.waiting(.reload)]),
            ("same-plan reload starting",
             Self.snapshot(phase: .loading, native: Self.avWaiting(.toMinimizeStalls), reload: true), [.waiting(.reload)]),
            ("reload under a transport still playing", Self.snapshot(native: Self.avPlaying, reload: true), [.playing]),
            ("coordinated playback",
             Self.snapshot(native: Self.avWaiting(.waitingForCoordinatedPlayback)), [.waiting(.pause)]),
            ("interstitial", Self.snapshot(native: Self.avWaiting(.interstitialEvent)), [.waiting(.pause)]),
            ("AVPlayer playing", Self.snapshot(native: Self.avPlaying), [.playing]),
            ("software playing", Self.snapshot(), [.playing]),
            ("software playing but buffering", Self.snapshot(buffering: true), [.waiting(.network)]),
            ("minimizing stalls", Self.snapshot(native: Self.avWaiting(.toMinimizeStalls)), [.waiting(.network)]),
            ("evaluating buffering rate",
             Self.snapshot(native: Self.avWaiting(.evaluatingBufferingRate)), [.waiting(.network)]),
            ("waiting with no reason", Self.snapshot(native: Self.avWaiting(nil)), [.waiting(.network)]),
            ("rebuffering", Self.snapshot(phase: .rebuffering), [.waiting(.network)]),
            ("new plan starting", Self.snapshot(phase: .loading), [.waiting(.network)]),
            ("new plan starting before AVPlayer rolls",
             Self.snapshot(phase: .loading, native: Self.avPaused), [.waiting(.network)]),
            ("AVPlayer paused under play intent", Self.snapshot(phase: .paused, native: Self.avPaused), [.stopped]),
            ("idle", Self.snapshot(phase: .idle), [.stopped]),
            ("error", Self.snapshot(phase: .error("failed")), [.stopped]),
            // Media requests failing: trouble first, then the wait it explains.
            ("source stalled",
             Self.snapshot(phase: .stalled(reconnecting: true)), [.transportTroubleChanged(true), .waiting(.network)]),
            ("source stalled, playing from buffer",
             Self.snapshot(phase: .stalled(reconnecting: false), native: Self.avPlaying),
             [.transportTroubleChanged(true), .playing]),
            // A metered reader's own reconnects while its bytes keep coming
            // are a slow link; its silence is the outage.
            ("metered reader reconnecting while it receives",
             Self.snapshot(phase: .stalled(reconnecting: true), native: Self.avWaiting(.toMinimizeStalls), metered: true),
             [.waiting(.network)]),
            ("metered reader reconnecting, silent",
             Self.snapshot(phase: .stalled(reconnecting: true), native: Self.avWaiting(.toMinimizeStalls),
                           silent: true, metered: true),
             [.transportTroubleChanged(true), .waiting(.network)]),
            ("reconnecting",
             Self.snapshot(native: Self.avWaiting(.toMinimizeStalls), trouble: true),
             [.transportTroubleChanged(true), .waiting(.network)]),
        ]
        for (name, snapshot, expected) in cases {
            var mapper = BufferingSignalMapper()
            XCTAssertEqual(mapper.update(snapshot), expected, name)
        }
    }

    func testARepeatedStateIsReportedOnce() {
        var mapper = BufferingSignalMapper()
        let starved = Self.snapshot(native: Self.avWaiting(.toMinimizeStalls))
        XCTAssertEqual(mapper.update(starved), [.waiting(.network)])
        XCTAssertEqual(mapper.update(starved), [])
        // Another fact behind the same state changes nothing either.
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .rebuffering)), [])
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying)), [.playing])
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying)), [])
    }

    func testTroubleIsReportedBeforeTheMediaCallAndOnlyWhenItChanges() {
        var mapper = BufferingSignalMapper()
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying)), [.playing])
        XCTAssertEqual(
            mapper.update(Self.snapshot(native: Self.avWaiting(.toMinimizeStalls), trouble: true)),
            [.transportTroubleChanged(true), .waiting(.network)]
        )
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .stalled(reconnecting: true), trouble: true)), [])
        XCTAssertEqual(
            mapper.update(Self.snapshot(native: Self.avWaiting(.toMinimizeStalls))),
            [],
            "the outage lasts until media data arrives"
        )
        XCTAssertEqual(
            mapper.update(Self.snapshot(native: Self.avWaiting(.toMinimizeStalls), bufferedMs: 500)),
            [.transportTroubleChanged(false)],
            "data arrived: the stall goes on, now timed by the controller"
        )
        XCTAssertEqual(
            mapper.update(Self.snapshot(native: Self.avPlaying, trouble: true)),
            [.transportTroubleChanged(true), .playing]
        )
        XCTAssertEqual(
            mapper.update(Self.snapshot(native: Self.avPlaying)),
            [.transportTroubleChanged(false)],
            "playback running ends it too"
        )
    }

    /// A reconnect or a device back online does not end an outage on its own:
    /// only media data arriving or playback running does, after a seek too.
    func testAnOutageEndsOnlyWhenDataArrives() {
        var mapper = BufferingSignalMapper()
        let starved = { (ms: Int?) in Self.snapshot(native: Self.avWaiting(.toMinimizeStalls), bufferedMs: ms) }
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying)), [.playing])
        XCTAssertEqual(
            mapper.update(Self.snapshot(native: Self.avWaiting(.toMinimizeStalls), trouble: true, bufferedMs: 800)),
            [.transportTroubleChanged(true), .waiting(.network)]
        )
        XCTAssertEqual(mapper.update(starved(800)), [], "no new data")
        XCTAssertTrue(mapper.outageAwaitsData)
        XCTAssertEqual(mapper.update(starved(0)), [], "a seek lowered it")
        XCTAssertEqual(mapper.update(starved(400)), [.transportTroubleChanged(false)])
        XCTAssertFalse(mapper.outageAwaitsData)
    }

    /// A failed media request starts an outage that no timer ends: only media
    /// data arriving or playback running does.
    func testAFailedMediaRequestStartsAnOutageThatDataEnds() {
        var mapper = BufferingSignalMapper()
        let starved = { (ms: Int) in Self.snapshot(native: Self.avWaiting(.toMinimizeStalls), bufferedMs: ms) }
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying)), [.playing])
        mapper.noteMediaRequestFailed()
        XCTAssertEqual(mapper.update(starved(300)), [.transportTroubleChanged(true), .waiting(.network)])
        XCTAssertEqual(mapper.update(starved(300)), [], "still no data")
        XCTAssertEqual(mapper.update(starved(900)), [.transportTroubleChanged(false)])

        mapper.noteMediaRequestFailed()
        XCTAssertEqual(mapper.update(starved(900)), [.transportTroubleChanged(true)])
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying)), [.transportTroubleChanged(false), .playing])
    }

    /// Direct play reads the origin through the engine's reader. A wait while
    /// the reader has received nothing for `OUTAGE_NO_DATA_MS` is an outage,
    /// at once for a wait that begins that silent, and bytes reaching the
    /// reader end it. A wait while it keeps receiving, however slowly, is a
    /// stall, as is anything AVPlayer says about its hop to the engine.
    func testASilentOriginIsAnOutageOnlyWhileWaiting() {
        var mapper = BufferingSignalMapper()
        let starved = { (silent: Bool) in Self.snapshot(native: Self.avWaiting(.toMinimizeStalls), silent: silent) }
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying, silent: true)), [.playing],
                       "a reader parked on a full buffer")
        XCTAssertEqual(mapper.update(starved(true)), [.transportTroubleChanged(true), .waiting(.network)])
        XCTAssertEqual(mapper.update(starved(true)), [])
        mapper.noteMediaDataArrived()
        XCTAssertEqual(mapper.update(starved(false)), [.transportTroubleChanged(false)])
        XCTAssertEqual(mapper.update(starved(false)), [], "a slow origin that keeps sending")
        XCTAssertEqual(mapper.update(starved(true)), [.transportTroubleChanged(true)], "silent mid-wait")
        mapper.noteMediaDataArrived()
        XCTAssertEqual(mapper.update(starved(false)), [.transportTroubleChanged(false)])
    }

    /// The reader's 1 Hz ticks: a plan's rate over the ticks that received,
    /// silence counted from the last byte, and what the rate leaves out.
    func testTheUpstreamMeterTimesTheOriginsBytes() {
        var meter = UpstreamReadMeter()
        meter.planAdopted(networkKey: "wifi")
        XCTAssertFalse(meter.isSilent(atMs: 60_000), "no reader yet")
        meter.note(totalBytes: 1_000_000, atMs: 0, networkKey: "wifi")
        XCTAssertTrue(meter.note(totalBytes: 2_250_000, atMs: 500, networkKey: "wifi"))
        XCTAssertNil(meter.throughputKbps, "under a second receiving")
        meter.note(totalBytes: 4_750_000, atMs: 1_500, networkKey: "wifi")
        XCTAssertFalse(meter.note(totalBytes: 4_750_000, atMs: 2_500, networkKey: "wifi"), "parked")
        XCTAssertEqual(meter.throughputKbps, 20_000, "3.75 MB over the 1.5 s that received")
        XCTAssertFalse(meter.isSilent(atMs: 5_499))
        XCTAssertTrue(meter.isSilent(atMs: 5_500))

        XCTAssertTrue(meter.note(totalBytes: 9_000_000, atMs: 3_500, networkKey: "wifi", counts: false))
        XCTAssertEqual(meter.throughputKbps, 20_000, "a replacement's loading is not this plan's")
        XCTAssertFalse(meter.isSilent(atMs: 7_499))
        meter.note(totalBytes: 500_000, atMs: 4_500, networkKey: "wifi")
        XCTAssertEqual(meter.throughputKbps, 20_000, "a new reader starts a new count")
        meter.note(totalBytes: nil, atMs: 5_500, networkKey: "wifi")
        XCTAssertFalse(meter.isSilent(atMs: 60_000), "the reader is gone")

        meter.note(totalBytes: 600_000, atMs: 6_500, networkKey: "cellular")
        XCTAssertNil(meter.throughputKbps, "the network changed under the plan")
        meter.planAdopted(networkKey: "cellular")
        XCTAssertNil(meter.throughputKbps, "a new plan's books")

        // A parked tick that arrives late, then one that arrives early: the
        // early tick's second of bytes is charged the late interval.
        var late = UpstreamReadMeter()
        late.planAdopted(networkKey: "wifi")
        late.note(totalBytes: 0, atMs: 0, networkKey: "wifi")
        late.note(totalBytes: 1_000_000, atMs: 1_000, networkKey: "wifi")
        late.note(totalBytes: 1_000_000, atMs: 2_800, networkKey: "wifi")
        late.note(totalBytes: 2_000_000, atMs: 3_000, networkKey: "wifi")
        XCTAssertEqual(late.throughputKbps, 5_714, "2 MB over 1 s and 1.8 s, not 1.2 s")
        late.note(totalBytes: 12_000_000, atMs: 13_000, networkKey: "wifi")
        late.note(totalBytes: 13_000_000, atMs: 14_000, networkKey: "wifi")
        XCTAssertEqual(late.throughputKbps, 6_315, "a tick after a gap is left out and charges nothing on")

        // A second reader of the file (an embedded subtitle's prefetch) may
        // share the link: the counted reader's share would read low.
        var shared = UpstreamReadMeter()
        shared.planAdopted(networkKey: "wifi")
        shared.note(totalBytes: 0, atMs: 0, networkKey: "wifi", shared: true)
        XCTAssertTrue(shared.note(totalBytes: 500_000, atMs: 1_000, networkKey: "wifi", shared: true))
        shared.note(totalBytes: 1_000_000, atMs: 2_000, networkKey: "wifi")
        XCTAssertNil(shared.throughputKbps, "it may have shared the tick after it stopped too")
        XCTAssertEqual(shared.arrivalLowerBoundKbps, 4_000, "every tick counts toward the evidence-only bound")
        shared.note(totalBytes: 2_000_000, atMs: 3_000, networkKey: "wifi")
        XCTAssertEqual(shared.throughputKbps, 8_000, "1 MB over the one second the reader had alone")
        XCTAssertEqual(shared.arrivalLowerBoundKbps, 5_333)

        // The device's receive count takes in both readers: over shared
        // ticks it is what the link delivered (bedroom Apple TV, 5 Mbps).
        var link = UpstreamReadMeter()
        link.planAdopted(networkKey: "wifi")
        link.note(totalBytes: 0, atMs: 0, networkKey: "wifi", shared: true, deviceBytes: 0)
        link.note(totalBytes: 200_000, atMs: 1_000, networkKey: "wifi", shared: true, deviceBytes: 600_000)
        link.note(totalBytes: 400_000, atMs: 2_000, networkKey: "wifi", shared: true, deviceBytes: 1_200_000)
        link.note(totalBytes: 600_000, atMs: 3_000, networkKey: "wifi", shared: true)
        XCTAssertNil(link.throughputKbps)
        XCTAssertEqual(link.arrivalLowerBoundKbps, 1_600, "the counted reader's share")
        XCTAssertEqual(link.linkThroughputKbps, 4_800, "1.2 MB over 2 s; a tick without a count stays out")
        var broken = UpstreamReadMeter()
        broken.planAdopted(networkKey: "wifi")
        broken.note(totalBytes: 0, atMs: 0, networkKey: "wifi", shared: true, deviceBytes: 0)
        broken.note(totalBytes: 1_000_000, atMs: 1_000, networkKey: "wifi", shared: true, deviceBytes: 0)
        XCTAssertNil(broken.linkThroughputKbps, "a count below the reader's own is no count")

        var counter = InterfaceReceiveCounter()
        XCTAssertEqual(counter.advance(["en0": 4_294_967_000]), 0)
        XCTAssertEqual(counter.advance(["en0": 704, "en1": 10]), 1_000, "en0 wrapped; en1 counts from its next read")
        XCTAssertNil(counter.advance([:]))
    }

    /// Once the buffer is full, the reader fetches a segment and waits, for
    /// the rest of the film. Those ticks would pull the rate down the longer it
    /// plays, whether they come every few seconds or, on a film of a high
    /// bitrate, without a tick between them that saw nothing. What they say
    /// about the link before a seek is no evidence after it either.
    func testAFullBufferLeavesTheMeasuredRateAlone() {
        for secondsApart in [4, 1] {
            var (meter, total) = Self.meterWithAFullBuffer(untilSecond: 125, secondsApart: secondsApart)
            XCTAssertEqual(meter.throughputKbps, 80_000, "a burst every \(secondsApart) s")
            XCTAssertEqual(meter.headroomKbps(cleanPlayedMs: 120_000), 80_000, "a burst every \(secondsApart) s")
            XCTAssertFalse(meter.isSilent(atMs: 125_000))

            // A seek empties the buffer. The tick it began in still waited,
            // and two seconds after it are no evidence yet.
            for second in 126...128 {
                total += 5_000_000
                meter.note(totalBytes: total, atMs: second * 1_000, networkKey: "wifi")
                XCTAssertNil(meter.planArrivalKbps, "second \(second)")
                XCTAssertNil(meter.linkThroughputKbps, "second \(second)")
                XCTAssertNil(meter.arrivalLowerBoundKbps, "second \(second)")
            }
            total += 5_000_000
            meter.note(totalBytes: total, atMs: 129_000, networkKey: "wifi")
            XCTAssertEqual(meter.planArrivalKbps, 40_000)
            XCTAssertEqual(meter.linkThroughputKbps, 40_000)
            XCTAssertEqual(meter.arrivalLowerBoundKbps, 40_000)
            XCTAssertEqual(meter.throughputKbps, 62_857, "55 MB over 7 s")

            meter.planAdopted(networkKey: "wifi")
            XCTAssertNil(meter.arrivalLowerBoundKbps, "a new plan's books")
            meter.note(totalBytes: total + 1_000_000, atMs: 130_000, networkKey: "wifi")
            XCTAssertEqual(meter.planArrivalKbps, 8_000, "one second is enough before a buffer was full")
        }
    }

    /// A buffer limited in bytes is full at a few seconds or at minutes, so
    /// the seconds ahead do not show it. The engine's running wait does, also
    /// when the wait began and ended between two ticks.
    func testTheEnginesWaitSaysWhenTheBufferWasFull() {
        var meter = UpstreamReadMeter()
        var (total, waited): (Int64, Double) = (0, 0)
        meter.planAdopted(networkKey: "wifi")
        meter.note(totalBytes: 0, atMs: 0, networkKey: "wifi", fullWaitSeconds: 0)
        for second in 1...4 {
            total += 10_000_000
            meter.note(totalBytes: total, atMs: second * 1_000, networkKey: "wifi", bufferIsFull: true, fullWaitSeconds: 0)
        }
        XCTAssertEqual(meter.throughputKbps, 80_000, "the engine says there was room")
        for second in 5...120 {
            total += 1_600_000
            waited += 0.1
            meter.note(totalBytes: total, atMs: second * 1_000, networkKey: "wifi", fullWaitSeconds: waited)
        }
        XCTAssertEqual(meter.throughputKbps, 80_000, "a film of 13 Mbps does not make a link of 13 Mbps")
        XCTAssertNil(meter.arrivalLowerBoundKbps)

        // The link turns slow: the reader no longer waits, and that is evidence.
        for second in 121...124 {
            total += 1_000_000
            meter.note(totalBytes: total, atMs: second * 1_000, networkKey: "wifi", fullWaitSeconds: waited)
        }
        XCTAssertEqual(meter.arrivalLowerBoundKbps, 8_000)

        // A new load counts its wait from 0.
        meter.planAdopted(networkKey: "wifi")
        meter.note(totalBytes: 0, atMs: 125_000, networkKey: "wifi", fullWaitSeconds: 0)
        for second in 126...127 {
            meter.note(totalBytes: Int64(second - 125) * 2_500_000, atMs: second * 1_000, networkKey: "wifi", fullWaitSeconds: 0)
        }
        XCTAssertEqual(meter.throughputKbps, 20_000)
    }

    func testFullBufferTicksCannotEstablishOrRaiseHeadroom() {
        for bytesPerBurst: Int64 in [100_000, 4_000_000] {
            var (meter, total) = Self.meterWithAFullBuffer(untilSecond: 60, secondsApart: 4)
            meter.resetRecovery()
            // Eight transfers seen in 120 seconds, with no segment timing.
            for second in 61...180 {
                if second % 15 == 0 { total += bytesPerBurst }
                meter.note(totalBytes: total, atMs: second * 1_000, networkKey: "wifi", bufferIsFull: true)
            }
            XCTAssertNil(meter.headroomKbps(cleanPlayedMs: 120_000))
            XCTAssertEqual(meter.throughputKbps, 80_000)

            // A seek leaves room again. The full-buffer ticks must not
            // inflate the slower rate measured while refilling.
            for second in 181...183 {
                total += 1_000_000
                meter.note(totalBytes: total, atMs: second * 1_000, networkKey: "wifi")
            }
            XCTAssertNil(meter.headroomKbps(cleanPlayedMs: 119_999))
            XCTAssertEqual(meter.headroomKbps(cleanPlayedMs: 120_000), 8_000)
        }
    }

    /// 80 Mbps for 5 s, then full, with 2 MB fetched at a time.
    private static func meterWithAFullBuffer(untilSecond end: Int, secondsApart: Int) -> (UpstreamReadMeter, Int64) {
        var meter = UpstreamReadMeter()
        var total: Int64 = 0
        meter.planAdopted(networkKey: "wifi")
        meter.note(totalBytes: 0, atMs: 0, networkKey: "wifi")
        for second in 1...end {
            total += second <= 5 ? 10_000_000 : second % secondsApart == 0 ? 2_000_000 : 0
            meter.note(totalBytes: total, atMs: second * 1_000, networkKey: "wifi", bufferIsFull: second >= 5)
        }
        return (meter, total)
    }

    /// Server HLS: the plan's share of the engine relay's running totals of
    /// media bytes and the time they spent arriving, each segment timed from
    /// its first byte to its last. Segments the server answered in bursts
    /// after waiting for its encoder add nothing to either. Each load has its
    /// own relay, counting from 0: a replacement's relay is the adopted
    /// plan's from its first byte, however the ticks fall around adoption,
    /// and never the playing plan's.
    func testTheRelayMeterTakesThePlansShareOfTheRelaysTotals() {
        typealias Totals = RelayPlanThroughput.Totals
        var meter = RelayPlanThroughput()
        meter.planAdopted(networkKey: "wifi")
        meter.note(Totals(load: 1, bytes: 0, receivingMs: 0), networkKey: "wifi")
        XCTAssertNil(meter.throughputKbps, "nothing timed")
        meter.note(Totals(load: 1, bytes: 2_500_000, receivingMs: 1_000), networkKey: "wifi")
        XCTAssertEqual(meter.throughputKbps, 20_000)
        meter.note(Totals(load: 1, bytes: 5_000_000, receivingMs: 2_000), networkKey: "wifi")
        XCTAssertEqual(meter.throughputKbps, 20_000)

        // A replacement loads on its own relay, which has already timed more
        // than the playing plan's had when its loading began.
        meter.note(Totals(load: 2, bytes: 6_000_000, receivingMs: 1_000), networkKey: "wifi", counts: false)
        XCTAssertEqual(meter.throughputKbps, 20_000, "a replacement's loading is not the playing plan's")
        meter.note(Totals(load: 2, bytes: 7_000_000, receivingMs: 2_000), networkKey: "wifi", counts: false)
        meter.planAdopted(networkKey: "wifi")
        XCTAssertNil(meter.throughputKbps, "a new plan's books")
        meter.note(Totals(load: 2, bytes: 9_000_000, receivingMs: 3_000), networkKey: "wifi")
        XCTAssertEqual(meter.throughputKbps, 24_000, "all of its relay's 9 MB over 3 s, none of the old relay's")

        meter.planAdopted(networkKey: "wifi")
        meter.note(Totals(load: 2, bytes: 10_000_000, receivingMs: 4_000), networkKey: "wifi")
        XCTAssertEqual(meter.throughputKbps, 8_000, "a plan on the same relay: 1 MB over the second since its last tick")
        // The engine rebuilds the relay within a load (a reload after the app
        // was in the background, an AirPlay route change), with a tick
        // without one between: the new relay counts from 0, here already past
        // the old one's totals.
        meter.note(nil, networkKey: "wifi")
        XCTAssertEqual(meter.throughputKbps, 8_000, "no relay adds nothing")
        meter.note(Totals(load: 2, bytes: 11_000_000, receivingMs: 5_000), networkKey: "wifi")
        XCTAssertEqual(meter.throughputKbps, 16_000, "all of the rebuilt relay's 11 MB over 5 s: 12 MB over 6 s")
        meter.note(Totals(load: 2, bytes: 12_000_000, receivingMs: 6_000), networkKey: "cellular")
        XCTAssertNil(meter.throughputKbps, "the network changed under the plan")
    }

    func testRelayAndUpstreamHeadroomResetOnStallsAndApplyBurstDiscount() {
        typealias Totals = RelayPlanThroughput.Totals
        var relay = RelayPlanThroughput()
        relay.planAdopted(networkKey: "wifi")
        // Pre-stall fast segments: 8 x 375 kB in 240 ms.
        relay.note(
            Totals(load: 1, bytes: 0, receivingMs: 0, segmentBytes: 3_000_000, segmentReceivingMs: 240, segmentCount: 8),
            networkKey: "wifi"
        )
        XCTAssertNil(relay.headroomKbps(cleanPlayedMs: 119_999))
        // 3_000_000 * 8 / 240 = 100_000 kbps raw -> 40_000 kbps at 0.4x discount.
        XCTAssertEqual(relay.headroomKbps(cleanPlayedMs: 120_000), 40_000)

        // Counted stall clears recovery totals while leaving full-plan throughput intact.
        relay.resetRecovery()
        XCTAssertNil(relay.headroomKbps(cleanPlayedMs: 120_000))
        // The first tick after the restart may hold what arrived before it.
        relay.note(
            Totals(load: 1, bytes: 0, receivingMs: 0, segmentBytes: 4_000_000, segmentReceivingMs: 320, segmentCount: 12),
            networkKey: "wifi"
        )
        XCTAssertNil(relay.headroomKbps(cleanPlayedMs: 120_000), "the tick that crosses the restart stays out")
        // 8 new post-stall segments at 20 Mbps raw -> 8_000 kbps discounted.
        relay.note(
            Totals(load: 1, bytes: 0, receivingMs: 0, segmentBytes: 7_000_000, segmentReceivingMs: 1_520, segmentCount: 20),
            networkKey: "wifi"
        )
        XCTAssertEqual(relay.headroomKbps(cleanPlayedMs: 120_000), 8_000)

        var upstream = UpstreamReadMeter()
        upstream.planAdopted(networkKey: "wifi")
        upstream.note(totalBytes: 0, atMs: 0, networkKey: "wifi")
        upstream.note(totalBytes: 10_000_000, atMs: 1_000, networkKey: "wifi") // 80 Mbps pre-stall
        upstream.resetRecovery()
        upstream.note(totalBytes: 11_000_000, atMs: 2_000, networkKey: "wifi") // crosses the restart
        upstream.note(totalBytes: 12_000_000, atMs: 3_000, networkKey: "wifi") // 8 Mbps post-stall
        XCTAssertEqual(upstream.throughputKbps, 32_000)
        XCTAssertEqual(upstream.headroomKbps(cleanPlayedMs: 120_000), 8_000)
    }

    /// The tick after a restart of the clean window may carry bytes that
    /// arrived before it, such as a burst just before a pause: they stay out
    /// of headroom and in the plan's own rate.
    func testTheTickThatCrossesACleanRestartStaysOutOfHeadroom() {
        var upstream = UpstreamReadMeter()
        upstream.planAdopted(networkKey: "wifi")
        upstream.note(totalBytes: 0, atMs: 0, networkKey: "wifi")
        upstream.resetRecovery() // a pause at 500 ms, after 10 MB arrived
        upstream.note(totalBytes: 10_000_000, atMs: 1_000, networkKey: "wifi")
        XCTAssertEqual(upstream.throughputKbps, 80_000)
        XCTAssertNil(upstream.headroomKbps(cleanPlayedMs: 120_000))

        var relay = RelayPlanThroughput()
        relay.planAdopted(networkKey: "wifi")
        relay.note(.init(load: 1, bytes: 0, receivingMs: 0), networkKey: "wifi")
        relay.resetRecovery()
        relay.note(
            .init(load: 1, bytes: 0, receivingMs: 0, segmentBytes: 2_000_000, segmentReceivingMs: 400, segmentCount: 8),
            networkKey: "wifi"
        )
        XCTAssertNil(relay.headroomKbps(cleanPlayedMs: 120_000))
    }

    /// Reaching the end of the media stops playback as a pause does, but the
    /// clean window and the headroom meters keep what it played: the summary
    /// the plan sends before the next item starts (autoplay, Up Next) still
    /// carries its clean playing time and headroom, also when AVPlayer pauses
    /// at the end of its item before the end is reported. A viewer's pause
    /// restarts both. The calls go to the controller as the player sends them.
    @MainActor
    func testReachingTheEndKeepsTheCleanWindowAndItsHeadroom() {
        let clock = ManualBufferingQualityClock()
        let controller = BufferingQualityController(clock: clock)
        var relay = RelayPlanThroughput()
        controller.onCleanWindowRestart = { relay.resetRecovery() }
        var mapper = BufferingSignalMapper()
        func update(_ snapshot: Snapshot) {
            for call in mapper.update(snapshot) {
                switch call {
                case .transportTroubleChanged(let trouble): controller.transportTroubleChanged(trouble)
                case .playing: controller.playing()
                case .waiting(let cause): controller.waiting(cause: cause)
                case .paused: controller.paused(by: .viewer)
                case .stopped: controller.paused(by: .player)
                case .ended: controller.paused(by: .end)
                }
            }
        }
        var load: UInt64 = 0
        func playTwoMinutesAndTen() {
            load += 1
            controller.planAdopted(.init(
                id: "p\(load)", deliveredKbps: 8_000, quality: "auto", availableQualities: [],
                qualityReductionUnavailable: false
            ))
            relay.planAdopted(networkKey: "wifi")
            mapper.planAdopted()
            update(Self.snapshot(native: Self.avPlaying))
            // 8 completed segments, 2 MB over 400 ms of union time.
            relay.note(
                .init(load: load, bytes: 0, receivingMs: 0, segmentBytes: 2_000_000, segmentReceivingMs: 400,
                      segmentCount: 8),
                networkKey: "wifi"
            )
            clock.advance(to: clock.nowMs + 130_000)
        }
        func assertKeepsItsWindow(_ message: String, line: UInt = #line) {
            let summary = controller.runningSummary
            XCTAssertEqual(summary?.cleanPlayedMs, 130_000, message, line: line)
            XCTAssertEqual(relay.headroomKbps(cleanPlayedMs: summary?.cleanPlayedMs ?? 0), 16_000,
                           "0.4 x 40 Mbps: \(message)", line: line)
        }

        playTwoMinutesAndTen()
        update(Self.snapshot(native: Self.avPlaying, end: true))
        assertKeepsItsWindow("the end reported at once")

        playTwoMinutesAndTen()
        update(Self.snapshot(native: Self.avPaused))
        update(Self.snapshot(play: false, native: Self.avPaused, end: true))
        assertKeepsItsWindow("AVPlayer paused at the end of its item first")

        playTwoMinutesAndTen()
        update(Self.snapshot(play: false, native: Self.avPaused))
        XCTAssertEqual(controller.runningSummary?.cleanPlayedMs, 0, "the viewer paused")
        XCTAssertNil(relay.headroomKbps(cleanPlayedMs: 130_000), "the meters restarted with the window")

        // The viewer pausing after the player stopped on its own still
        // restarts the window at once.
        playTwoMinutesAndTen()
        update(Self.snapshot(native: Self.avPaused))
        XCTAssertEqual(controller.runningSummary?.cleanPlayedMs, 130_000, "a stop of the player's own")
        XCTAssertEqual(relay.headroomKbps(cleanPlayedMs: 130_000), 16_000)
        update(Self.snapshot(play: false, native: Self.avPaused))
        XCTAssertEqual(controller.runningSummary?.cleanPlayedMs, 0, "then the viewer paused")
        XCTAssertNil(relay.headroomKbps(cleanPlayedMs: 130_000))
    }

    /// Segment headroom needs 8 completed segments and at least 100 ms of
    /// union receiving time across them, never a shorter time floored up,
    /// and reads floor(0.4 x bytes x 8 / ms).
    func testSegmentHeadroomNeedsEightSegmentsOverATenthOfASecond() {
        func headroom(bytes: Int64, ms: Int64, count: Int64) -> Int? {
            var relay = RelayPlanThroughput()
            relay.planAdopted(networkKey: "wifi")
            relay.note(
                .init(load: 1, bytes: 0, receivingMs: 0, segmentBytes: bytes, segmentReceivingMs: ms, segmentCount: count),
                networkKey: "wifi"
            )
            return relay.headroomKbps(cleanPlayedMs: 120_000)
        }
        XCTAssertNil(headroom(bytes: 2_000_000, ms: 99, count: 8), "under 100 ms of union time")
        XCTAssertNil(headroom(bytes: 2_000_000, ms: 5, count: 8), "a short union is not floored up")
        XCTAssertNil(headroom(bytes: 2_000_000, ms: 400, count: 7), "under 8 segments")
        XCTAssertEqual(headroom(bytes: 2_000_000, ms: 100, count: 8), 64_000)
        // 0.4 x 26_667.904 kbps is 10_667.16: rounded once, not twice.
        XCTAssertEqual(headroom(bytes: 3_333_488, ms: 1_000, count: 8), 10_667)
    }

    /// Opening a plan's source: the same 45 s, held by an outage, cancelling
    /// the step in flight and any step begun once it has run out.
    @MainActor
    func testTheOpeningBudgetCancelsTheStepInFlightOutsideOutages() {
        let budget = PlaybackOpeningBudget()
        var cancelled: [String] = []
        budget.stepBegan { cancelled.append("probe") }
        XCTAssertFalse(budget.tick(outage: false, atMs: 0))
        budget.stepEnded()
        budget.stepBegan { cancelled.append("load") }
        XCTAssertFalse(budget.tick(outage: true, atMs: 10_000))
        XCTAssertFalse(budget.tick(outage: true, atMs: 600_000), "a ten-minute outage spends nothing")
        XCTAssertFalse(budget.tick(outage: false, atMs: 600_000))
        XCTAssertFalse(budget.tick(outage: false, atMs: 634_999))
        XCTAssertEqual(cancelled, [])
        XCTAssertTrue(budget.tick(outage: false, sourceAnswered: true, atMs: 635_000), "35 s left after the outage")
        XCTAssertEqual(budget.sourceAnsweredWhenRunOut, true)
        XCTAssertEqual(cancelled, ["load"])
        XCTAssertFalse(budget.tick(outage: false, atMs: 636_000), "runs out once")
        budget.stepEnded()
        budget.stepBegan { cancelled.append("retry") }
        XCTAssertEqual(cancelled, ["load", "retry"])
        XCTAssertTrue(budget.hasRunOut)
    }

    /// Direct play's start deadline: 45 s from the plan's adoption of the
    /// viewer wanting to play outside an outage, however pauses and outages
    /// split the time.
    func testTheStartDeadlineCountsNeitherPausesNorOutages() {
        var running = PlaybackStartDeadline()
        running.update(viewerWantsToPlay: true, outage: false, atMs: 0)
        XCTAssertFalse(running.hasPassed(atMs: 44_999))
        XCTAssertTrue(running.hasPassed(atMs: 45_000))
        running.update(viewerWantsToPlay: true, outage: false, atMs: 30_000)
        XCTAssertEqual(running.dueAtMs, 45_000, "still running: nothing restarts")

        var paused = PlaybackStartDeadline()
        paused.update(viewerWantsToPlay: true, outage: false, atMs: 0)
        paused.update(viewerWantsToPlay: false, outage: false, atMs: 20_000)
        XCTAssertNil(paused.dueAtMs)
        XCTAssertFalse(paused.hasPassed(atMs: 600_000), "paused for ten minutes")
        paused.update(viewerWantsToPlay: true, outage: false, atMs: 600_000)
        XCTAssertEqual(paused.dueAtMs, 625_000, "25 s of the budget left")

        var openedPaused = PlaybackStartDeadline()
        openedPaused.update(viewerWantsToPlay: false, outage: false, atMs: 0)
        XCTAssertFalse(openedPaused.hasPassed(atMs: 60_000))
        openedPaused.update(viewerWantsToPlay: true, outage: false, atMs: 60_000)
        XCTAssertEqual(openedPaused.dueAtMs, 105_000)

        var heldByOutage = PlaybackStartDeadline()
        heldByOutage.update(viewerWantsToPlay: true, outage: false, atMs: 0)
        heldByOutage.update(viewerWantsToPlay: true, outage: true, atMs: 10_000)
        XCTAssertFalse(heldByOutage.hasPassed(atMs: 300_000), "a five-minute outage while the viewer waits to play")
        heldByOutage.update(viewerWantsToPlay: false, outage: false, atMs: 300_000)
        XCTAssertNil(heldByOutage.dueAtMs, "the network is back, but the viewer paused")
        heldByOutage.update(viewerWantsToPlay: true, outage: false, atMs: 320_000)
        XCTAssertEqual(heldByOutage.dueAtMs, 355_000, "35 s of the budget left")
    }

    /// A seek made while paused in one title doesn't make the next title's
    /// start read as the seek's.
    func testASeekLatchEndsWithItsPlan() {
        var mapper = BufferingSignalMapper()
        mapper.planAdopted()
        XCTAssertEqual(mapper.update(Self.snapshot()), [.playing])
        XCTAssertEqual(mapper.update(Self.snapshot(play: false, phase: .paused)), [.paused])
        XCTAssertEqual(mapper.update(Self.snapshot(play: false, phase: .paused, seek: true)), [])
        XCTAssertEqual(mapper.update(Self.snapshot(play: false, phase: .paused)), [])
        mapper.planAdopted()
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .loading)), [.waiting(.network)], "the next title's start")
    }

    /// An adopted plan starts with no outage, even while the one before it
    /// still waited for data; an outage still signalled begins again.
    func testAnAdoptedPlanStartsWithNoOutage() {
        var mapper = BufferingSignalMapper()
        let starved = Self.snapshot(native: Self.avWaiting(.toMinimizeStalls))
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying)), [.playing])
        mapper.noteMediaRequestFailed()
        XCTAssertEqual(mapper.update(starved), [.transportTroubleChanged(true), .waiting(.network)])
        mapper.planAdopted()
        XCTAssertEqual(mapper.update(starved), [.transportTroubleChanged(false), .waiting(.network)])

        mapper.planAdopted()
        XCTAssertEqual(
            mapper.update(Self.snapshot(native: Self.avWaiting(.toMinimizeStalls), trouble: true)),
            [.transportTroubleChanged(true), .waiting(.network)],
            "the device is still offline"
        )
    }

    /// Until a plan first runs, a seek, the start position included, leaves
    /// the start's wait running; the paused-seek rule applies only after.
    func testASeekBeforeTheFirstFrameStaysTheStartsWait() {
        var mapper = BufferingSignalMapper()
        mapper.planAdopted()
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .loading)), [.waiting(.network)])
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .seeking)), [], "the engine seeking to the start")
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .loading, seek: true)), [], "the viewer seeking")
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .loading)), [])
        XCTAssertEqual(mapper.update(Self.snapshot()), [.playing])
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .seeking)), [.waiting(.seek)])

        // A plan opened paused has not run: a seek then is not the seek's.
        var paused = BufferingSignalMapper()
        paused.planAdopted()
        XCTAssertEqual(paused.update(Self.snapshot(play: false, phase: .paused)), [.paused])
        XCTAssertEqual(paused.update(Self.snapshot(play: false, phase: .paused, seek: true)), [])
        XCTAssertEqual(paused.update(Self.snapshot(phase: .loading)), [.waiting(.network)])
    }

    /// A subtitle rendition's failed request is not a media failure: it
    /// starts no outage. The video's playlists and segments are.
    func testASubtitleRenditionFailureIsNotAMediaFailure() {
        let subtitle = [
            "http://127.0.0.1:8080/subs_2.m3u8",
            "http://127.0.0.1:8080/subs_2_14.vtt",
            "https://silo.example/api/v2/stream/s/master.m3u8?silo_rendition=subtitles",
            "https://silo.example/api/v2/stream/s/subtitles_3.vtt?token=x",
        ]
        let media = [
            "https://silo.example/api/v2/stream/s/master.m3u8",
            "https://silo.example/api/v2/stream/s/master.m3u8?silo_rendition=video",
            "https://silo.example/api/v2/stream/s/segment_12.m4s",
            "http://127.0.0.1:8080/stream.m3u8",
        ]
        for uri in subtitle {
            XCTAssertTrue(AetherPlaybackController.isSubtitleRenditionRequest(uri: uri), uri)
        }
        for uri in media {
            XCTAssertFalse(AetherPlaybackController.isSubtitleRenditionRequest(uri: uri), uri)
        }
        XCTAssertFalse(AetherPlaybackController.isSubtitleRenditionRequest(uri: nil), "unknown counts as media")
    }

    /// Until a plan first runs or pauses, a start the viewer means to play
    /// is the plan's wait, through a reload of its transport. After that a
    /// reload is a reload.
    func testASlowStartStaysTimedThroughAReload() {
        var mapper = BufferingSignalMapper()
        mapper.planAdopted()
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .loading)), [.waiting(.network)])
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .loading, reload: true)), [], "still the start's wait")
        XCTAssertEqual(mapper.update(Self.snapshot(load: false)), [])
        XCTAssertEqual(
            mapper.update(Self.snapshot(phase: .loading, native: Self.avWaiting(.noItemToPlay))), []
        )
        XCTAssertEqual(mapper.update(Self.snapshot()), [.playing])
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .loading, reload: true)), [.waiting(.reload)])

        // A pause ends the start: a reload after it is a reload.
        var paused = BufferingSignalMapper()
        paused.planAdopted()
        XCTAssertEqual(paused.update(Self.snapshot(play: false, phase: .loading)), [.paused])
        XCTAssertEqual(paused.update(Self.snapshot(phase: .loading, reload: true)), [.waiting(.reload)])

        // So does the engine tearing the video down outside a reload.
        var background = BufferingSignalMapper()
        background.planAdopted()
        let torn = Transport(status: .waitingToPlayAtSpecifiedRate, waitingReason: .noItemToPlay, hasItem: false)
        XCTAssertEqual(background.update(Self.snapshot(phase: .loading, native: torn)), [.waiting(.reload)])
    }

    func testASeekThatStartsWhileNotWaitingDiscardsAnyStall() {
        var mapper = BufferingSignalMapper()
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying)), [.playing])
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying, seek: true)), [.waiting(.seek)])
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avWaiting(.toMinimizeStalls), seek: true)), [])

        // From a network wait the seek wait itself ends the stall.
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying)), [.playing])
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avWaiting(.toMinimizeStalls))), [.waiting(.network)])
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avWaiting(nil), seek: true)), [.waiting(.seek)])
    }

    /// The seek lands before the player has buffered enough to run: that
    /// buffering is still the seek's, and only a wait after playback runs
    /// again can be a stall.
    func testBufferingAfterASeekLandsIsTheSeeksUntilPlaybackRuns() {
        var native = BufferingSignalMapper()
        _ = native.update(Self.snapshot(native: Self.avPlaying))
        _ = native.update(Self.snapshot(native: Self.avPlaying, seek: true))
        XCTAssertEqual(native.update(Self.snapshot(native: Self.avWaiting(.toMinimizeStalls))), [])
        XCTAssertEqual(native.update(Self.snapshot(native: Self.avPlaying)), [.playing])
        XCTAssertEqual(native.update(Self.snapshot(native: Self.avWaiting(.toMinimizeStalls))), [.waiting(.network)])

        var software = BufferingSignalMapper()
        _ = software.update(Self.snapshot())
        _ = software.update(Self.snapshot(phase: .seeking))
        XCTAssertEqual(software.update(Self.snapshot(phase: .rebuffering)), [])
        XCTAssertEqual(software.update(Self.snapshot()), [.playing])
    }

    /// AetherEngine's software host lands a seek into media it hasn't loaded
    /// as a frozen `.playing`, its clock on the target. Until that clock
    /// moves on, the route reads as frozen and the wait stays the seek's.
    func testASoftwareSeekIntoUnloadedMediaIsTheSeeksUntilItsClockMoves() {
        var landing = SoftwareSeekLanding()
        var mapper = BufferingSignalMapper()
        func update(seek: Bool = false, clock: Double) -> [BufferingSignalMapper.Call] {
            landing.note(seekInFlight: seek, clock: clock)
            return mapper.update(Self.snapshot(seek: seek, frozen: landing.awaitsAdvance))
        }
        XCTAssertEqual(update(clock: 244), [.playing])
        XCTAssertEqual(update(seek: true, clock: 244), [.waiting(.seek)])
        XCTAssertEqual(update(clock: 424), [], "landed, the clock on the target")
        XCTAssertEqual(update(clock: 424), [])
        XCTAssertEqual(update(clock: 424.25), [.playing])

        // A backward seek lands below where it started.
        XCTAssertEqual(update(seek: true, clock: 424.25), [.waiting(.seek)])
        XCTAssertEqual(update(clock: 100), [])
        XCTAssertEqual(update(clock: 100.25), [.playing])
    }

    /// A seek that lands while paused owns the buffering after Play until
    /// playback runs.
    func testBufferingAfterASeekMadeWhilePausedIsTheSeeks() {
        var mapper = BufferingSignalMapper()
        XCTAssertEqual(mapper.update(Self.snapshot(play: false, phase: .paused, native: Self.avPaused)), [.paused])
        XCTAssertEqual(mapper.update(Self.snapshot(play: false, phase: .paused, native: Self.avPaused, seek: true)), [])
        XCTAssertEqual(mapper.update(Self.snapshot(play: false, phase: .paused, native: Self.avPaused)), [])
        XCTAssertEqual(
            mapper.update(Self.snapshot(native: Self.avWaiting(.toMinimizeStalls))),
            [.waiting(.seek)],
            "Play after the landing waits on the seek"
        )
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying)), [.playing])
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avWaiting(.toMinimizeStalls))), [.waiting(.network)])
    }

    /// Aether tears the video down when the app leaves the foreground: a stall
    /// in progress ends as a pause, even after the item reported a stall.
    func testATornDownItemEndsAStallAsAPause() {
        var mapper = BufferingSignalMapper()
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying)), [.playing])
        mapper.noteItemStalled()
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPaused)), [.waiting(.network)])
        let tornDown = Transport(status: .paused, waitingReason: nil, hasItem: false)
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .paused, native: tornDown)), [.stopped])
        XCTAssertEqual(
            mapper.update(Self.snapshot(native: Self.avPaused)), [],
            "the old item's stall does not carry over to the rebuilt one"
        )
    }

    func testAnItemStallCountsUntilPlaybackRuns() {
        var mapper = BufferingSignalMapper()
        let held = Self.snapshot(phase: .playing, native: Self.avPaused)
        XCTAssertEqual(mapper.update(held), [.stopped])
        mapper.noteItemStalled()
        XCTAssertEqual(mapper.update(held), [.waiting(.network)])
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying)), [.playing])
        XCTAssertEqual(mapper.update(held), [.stopped], "playing cleared the stall")
    }

    /// The spec's renderer wait: a wait that begins with more than a second
    /// buffered is the decoder falling behind, until the buffer drains. On
    /// the software route, one that comes to hold more than five seconds, a
    /// start's included, is the renderer's until playback runs (contract
    /// C11). AVPlayer has no such rule: on a link slightly below the bitrate
    /// it buffers well past five seconds before it plays through, and that
    /// wait is the network's.
    func testAWaitWithMediaBufferedIsTheRenderers() {
        var mapper = BufferingSignalMapper()
        let starved = { (ms: Int?) in Self.snapshot(native: Self.avWaiting(.toMinimizeStalls), bufferedMs: ms) }
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying, bufferedMs: 8_000)), [.playing])
        XCTAssertEqual(mapper.update(starved(3_000)), [.waiting(.renderer)])
        XCTAssertEqual(mapper.update(starved(1_001)), [], "still more than the threshold")
        XCTAssertEqual(mapper.update(starved(1_000)), [.waiting(.network)], "the stall begins as it drains")
        XCTAssertEqual(mapper.update(starved(5_000)), [], "a stall stays one until playback resumes")
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying, bufferedMs: 5_000)), [.playing])

        XCTAssertEqual(mapper.update(starved(900)), [.waiting(.network)], "an empty buffer is a stall at once")
        XCTAssertEqual(mapper.update(Self.snapshot(native: Self.avPlaying)), [.playing])
        XCTAssertEqual(mapper.update(starved(nil)), [.waiting(.network)], "an unknown buffer counts as empty")
        XCTAssertEqual(mapper.update(starved(20_000)), [], "AVPlayer buffering to play through")

        let frozen = { (ms: Int?) in Self.snapshot(bufferedMs: ms, frozen: true) }
        XCTAssertEqual(mapper.update(Self.snapshot()), [.playing])
        XCTAssertEqual(mapper.update(frozen(0)), [.waiting(.network)])
        XCTAssertEqual(mapper.update(frozen(5_001)), [.waiting(.renderer)], "plenty buffered: not the network")
        XCTAssertEqual(mapper.update(frozen(0)), [], "however far the buffer then falls")
        XCTAssertEqual(mapper.update(Self.snapshot()), [.playing])
        XCTAssertEqual(mapper.update(frozen(0)), [.waiting(.network)], "the next wait is judged afresh")

        // A start that never renders (Pixel: 26 s buffered), on each route.
        mapper.planAdopted()
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .loading)), [.waiting(.network)])
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .loading, bufferedMs: 26_000)), [.waiting(.renderer)])
        mapper.planAdopted()
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .loading, native: Self.avPaused)), [.waiting(.network)])
        XCTAssertEqual(mapper.update(Self.snapshot(phase: .loading, native: Self.avPaused, bufferedMs: 26_000)), [])
    }

    /// AetherEngine's software host pauses its clock to rebuffer without
    /// reporting it, and AVPlayer can report `.playing` over a held frame:
    /// a playing transport whose clock stopped is waiting, on each route.
    func testAFrozenClockIsAWait() {
        for native in [nil, Self.avPlaying] {
            var mapper = BufferingSignalMapper()
            let route = native == nil ? "software" : "AVPlayer"
            XCTAssertEqual(mapper.update(Self.snapshot(native: native)), [.playing], route)
            XCTAssertEqual(mapper.update(Self.snapshot(native: native, frozen: true)), [.waiting(.network)], route)
            XCTAssertEqual(mapper.update(Self.snapshot(native: native)), [.playing], "\(route): the clock moved again")
            XCTAssertEqual(
                mapper.update(Self.snapshot(native: native, bufferedMs: 5_000, frozen: true)), [.waiting(.renderer)],
                "\(route): the decoder is behind, with media buffered"
            )
        }
    }

    /// A start on a link far below the bitrate (bedroom Apple TV, 5 Mbps for
    /// 25.7 Mbps): AVPlayer reports `.playing` over the first frame and its
    /// clock never moves. That is the start's wait, not playback, until the
    /// clock moves on from where it stood, however recently the item
    /// published its start position.
    func testAVPlayerPlayingOverAHeldFrameIsTheStartsWait() {
        var advance = PlayingClockAdvance()
        var mapper = BufferingSignalMapper()
        mapper.planAdopted()
        func update(_ native: Transport, clock: Double) -> [BufferingSignalMapper.Call] {
            advance.note(playing: native.status == .playing, clock: clock)
            let held = !mapper.planHasRun && native.status == .playing && !advance.hasMoved
            return mapper.update(Self.snapshot(phase: .loading, native: native, frozen: held))
        }
        XCTAssertEqual(update(Self.avWaiting(.toMinimizeStalls), clock: 1_152.4), [.waiting(.network)])
        XCTAssertEqual(update(Self.avPlaying, clock: 1_152.4), [], "a held frame")
        XCTAssertEqual(update(Self.avPlaying, clock: 1_152.4), [])
        XCTAssertFalse(mapper.planHasRun)
        XCTAssertEqual(update(Self.avPlaying, clock: 1_152.5), [.playing])
        XCTAssertTrue(mapper.planHasRun)

        advance.reset()
        mapper.planAdopted()
        XCTAssertEqual(update(Self.avPlaying, clock: 40), [.waiting(.network)], "a replacement under the same rate")
        XCTAssertEqual(update(Self.avPlaying, clock: 40.1), [.playing])
    }

    func testInvalidateReportsTheCurrentStateAgain() {
        var mapper = BufferingSignalMapper()
        let starting = Self.snapshot(phase: .loading)
        XCTAssertEqual(mapper.update(starting), [.waiting(.network)])
        mapper.invalidate()
        XCTAssertEqual(mapper.update(starting), [.waiting(.network)], "a newly adopted plan hears the wait")
        mapper.invalidate()
        XCTAssertEqual(mapper.update(Self.snapshot(seek: true)), [.waiting(.seek)], "no seeked without a known state")
    }
}

/// The player's side of the buffering controller: plan adoptions, the
/// viewer's own quality pick, Watch Party and the other pills.
@MainActor
final class BufferingQualityPlayerTests: XCTestCase {
    /// The learned-limit fixture's plan, delivering 8000 kbps with no rung
    /// named, so these tests set their own ladder and rung.
    private func preparedPlan(warnings: [String] = []) throws -> PreparedPlaybackV3 {
        var object = try APIv2FixtureTestSupport.jsonObject(
            APIv2FixtureTestSupport.data(named: "learned-limit-decision_response", bundleClass: Self.self)
        )
        var plan = try XCTUnwrap(object["playback_plan"] as? [String: Any])
        var recipe = try XCTUnwrap(plan["effective_recipe"] as? [String: Any])
        recipe["bitrate_kbps"] = 8_000
        plan["effective_recipe"] = recipe
        plan.removeValue(forKey: "active_quality")
        plan["available_qualities"] = [
            ["label": "original", "height": 1080, "bitrate_kbps": 8_000, "preserves_source": true],
            ["label": "1080p-high", "height": 1080, "bitrate_kbps": 6_000, "preserves_source": false],
            ["label": "720p-high", "height": 720, "bitrate_kbps": 4_000, "preserves_source": false],
        ]
        plan["degradation_warnings"] = warnings.map { ["code": $0, "message": $0] }
        object["playback_plan"] = plan
        let decision = try PlaybackV3FixtureTestSupport.decoder.decode(
            PlaybackV3DecisionResponse.self, from: JSONSerialization.data(withJSONObject: object)
        )
        return PreparedPlaybackV3(
            playbackAttemptId: "apple:attempt", planAttemptId: "apple-plan:attempt",
            planAttemptKey: try XCTUnwrap(decision.playbackPlan).planAttemptKey, outputContextId: nil,
            serverFeatures: decision.serverFeatures, plan: try XCTUnwrap(decision.playbackPlan)
        )
    }

    private func eventually(_ condition: () -> Bool) async {
        for _ in 0..<100 where !condition() { await Task.yield() }
    }

    private static func watchDetail() throws -> WatchDetail {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let version = try decoder.decode(FileVersion.self, from: Data(#"{"file_id":42}"#.utf8))
        return WatchDetail(
            contentId: "movie-1", type: "movie", title: "Movie", year: nil, overview: nil,
            versions: [version], subtitles: nil, intro: nil, credits: nil, userData: nil,
            seriesId: nil, seriesTitle: nil, seasonNumber: nil, episodeNumber: nil,
            effectiveSubtitleLanguage: nil, effectiveSubtitleMode: nil,
            effectiveShowForcedSubtitles: nil, effectiveSubtitleTrackSignature: nil
        )
    }

    /// `prepared` as the playing v3 plan, adopted by the buffering controller,
    /// so a quality pick takes `switchQuality`'s v3 path as in playback.
    private func play(_ prepared: PreparedPlaybackV3, on model: PlayerViewModel, quality: String) throws {
        model.installPlayingProtocolV3(watchDetail: try Self.watchDetail(), prepared: prepared)
        model.adoptBufferingPlan(prepared, sessionId: "session", activeQualityId: quality)
    }

    /// A lowering the server never answers keeps the current plan playing;
    /// it must not end playback the way a failed viewer switch does.
    func testAFailedLoweringKeepsPlaying() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        try play(try preparedPlan(), on: model, quality: "auto")

        // The bridge holds no session, so the replan comes back without a plan.
        model.issueBufferingReplan(.init(qualityPreference: "auto", bandwidthEstimateKbps: 5_600))
        XCTAssertTrue(model.isLoading, "the replan is under way")
        for _ in 0..<200 where model.isLoading && model.error == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(model.error)
        XCTAssertFalse(model.isLoading)
    }

    /// A lowering sent for a missed start deadline that gets no plan leaves
    /// a load that will never play: that failure takes the usual recovery.
    /// Here the recovery gets no plan either and ends with the failure's
    /// message, where a player left to keep its plan would wait forever.
    func testAStartDeadlineLoweringThatGetsNoPlanRecoversTheFailedStart() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        try play(try preparedPlan(), on: model, quality: "auto")
        model.holdStartDeadlineFailure(
            position: 0, classification: "no_playable_track_within_budget", message: "Nothing became playable"
        )

        model.issueBufferingReplan(.init(qualityPreference: "auto", bandwidthEstimateKbps: 5_600))
        for _ in 0..<200 where model.error == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.error, "Nothing became playable")
    }

    /// An item that fails while the controller's replan is out would be left
    /// installed and dead when that replan gets no plan.
    func testAnItemThatFailsDuringAControllerReplanRecoversWhenThatGetsNoPlan() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        try play(try preparedPlan(), on: model, quality: "auto")

        model.issueBufferingReplan(.init(qualityPreference: "auto", bandwidthEstimateKbps: 5_600))
        model.recoverFailedProtocolV3Item(classification: "player_failure", message: "The item failed")
        for _ in 0..<200 where model.error == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.error, "The item failed")
    }

    /// An audio-session interruption pauses playback for the controller on
    /// every route, until it ends with a resume or the viewer plays.
    func testAnAudioInterruptionIsAPause() throws {
        let controller = try AetherPlaybackController()
        let center = NotificationCenter.default
        let began = AVAudioSession.InterruptionType.began.rawValue
        let ended = AVAudioSession.InterruptionType.ended.rawValue
        center.post(name: AVAudioSession.interruptionNotification, object: nil,
                    userInfo: [AVAudioSessionInterruptionTypeKey: began])
        XCTAssertTrue(controller.isAudioSessionInterrupted)
        center.post(name: AVAudioSession.interruptionNotification, object: nil,
                    userInfo: [AVAudioSessionInterruptionTypeKey: ended, AVAudioSessionInterruptionOptionKey: UInt(0)])
        XCTAssertTrue(controller.isAudioSessionInterrupted, "ended without a resume: still stopped")
        center.post(name: AVAudioSession.interruptionNotification, object: nil,
                    userInfo: [AVAudioSessionInterruptionTypeKey: ended,
                               AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
        XCTAssertFalse(controller.isAudioSessionInterrupted)
        center.post(name: AVAudioSession.interruptionNotification, object: nil,
                    userInfo: [AVAudioSessionInterruptionTypeKey: began])
        controller.play()
        XCTAssertFalse(controller.isAudioSessionInterrupted, "the viewer played")
    }

    /// A Restore answered while a start is out owes its clear to that start,
    /// or to the request after it.
    func testARestoreDuringAStartOwesItsClear() throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        try play(try preparedPlan(), on: model, quality: "auto")
        model.loadAndPlay(contentId: "movie-1", startFromBeginning: false)
        var restore = BufferingQualityController.ReplanRequest(qualityPreference: "auto")
        restore.learnedLimit = PlaybackProtocolV3.LearnedLimit.clear
        model.issueBufferingReplan(restore)
        XCTAssertTrue(model.owesBufferingLearnedLimitClear)
    }

    /// A Restore that arrives while a replan is in flight owes its clear
    /// until it goes out after that replan, then owes nothing.
    func testADeferredRestoreOwesItsClearOnce() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let prepared = try preparedPlan()
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let version = try decoder.decode(FileVersion.self, from: Data(#"{"file_id":42}"#.utf8))
        model.installPlayingProtocolV3(
            watchDetail: WatchDetail(
                contentId: "movie-1", type: "movie", title: "Movie", year: nil, overview: nil,
                versions: [version], subtitles: nil, intro: nil, credits: nil, userData: nil,
                seriesId: nil, seriesTitle: nil, seasonNumber: nil, episodeNumber: nil,
                effectiveSubtitleLanguage: nil, effectiveSubtitleMode: nil,
                effectiveShowForcedSubtitles: nil, effectiveSubtitleTrackSignature: nil
            ),
            prepared: prepared
        )
        model.adoptBufferingPlan(prepared, sessionId: "session", activeQualityId: "auto")

        model.issueBufferingReplan(.init(qualityPreference: "auto", bandwidthEstimateKbps: 5_600))
        var restore = BufferingQualityController.ReplanRequest(qualityPreference: "auto")
        restore.learnedLimit = PlaybackProtocolV3.LearnedLimit.clear
        model.issueBufferingReplan(restore)
        XCTAssertTrue(model.owesBufferingLearnedLimitClear, "held for the replan in flight")
        for _ in 0..<300 where model.owesBufferingLearnedLimitClear {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.owesBufferingLearnedLimitClear, "sent once that replan settled")
    }

    /// A start of the title already playing (a retry, a recovery, a version
    /// switch) ends the plan playing: its summary goes before the start
    /// request, not once the start's plan is adopted.
    func testARestartOfTheSameTitleSendsThePlansSummaryBeforeItsStart() throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        model.loadAndPlay(contentId: "movie-1", startFromBeginning: false)
        try play(try preparedPlan(), on: model, quality: "auto")
        XCTAssertNotNil(model.bufferingPlanId)

        model.loadAndPlay(contentId: "movie-1", startFromBeginning: false)
        XCTAssertNil(model.bufferingPlanId, "its summary went as the start began")
    }

    /// A solo title that plays to its end cannot run its plan again: the
    /// summary goes then, while the postroll counts down, so the next start
    /// finds it sent.
    func testANaturalEndSendsThePlansSummary() throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        try play(try preparedPlan(), on: model, quality: "auto")
        model.duration = 1_200
        model.currentTime = 1_199
        model.handleEndOfFile()
        XCTAssertTrue(model.hasReachedEndOfFile)
        XCTAssertNil(model.bufferingPlanId)
    }

    /// The server's `plan_id` hashes the route, so a lowering that comes back
    /// unchanged repeats it; the controller must still see a new plan.
    func testEveryAdoptionIsANewPlanEvenWhenPlanIdRepeats() throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        let prepared = try preparedPlan()
        model.adoptBufferingPlan(prepared, sessionId: "session", activeQualityId: "auto")
        let first = try XCTUnwrap(model.bufferingPlanId)
        model.adoptBufferingPlan(prepared, sessionId: "session", activeQualityId: "auto")
        let second = try XCTUnwrap(model.bufferingPlanId)
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.hasSuffix(prepared.plan.planId))
        XCTAssertTrue(second.hasSuffix(prepared.plan.planId))
        XCTAssertTrue(model.bufferingQuality.sendsBufferingQualityFields, "the fixture advertises buffering_quality_v1")
    }

    func testThePlanCarriesDeliveredBitrateQualityLabelAndWarning() throws {
        let prepared = try preparedPlan(warnings: ["quality_reduction_unavailable"])
        let auto = PlayerViewModel.bufferingPlan(id: "1:p", prepared: prepared, activeQualityId: "auto")
        XCTAssertEqual(auto.quality, BufferingQualityController.autoQuality)
        XCTAssertEqual(auto.deliveredKbps, 8_000)
        XCTAssertTrue(auto.qualityReductionUnavailable)
        XCTAssertEqual(auto.availableQualities.map(\.label), ["original", "1080p-high", "720p-high"])

        let picked = PlayerViewModel.bufferingPlan(id: "1:p", prepared: try preparedPlan(), activeQualityId: "1080P-High")
        XCTAssertEqual(picked.quality, "1080p-high", "the server's label for the quality asked for")
        XCTAssertNil(picked.activeQuality, "the fixture's server names no rung")
        XCTAssertFalse(picked.qualityReductionUnavailable)
    }

    /// Lower quality steps from the rung the server names in `active_quality`,
    /// or from the delivered bitrate when that is lower or no rung is named.
    func testLowerQualityStepsFromTheNamedRung() throws {
        let unnamed = PlayerViewModel.bufferingPlan(id: "1:p", prepared: try preparedPlan(), activeQualityId: "1080p-high")
        XCTAssertEqual(BufferingQualityController.lowerRung(in: unnamed)?.label, "1080p-high", "the rung below 8000")

        func named(_ rung: String) throws -> BufferingQualityController.Plan {
            let base = try preparedPlan()
            var plan = base.plan
            plan.activeQuality = rung
            let reported = PreparedPlaybackV3(
                playbackAttemptId: base.playbackAttemptId, planAttemptId: base.planAttemptId,
                planAttemptKey: base.planAttemptKey, outputContextId: base.outputContextId,
                serverFeatures: base.serverFeatures + [PlaybackProtocolV3.planActiveQualityFeature],
                plan: plan
            )
            return PlayerViewModel.bufferingPlan(id: "1:p", prepared: reported, activeQualityId: "1080p-high")
        }
        let high = try named("1080p-high")
        XCTAssertEqual(high.quality, "1080p-high", "still the quality asked for")
        XCTAssertEqual(high.activeQuality, "1080p-high")
        XCTAssertEqual(BufferingQualityController.lowerRung(in: high)?.label, "720p-high", "below the named 6000")
        XCTAssertNil(BufferingQualityController.lowerRung(in: try named("720p-high")), "nothing below the named 4000")
        XCTAssertEqual(
            BufferingQualityController.lowerRung(in: try named("2160p-ultra"))?.label, "1080p-high",
            "a rung that matches no entry: from the delivered 8000"
        )
    }

    /// A picked quality is asked about even in `always`: shows the prompt.
    private func showPrompt(on model: PlayerViewModel, clock: ManualBufferingQualityClock) throws {
        try play(try preparedPlan(), on: model, quality: "1080p-high")
        model.bufferingQuality.mode = .always
        model.bufferingQuality.playing()
        clock.advance(to: 20_000)
        model.bufferingQuality.waiting(cause: .network)
        clock.advance(to: 26_000)
        XCTAssertEqual(model.bufferingPill?.kind, .prompt)
    }

    /// A pick that gets no plan is refused: it holds the controller no
    /// longer, so the next plan's long stall asks.
    func testAQualityPickThatGetsNoPlanIsRefused() async throws {
        let clock = ManualBufferingQualityClock()
        let model = PlayerViewModel(bufferingQualityClock: clock)
        defer { model.cleanup() }
        try showPrompt(on: model, clock: clock)
        model.switchQuality("720p")
        XCTAssertNil(model.qualitySwitchError, "the player sent the pick")
        XCTAssertNil(model.bufferingPill, "the pick hides the prompt as it is sent")
        // The bridge holds no session, so the replan comes back without a plan.
        for _ in 0..<200 where model.isQualitySwitching {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.isQualitySwitching)

        try play(try preparedPlan(), on: model, quality: "1080p-high")
        model.bufferingQuality.playing()
        clock.advance(to: 60_000)
        model.bufferingQuality.waiting(cause: .network)
        clock.advance(to: 66_000)
        XCTAssertEqual(model.bufferingPill?.kind, .prompt)
    }

    /// The move to the other connection's quality is the viewer's quality
    /// change too, pending until its plan is adopted: the kept estimate stays.
    func testTheMoveToTheOtherConnectionsQualityIsPendingUntilAdopted() async throws {
        let clock = ManualBufferingQualityClock()
        let model = PlayerViewModel(bufferingQualityClock: clock)
        defer { model.cleanup() }
        try play(try preparedPlan(), on: model, quality: "auto")
        model.bufferingQuality.mode = .always
        model.bufferingQuality.playing()
        clock.advance(to: 20_000)
        model.bufferingQuality.waiting(cause: .network)
        clock.advance(to: 26_000)
        // The bridge holds no session, so the lowering's replan fails and the
        // plan plays on with its estimate kept.
        for _ in 0..<200 where model.isLoading {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.bufferingQuality.keptEstimateKbps, 5_600)

        XCTAssertEqual(
            model.replanForConnectionChange(AppleQualityAxes(resolution: "720p", bitrateKbps: 2_000)),
            .issued
        )
        XCTAssertEqual(model.bufferingQuality.keptEstimateKbps, 5_600, "its plan isn't adopted yet")
    }

    /// On the legacy path too, a pick the player can't take (nothing to
    /// reload) is not a quality change: the prompt stays.
    func testALegacyPickThePlayerCannotTakeKeepsTheBufferingPill() throws {
        let clock = ManualBufferingQualityClock()
        let model = PlayerViewModel(bufferingQualityClock: clock)
        defer { model.cleanup() }
        model.adoptBufferingPlan(try preparedPlan(), sessionId: "session", activeQualityId: "1080p-high")
        model.bufferingQuality.mode = .always
        model.bufferingQuality.playing()
        clock.advance(to: 20_000)
        model.bufferingQuality.waiting(cause: .network)
        clock.advance(to: 26_000)
        XCTAssertEqual(model.bufferingPill?.kind, .prompt)
        model.switchQuality("720p")
        XCTAssertNotNil(model.qualitySwitchError, "the player refused the pick")
        XCTAssertEqual(model.bufferingPill?.kind, .prompt)
    }

    /// A pick the player refuses, here because a replan is already in
    /// flight, is not a quality change: the prompt stays.
    func testARefusedQualityPickKeepsTheBufferingPill() throws {
        let clock = ManualBufferingQualityClock()
        let model = PlayerViewModel(bufferingQualityClock: clock)
        defer { model.cleanup() }
        try showPrompt(on: model, clock: clock)
        model.issueBufferingReplan(.init(qualityPreference: "auto", bandwidthEstimateKbps: 5_600))
        XCTAssertTrue(model.isLoading, "a replan is in flight")
        model.switchQuality("720p")
        XCTAssertNotNil(model.qualitySwitchError, "the player refused the pick")
        XCTAssertEqual(model.bufferingPill?.kind, .prompt)
    }

    /// A lowering's estimate rides on the player's own Auto replans until the
    /// viewer's pick is adopted: a pick only sent keeps it.
    func testTheViewersPendingQualityPickKeepsTheKeptEstimate() throws {
        let clock = ManualBufferingQualityClock()
        let model = PlayerViewModel(bufferingQualityClock: clock)
        defer { model.cleanup() }
        try play(try preparedPlan(), on: model, quality: "auto")
        model.bufferingQuality.mode = .always
        model.bufferingQuality.playing()
        clock.advance(to: 20_000)
        model.bufferingQuality.waiting(cause: .network)
        clock.advance(to: 26_000)
        XCTAssertEqual(model.bufferingQuality.keptEstimateKbps, 5_600, "7/10 of the plan's 8000 kbps")
        XCTAssertEqual(
            model.bufferingQuality.clientReplan(operation: PlaybackProtocolV3.ReplanOperation.trackChange)?
                .bandwidthEstimateKbps,
            5_600
        )

        model.switchQuality("720p")
        XCTAssertNil(model.qualitySwitchError, "the player sent the pick")
        XCTAssertEqual(model.bufferingQuality.keptEstimateKbps, 5_600, "the pick's plan isn't adopted yet")
    }

    /// Which replans repeat the kept estimate: the player's own, never the
    /// controller's or a quality change.
    func testOnlyThePlayersOwnReplansRepeatTheKeptEstimate() throws {
        let clock = ManualBufferingQualityClock()
        let model = PlayerViewModel(bufferingQualityClock: clock)
        defer { model.cleanup() }
        model.adoptBufferingPlan(try preparedPlan(), sessionId: "session", activeQualityId: "auto")
        model.bufferingQuality.mode = .always
        model.bufferingQuality.playing()
        clock.advance(to: 20_000)
        model.bufferingQuality.waiting(cause: .network)
        clock.advance(to: 26_000)
        let kept = { (operation: String, controllers: Bool) in
            PlayerViewModel.keptReplanEstimateKbps(
                operation: operation, issuedByBufferingQuality: controllers, controller: model.bufferingQuality
            )
        }
        XCTAssertEqual(kept(PlaybackProtocolV3.ReplanOperation.seekReanchor, false), 5_600)
        XCTAssertEqual(kept(PlaybackProtocolV3.ReplanOperation.trackChange, false), 5_600)
        XCTAssertNil(kept(PlaybackProtocolV3.ReplanOperation.qualityChange, false))
        XCTAssertNil(kept(PlaybackProtocolV3.ReplanOperation.seekReanchor, true))
    }

    func testAnotherPillHoldsTheBufferingPillUntilItHides() async throws {
        let clock = ManualBufferingQualityClock()
        let model = PlayerViewModel(bufferingQualityClock: clock)
        defer { model.cleanup() }
        try showPrompt(on: model, clock: clock)

        model.introSkipPrompt.update(IntroSkipPrompt.Inputs(
            position: 30, range: TimeRange(start: 10, end: 60), key: "intro", mode: .ask, activity: .playing
        ))
        XCTAssertTrue(model.showIntroSkip)
        await eventually { model.bufferingPill == nil }
        XCTAssertNil(model.bufferingPill)

        // The same path the intro pill's own timer takes down.
        model.introSkipPrompt.withdraw()
        await eventually { model.bufferingPill != nil }
        XCTAssertEqual(model.bufferingPill?.kind, .prompt)
    }

    #if !os(tvOS)
    /// Picture in picture or the app in the background shows no pills, so a
    /// pill waits with the rest of its timer, as behind another pill. A tvOS
    /// player closes when the app leaves the foreground instead.
    func testABackgroundedPlayerHoldsTheBufferingPill() async throws {
        let clock = ManualBufferingQualityClock()
        let model = PlayerViewModel(bufferingQualityClock: clock)
        defer { model.cleanup() }
        try showPrompt(on: model, clock: clock)

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        await eventually { model.bufferingPill == nil }
        XCTAssertNil(model.bufferingPill)
        clock.advance(to: 60_000)

        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await eventually { model.bufferingPill != nil }
        XCTAssertEqual(model.bufferingPill?.kind, .prompt, "its timer did not run out unseen")
    }
    #endif

    #if os(iOS)
    func testTouchLockPreservesTheTimeLeftToAnswerAQualityPrompt() async throws {
        let clock = ManualBufferingQualityClock()
        let model = PlayerViewModel(bufferingQualityClock: clock)
        defer { model.cleanup() }
        try showPrompt(on: model, clock: clock)
        clock.advance(to: 28_000)
        model.touchesLocked = true
        await eventually { model.bufferingPill == nil }
        XCTAssertNil(model.bufferingPill)

        clock.advance(to: 60_000)
        model.touchesLocked = false
        await eventually { model.bufferingPill != nil }
        let resumed = try XCTUnwrap(model.bufferingPill)
        XCTAssertEqual(resumed.kind, .prompt)
        XCTAssertEqual(resumed.remaining, resumed.total - 2, accuracy: 0.01)
    }
    #endif

    /// A sheet over the player hides its pills the same way.
    func testASheetOverThePlayerHoldsTheBufferingPill() async throws {
        let clock = ManualBufferingQualityClock()
        let model = PlayerViewModel(bufferingQualityClock: clock)
        defer { model.cleanup() }
        try showPrompt(on: model, clock: clock)
        model.isLoading = false

        model.playerSheetCoversPlayer(true)
        await eventually { model.bufferingPill == nil }
        XCTAssertNil(model.bufferingPill)
        clock.advance(to: 60_000)

        model.playerSheetCoversPlayer(false)
        await eventually { model.bufferingPill != nil }
        XCTAssertEqual(model.bufferingPill?.kind, .prompt, "its timer did not run out unseen")
    }

    /// A sheet goes away with the controls when a load, Next Up or an error
    /// replaces them, so it no longer holds the pill, even before the
    /// controls come back to say so.
    func testASheetThatLeftWithTheControlsHoldsNothing() async throws {
        let clock = ManualBufferingQualityClock()
        let model = PlayerViewModel(bufferingQualityClock: clock)
        defer { model.cleanup() }
        try showPrompt(on: model, clock: clock)
        model.isLoading = false
        model.playerSheetCoversPlayer(true)
        await eventually { model.bufferingPill == nil }
        XCTAssertNil(model.bufferingPill)

        model.isLoading = true
        await eventually { model.bufferingPill != nil }
        XCTAssertEqual(model.bufferingPill?.kind, .prompt)
    }

    /// A buffering notice is information. It waits while another notice
    /// holds the slot or the player can't show it, then shows.
    func testABufferingNoticeWaitsForTheSlot() async {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        model.isLoading = false
        let other = PlayerNotice(title: "Other", message: "", tone: .warning)
        model.activeNotice = other
        model.playerSheetCoversPlayer(true)
        model.bufferingQuality.onOutput?(.notice(.cantLower))
        XCTAssertEqual(model.presentedNotice, other)

        model.activeNotice = nil
        await eventually { model.presentedNotice != nil }
        XCTAssertNil(model.presentedNotice, "the sheet still covers the player")

        model.playerSheetCoversPlayer(false)
        await eventually { model.presentedNotice != nil }
        XCTAssertEqual(model.presentedNotice?.title, BufferingQualityController.cantLowerNotice)
        XCTAssertEqual(model.presentedNotice?.tone, .info)
    }

    func testWatchPartySuspendsTheController() {
        let solo = PlayerViewModel()
        defer { solo.cleanup() }
        XCTAssertFalse(solo.bufferingQuality.isSuspended)

        let player = PlayerViewModel()
        let adapter = WatchPartyPlaybackAdapter(player: player)
        defer { adapter.stop() }
        adapter.prepare(WatchPartyPlaybackContext(
            roomId: "room", selectionRevision: 1, contentId: "movie",
            fileId: 42, libraryId: nil, startPosition: 0
        ))
        XCTAssertTrue(player.bufferingQuality.isSuspended)
    }
}
