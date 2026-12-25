import Foundation

/// What the engine's reader receives from the Silo origin, for the buffering
/// controller: when the plan's media data last arrived, and the rate it
/// arrived at (the spec's *Playback samples*).
///
/// On direct play AVPlayer reads from Aether's server on 127.0.0.1, so its own
/// requests and their errors say nothing about the origin. The media requests
/// are the reader's: AetherEngine counts every byte it pulls from the source
/// (`LiveTelemetry.demuxerBytesFetched`) and publishes the total once a
/// second. The meter takes those ticks. Server HLS has no reader, and the
/// player feeds it nothing there.
///
/// That total is the pump's alone. The spec counts all of the plan's main
/// media reads, but a second reader of the same file, such as the engine's
/// subtitle prefetch, shares the link without a published count, and the
/// pump's share alone reads low (gauntlet V5: 2666 kbps learned on a 22 Mbps
/// link). A tick that such a reader may have shared stays out of the rate,
/// so the plan reports none rather than an under-read. What the link
/// delivered over such a tick is the device's own receive count
/// (``InterfaceReceiveCounter``), which takes in both readers: a lowering
/// sends that (``linkThroughputKbps``).
///
/// A tick that saw bytes counts as receiving for its whole interval, so the
/// rate is a lower bound: a reader that filled its window in part of a second
/// and then parked reads low, never high. The engine reads its counter before
/// it publishes, so a tick can arrive late and the next one early; each tick
/// is charged at least the interval before it, so a second's bytes are never
/// charged to a fraction of one. It holds no clock and performs no I/O.
///
/// Once the buffer is full, the reader fetches one segment at a time and waits
/// in between, for the rest of the film. A film of 30 Mbps or more then leaves
/// some bytes in every tick and no pause to see. Such ticks say how fast the
/// film plays, not how fast the link is, and they stay out of
/// ``throughputKbps``. The evidence of a slow link (``planArrivalKbps``,
/// ``linkThroughputKbps`` and ``arrivalLowerBoundKbps``) starts over with each
/// of them: averaged over the plan, the bursts would hide a link that turned
/// slow later. Where the buffer never fills, it covers the whole plan.
struct UpstreamReadMeter {
    /// `OUTAGE_NO_DATA_MS`: a wait with no media data for this long is an
    /// outage, counted from the tick that saw the last byte. That tick comes
    /// up to a second after the byte, and the player checks again on each
    /// tick, so an outage is found 4 to 6 s after the last byte arrived.
    static let outageNoDataMs = 4_000
    /// A plan's rate needs at least this much receiving time.
    static let minReceivingMs = 1_000
    /// Evidence that starts over at a full buffer needs more than that: the
    /// first seconds after a seek are partly spent opening a request.
    static let minReceivingAfterFullMs = 3_000
    /// Continuous stall-free playing time required before emitting headroom.
    static let minHeadroomCleanPlayedMs = 120_000
    /// A tick this long after the one before, as after the app was suspended
    /// or the main thread held up, says nothing about how long its bytes
    /// took: it stays out of the rate.
    static let maxTickIntervalMs = 3_000

    /// The reader's total, when it was read and the interval before that
    /// (0 for a new reader or after a gap), whether another reader of the
    /// source may have been receiving, whether the buffer was full, and the
    /// device's receive count; nil while there is no reader.
    private var last: (bytes: Int64, atMs: Int, intervalMs: Int, shared: Bool, bufferIsFull: Bool, deviceBytes: Int64?)?
    /// When media data last arrived, or the reader appeared.
    private var lastDataAtMs: Int?

    /// Bytes, the time spent receiving them, and in how many ticks.
    private struct Tally {
        var bytes: Int64 = 0
        var ms = 0
        var ticks = 0

        mutating func add(_ moreBytes: Int64, over moreMs: Int) {
            bytes += moreBytes
            ms += moreMs
            ticks += 1
        }
    }

    /// The evidence of a slow link, since the buffer was last full.
    private struct Evidence {
        /// The ticks the reader had the link alone, and all of them.
        var alone = Tally()
        var every = Tally()
        /// The shared ticks the device counted: its received bytes and their
        /// time, and the counted reader's own bytes over the same ticks.
        var sharedDevice = Tally()
        var sharedReaderBytes: Int64 = 0
        var followsFullBuffer = false
    }

    // The playing plan's books.
    private var evidence = Evidence()
    /// The ticks the reader had the link alone and the buffer had room.
    private var filling = Tally()
    /// The clean window's, which restart with it (``resetRecovery()``): the
    /// same, and with the ticks in which the buffer was full.
    private var cleanFilling = Tally()
    private var clean = Tally()
    /// The window restarted after the last tick, so the next tick's bytes
    /// may have arrived before it: they stay out of the clean books.
    private var cleanRestartedSinceTick = false
    private var networkKey: String?
    private var networkChanged = false

    /// Takes one telemetry tick: the reader's lifetime total, or nil when the
    /// load has none. A total below the last one is a new reader. Bytes
    /// count toward the plan's rate only when `counts`: the playing plan's
    /// own source, not a replacement loading in its place; and only when
    /// neither this tick nor the one before was `shared`, with another reader
    /// of the source possibly receiving beside the counted one, or had
    /// `bufferIsFull`, with the reader waiting for playback, which also starts
    /// the evidence over. A shared tick counts toward ``linkThroughputKbps``
    /// with `deviceBytes`, the device's running receive count, when it and
    /// the tick before have one. True when media data arrived.
    @discardableResult
    mutating func note(
        totalBytes: Int64?,
        atMs now: Int,
        networkKey key: String,
        counts: Bool = true,
        shared: Bool = false,
        bufferIsFull: Bool = false,
        deviceBytes: Int64? = nil
    ) -> Bool {
        if networkKey != nil, key != networkKey { networkChanged = true }
        let crossesCleanRestart = cleanRestartedSinceTick
        cleanRestartedSinceTick = false
        if bufferIsFull, counts { evidence = Evidence(followsFullBuffer: true) }
        guard let totalBytes else {
            last = nil
            lastDataAtMs = nil
            return false
        }
        guard let previous = last, totalBytes >= previous.bytes else {
            last = (totalBytes, now, 0, shared, bufferIsFull, deviceBytes)
            lastDataAtMs = now
            return totalBytes > 0
        }
        let interval = max(0, now - previous.atMs)
        let inTime = interval <= Self.maxTickIntervalMs
        last = (totalBytes, now, inTime ? interval : 0, shared, bufferIsFull, deviceBytes)
        let delta = totalBytes - previous.bytes
        guard delta > 0 else { return false }
        lastDataAtMs = now
        guard counts, inTime else { return true }

        let charged = max(interval, previous.intervalMs)
        let isAlone = !shared && !previous.shared
        if isAlone, !crossesCleanRestart { clean.add(delta, over: charged) }
        guard !bufferIsFull, !previous.bufferIsFull else { return true }

        evidence.every.add(delta, over: charged)
        if isAlone {
            evidence.alone.add(delta, over: charged)
            filling.add(delta, over: charged)
            if !crossesCleanRestart { cleanFilling.add(delta, over: charged) }
        } else if let deviceBytes, let before = previous.deviceBytes {
            evidence.sharedDevice.add(deviceBytes - before, over: charged)
            evidence.sharedReaderBytes += delta
        }
        return true
    }

    /// A plan was adopted: its books start empty on `networkKey`.
    mutating func planAdopted(networkKey key: String) {
        evidence = Evidence()
        filling = Tally()
        cleanFilling = Tally()
        clean = Tally()
        cleanRestartedSinceTick = false
        networkKey = key
        networkChanged = false
    }

    /// The clean window restarted
    /// (``BufferingQualityController/onCleanWindowRestart``): nothing from
    /// before it counts toward headroom, including the next tick, whose
    /// bytes may have arrived before the restart.
    mutating func resetRecovery() {
        cleanFilling = Tally()
        clean = Tally()
        cleanRestartedSinceTick = true
    }

    /// The reader has received nothing for `OUTAGE_NO_DATA_MS`. False where
    /// there is no reader.
    func isSilent(atMs now: Int) -> Bool {
        guard last != nil, let lastDataAtMs else { return false }
        return now - lastDataAtMs >= Self.outageNoDataMs
    }

    /// The plan's `throughput_kbps`: the bytes it received while the buffer
    /// had room over the time it spent receiving them, once that reaches
    /// `minReceivingMs`. Nil when it has not, when the network changed under
    /// the plan, or below `MIN_ESTIMATE_KBPS`; capped at 1,000,000.
    var throughputKbps: Int? {
        rate(filling)
    }

    /// The clean window's `headroom_kbps`, once `cleanPlayedMs` reaches 2
    /// minutes: the higher of its rate while the buffer had room and 0.4 times
    /// its rate over every tick. A window that opened on a full buffer may see
    /// no tick with room. What arrives then comes in bursts, which a link need
    /// not sustain, so it is discounted and takes as many ticks as
    /// ``RelayPlanThroughput`` takes segments.
    func headroomKbps(cleanPlayedMs: Int) -> Int? {
        guard cleanPlayedMs >= Self.minHeadroomCleanPlayedMs else { return nil }
        var bursts: Int?
        if !networkChanged, clean.ticks >= RelayPlanThroughput.minHeadroomSegments, clean.ms >= Self.minReceivingMs {
            // floor(0.4 * bytes * 8 / ms), in integers.
            bursts = Self.reportable(kbps: clean.bytes * 32 / Int64(clean.ms * 10))
        }
        return [rate(cleanFilling), bursts].compactMap { $0 }.max()
    }

    /// What the plan's media arrived at over the ticks the reader had the link
    /// alone, since the buffer was last full. Nil under the same rules as
    /// ``throughputKbps``, and for the first `minReceivingAfterFullMs` after a
    /// full buffer.
    var planArrivalKbps: Int? { evidenceRate(evidence.alone) }

    /// What the link delivered while the plan's media arrived, since the
    /// buffer was last full: the counted reader's bytes over the ticks it had
    /// the link alone, and the device's received bytes over those another
    /// reader may have shared, so both readers count. Other traffic of the
    /// device counts too, which can read above what the plan can get, never
    /// above what the link carried. A device count below the counted reader's
    /// own bytes is no count, and the shared ticks stay out. Nil under the
    /// same rules as ``planArrivalKbps``.
    var linkThroughputKbps: Int? {
        var link = evidence.alone
        if evidence.sharedDevice.bytes >= evidence.sharedReaderBytes {
            link.add(evidence.sharedDevice.bytes, over: evidence.sharedDevice.ms)
        }
        return evidenceRate(link)
    }

    /// The counted reader's rate over every tick that received since the
    /// buffer was last full, those another reader may have shared included: a
    /// lower bound on what the plan's media arrived at, for evidence of a slow
    /// link only. Nil under the same rules as ``planArrivalKbps``.
    var arrivalLowerBoundKbps: Int? { evidenceRate(evidence.every) }

    private func evidenceRate(_ tally: Tally) -> Int? {
        rate(tally, atLeastMs: evidence.followsFullBuffer ? Self.minReceivingAfterFullMs : Self.minReceivingMs)
    }

    private func rate(_ tally: Tally, atLeastMs minimumMs: Int = minReceivingMs) -> Int? {
        guard !networkChanged, tally.ms >= minimumMs else { return nil }
        return Self.reportable(kbps: tally.bytes * 8 / Int64(tally.ms))
    }

    /// A measured rate as the API takes it: nil below `MIN_ESTIMATE_KBPS`,
    /// capped at 1,000,000.
    static func reportable(kbps: Int64) -> Int? {
        guard kbps >= Int64(BufferingQualityController.minEstimateKbps) else { return nil }
        return Int(min(kbps, 1_000_000))
    }
}

/// What this device has received on its Wi-Fi, Ethernet and cellular
/// interfaces, from the kernel's per-interface counters: the link's delivery
/// to the device, whichever connection or reader took it. Loopback stays out,
/// so AVPlayer's reads from Aether's server on 127.0.0.1 do not count, and so
/// do tunnels, whose traffic a physical interface carries as well. The
/// counters are 32 bits and wrap at 4 GiB; read every second or so, each
/// interface's wrap is undone.
struct InterfaceReceiveCounter {
    private var last: [String: UInt32] = [:]
    private var total: Int64 = 0

    /// The running total since the first read, or nil when the kernel
    /// reports no counter.
    mutating func read() -> Int64? {
        advance(Self.sample())
    }

    /// Takes one sample of each interface's counter. An interface new since
    /// the last sample adds nothing until its next one.
    mutating func advance(_ counts: [String: UInt32]) -> Int64? {
        defer { last = counts }
        guard !counts.isEmpty else { return nil }
        for (name, count) in counts {
            if let previous = last[name] { total += Int64(count &- previous) }
        }
        return total
    }

    private static func sample() -> [String: UInt32] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [:] }
        defer { freeifaddrs(head) }
        var counts: [String: UInt32] = [:]
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = entry.pointee
            guard ifa.ifa_addr?.pointee.sa_family == UInt8(AF_LINK), let data = ifa.ifa_data else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("pdp_ip") else { continue }
            counts[name] = data.assumingMemoryBound(to: if_data.self).pointee.ifi_ibytes
        }
        return counts
    }
}

/// On server HLS, the rate the playing plan's segments arrived at while they
/// were arriving, for the buffering controller's evidence of a slow link.
///
/// AVPlayer fetches the origin through AetherEngine's relay on 127.0.0.1, so
/// its access log times the loopback hop, from when each request was sent.
/// The Silo server answers a transcode segment only once its encoder has
/// written all of it, so that clock reads an encode slower than real time
/// (or burn-in, a source read, a node starting) as a slow link. The relay
/// times each media body on its own connection to the origin instead, from
/// its first byte to its last, leaves out bodies under a second and counts
/// overlapping time once (AetherEngine's `RelayTransferMeter`, the rules of
/// Android's `PlaybackThroughputMeter`), and publishes running totals with
/// each telemetry tick. This takes the playing plan's share of them. It holds
/// no clock and performs no I/O.
struct RelayPlanThroughput {
    /// One telemetry tick of the relay's running totals, and the load whose
    /// relay counted them. Each load has its own relay, counting from 0, and
    /// the engine can rebuild it within a load, after a tick without one.
    struct Totals: Equatable {
        var load: UInt64
        var bytes: Int64
        var receivingMs: Int64
        var segmentBytes: Int64 = 0
        var segmentReceivingMs: Int64 = 0
        var segmentCount: Int64 = 0
    }

    /// Segment headroom needs this many completed segments in the clean
    /// window, and this much union receiving time across them. AetherEngine
    /// counts a segment only at 256 KiB or more, received over 10 ms or more.
    static let minHeadroomSegments: Int64 = 8
    static let minHeadroomSegmentReceivingMs: Int64 = 100

    /// The relay's totals at the last tick that counted toward a plan.
    private var last: Totals?
    private var bytes: Int64 = 0
    private var receivingMs: Int64 = 0
    private var cleanBytes: Int64 = 0
    private var cleanReceivingMs: Int64 = 0
    private var cleanSegmentBytes: Int64 = 0
    private var cleanSegmentReceivingMs: Int64 = 0
    private var cleanSegmentCount: Int64 = 0
    /// The window restarted after the last counted tick, so the next one's
    /// totals may include what arrived before it: they stay out of the clean
    /// books.
    private var cleanRestartedSinceTick = false
    private var networkKey: String?
    private var networkChanged = false

    /// Takes one telemetry tick: the relay's running totals, or nil without
    /// a relay. What arrived since the last counted tick on the same relay,
    /// or everything a new relay counted, goes to the plan only when
    /// `counts`: not while a replacement loads in its place. Such a tick is
    /// not a baseline either, so the replacement's relay is its plan's from
    /// its first byte once adopted, wherever the ticks fall.
    mutating func note(_ totals: Totals?, networkKey key: String, counts: Bool = true) {
        if networkKey != nil, key != networkKey { networkChanged = true }
        guard let totals else {
            last = nil
            return
        }
        guard counts else { return }
        let base = last.flatMap {
            $0.load == totals.load
                && $0.bytes <= totals.bytes
                && $0.receivingMs <= totals.receivingMs
                && $0.segmentBytes <= totals.segmentBytes
                && $0.segmentReceivingMs <= totals.segmentReceivingMs
                && $0.segmentCount <= totals.segmentCount
                ? $0 : nil
        }
        last = totals
        let deltaBytes = totals.bytes - (base?.bytes ?? 0)
        let deltaMs = totals.receivingMs - (base?.receivingMs ?? 0)
        bytes += deltaBytes
        receivingMs += deltaMs
        guard !cleanRestartedSinceTick else {
            cleanRestartedSinceTick = false
            return
        }
        cleanBytes += deltaBytes
        cleanReceivingMs += deltaMs
        cleanSegmentBytes += totals.segmentBytes - (base?.segmentBytes ?? 0)
        cleanSegmentReceivingMs += totals.segmentReceivingMs - (base?.segmentReceivingMs ?? 0)
        cleanSegmentCount += totals.segmentCount - (base?.segmentCount ?? 0)
    }

    /// A plan was adopted: its books start empty on `networkKey`.
    mutating func planAdopted(networkKey key: String) {
        bytes = 0
        receivingMs = 0
        cleanBytes = 0
        cleanReceivingMs = 0
        cleanSegmentBytes = 0
        cleanSegmentReceivingMs = 0
        cleanSegmentCount = 0
        cleanRestartedSinceTick = false
        networkKey = key
        networkChanged = false
    }

    /// The clean window restarted
    /// (``BufferingQualityController/onCleanWindowRestart``): nothing from
    /// before it counts toward headroom, including the next counted tick,
    /// whose totals may include what arrived before the restart.
    mutating func resetRecovery() {
        cleanBytes = 0
        cleanReceivingMs = 0
        cleanSegmentBytes = 0
        cleanSegmentReceivingMs = 0
        cleanSegmentCount = 0
        cleanRestartedSinceTick = true
    }

    /// The plan's segments' rate while they arrived, once the relay timed
    /// `UpstreamReadMeter.minReceivingMs` of it. Nil before that, when the
    /// network changed under the plan, or below `MIN_ESTIMATE_KBPS`; capped
    /// at 1,000,000.
    var throughputKbps: Int? {
        guard !networkChanged, receivingMs >= Int64(UpstreamReadMeter.minReceivingMs) else { return nil }
        return UpstreamReadMeter.reportable(kbps: bytes * 8 / receivingMs)
    }

    /// The clean window's `headroom_kbps` once `cleanPlayedMs` reaches 2
    /// minutes: the higher of its sustained rate (bodies of 1 s or more) and
    /// 0.4 times the rate of its completed segments, which arrive in bursts.
    func headroomKbps(cleanPlayedMs: Int) -> Int? {
        guard !networkChanged, cleanPlayedMs >= UpstreamReadMeter.minHeadroomCleanPlayedMs else { return nil }
        let sustained: Int? = cleanReceivingMs >= Int64(UpstreamReadMeter.minReceivingMs)
            ? UpstreamReadMeter.reportable(kbps: cleanBytes * 8 / cleanReceivingMs)
            : nil
        let shortFloor: Int?
        if cleanSegmentCount >= Self.minHeadroomSegments,
           cleanSegmentReceivingMs >= Self.minHeadroomSegmentReceivingMs {
            // floor(0.4 * bytes * 8 / ms), in integers.
            shortFloor = UpstreamReadMeter.reportable(kbps: cleanSegmentBytes * 32 / (cleanSegmentReceivingMs * 10))
        } else {
            shortFloor = nil
        }
        switch (sustained, shortFloor) {
        case let (s?, f?): return max(s, f)
        case let (s?, nil): return s
        case let (nil, f?): return f
        case (nil, nil): return nil
        }
    }
}
