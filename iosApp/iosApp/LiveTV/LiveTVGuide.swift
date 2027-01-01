import Foundation

/// One block of a guide row: a program, or time with nothing to show.
struct LiveTVGuideBlock: Hashable, Identifiable, Sendable {
    let channelId: String
    var start: Date
    var end: Date
    /// Nil for unavailable time: nothing scheduled, the file is gone, or the
    /// profile may not play it. The three are not told apart.
    var program: LiveTVProgram?
    /// More than zero for a run of programs too short to draw one by one:
    /// how many it stands for. `program` is then the first of them.
    var shortProgramCount = 0

    /// A group sent by the guide has a count but no individual program.
    var hasListing: Bool { program?.hasListing == true || shortProgramCount > 0 }

    /// The channel is on, but the guide has no listing for this time.
    var isUnlisted: Bool { shortProgramCount == 0 && program?.hasListing == false }

    /// A program keeps its identity when a window that moved cuts its start
    /// elsewhere, so focus and selection stay on it.
    var id: String { "\(channelId):\(program?.id ?? String(start.timeIntervalSince1970))" }

    static func channelId(ofBlock id: String) -> String {
        String(id.prefix { $0 != ":" })
    }

    /// When the program really starts and ends. The window cuts a block at
    /// its edges; a program keeps its own times, which is what a viewer reads.
    var shownStart: Date { program?.startAt ?? start }
    var shownEnd: Date { program?.endAt ?? end }

    init(channelId: String, start: Date, end: Date, program: LiveTVProgram?) {
        self.channelId = channelId
        self.start = start
        self.end = end
        self.program = program
    }

    init(channelId: String, cell: LiveTVGuideCell) {
        self.init(
            channelId: channelId, start: cell.startAt, end: cell.endAt,
            program: cell.status == "program" ? cell.program : nil
        )
        if cell.status == "block" { shortProgramCount = cell.block?.programCount ?? 0 }
    }

    func isShorter(than minimum: TimeInterval) -> Bool {
        guard let program, program.hasListing else { return false }
        return program.endAt.timeIntervalSince(program.startAt) < minimum
    }

    func isSameBroadcast(as other: LiveTVGuideBlock) -> Bool {
        guard shortProgramCount == 0, other.shortProgramCount == 0 else { return false }
        switch (program, other.program) {
        case (nil, nil): return true
        case (let mine?, let theirs?): return mine.id == theirs.id
        default: return false
        }
    }
}

struct LiveTVGuideChannelRow: Identifiable, Equatable, Sendable {
    var channel: LiveTVChannel
    /// In time order, tiling the window with neither an overlap nor a hole.
    var blocks: [LiveTVGuideBlock]

    var id: String { channel.id }

    /// The index of the block that holds `date`, or the nearest one when
    /// `date` is outside the row. Nil for a row with no blocks.
    func blockIndex(at date: Date) -> Int? {
        guard !blocks.isEmpty else { return nil }
        var low = 0
        var high = blocks.count - 1
        while low < high {
            let mid = (low + high) / 2
            if blocks[mid].end <= date {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    /// The row's blocks for a grid, with each run of two or more programs
    /// shorter than `minimum` drawn as one block. A channel of clips a few
    /// seconds long would otherwise be hundreds of slivers nobody can read,
    /// focus or tap.
    func gridBlocks(shorterThan minimum: TimeInterval) -> [LiveTVGuideBlock] {
        var result: [LiveTVGuideBlock] = []
        var run: [LiveTVGuideBlock] = []
        func flush() {
            if run.count >= 2, let first = run.first, let last = run.last {
                var merged = first
                merged.end = last.end
                merged.shortProgramCount = run.count
                result.append(merged)
            } else {
                result.append(contentsOf: run)
            }
            run = []
        }
        for block in blocks {
            if block.isShorter(than: minimum) {
                run.append(block)
            } else {
                flush()
                result.append(block)
            }
        }
        flush()
        return result
    }

    /// What the channel shows at `date` and the program after it.
    func nowAndNext(at date: Date) -> (now: LiveTVGuideBlock?, next: LiveTVGuideBlock?) {
        guard let index = blockIndex(at: date) else { return (nil, nil) }
        let current = blocks[index]
        guard current.start <= date, current.end > date else { return (nil, nil) }
        let next = blocks[(index + 1)...].first { $0.hasListing }
        return (current, next)
    }
}

/// One loaded window of the guide.
struct LiveTVGuideWindow: Equatable, Sendable {
    /// Where these rows begin in the list, as ``LiveTVOnNow/startOffset``.
    var startOffset = 0
    var hasMoreChannels = false
    /// How many channels the whole list has, when the server said.
    var totalChannels: Int? = nil
    var rows: [LiveTVGuideChannelRow]
    var start: Date
    var end: Date
    var lineupRevision: String
    /// What the search matched. Programs start and end without a new ``lineupRevision``.
    var searchRevision: String? = nil
    /// The profile's `tv.timezone` as the server resolved it (`UTC` when unset).
    var timezone: String
    /// `timezone`'s offset from UTC at the window's start, when the server
    /// said. Read only when this device does not know the zone by name.
    var utcOffsetSeconds: Int? = nil
    /// The catalog summaries of the window's programs, by item id. Empty
    /// when the read did not ask for them.
    var summaries: [String: LiveTVProgramSummary] = [:]
    /// The server's time when the first page arrived, and this device's.
    var serverTime: Date?
    var receivedAt: Date?
    var searchPartial = false

    func row(for channelId: String) -> LiveTVGuideChannelRow? {
        rows.first { $0.channel.id == channelId }
    }
}

struct LiveTVGuideRequest: Equatable, Sendable {
    var start: Date
    var end: Date
    var collectionId: String? = nil
    /// A group and a kind also scope complete reads on clients with local search.
    var scope: LiveTVListing? = nil
    var listing: LiveTVListing? = nil
    var favoritesOnly = false
    /// Read the catalog summaries of the programs too.
    var includeSummary = false
    var backdropWidth: Int? = nil
}

/// Window arithmetic and the paged read of `GET /api/v2/tv/guide`.
enum LiveTVGuideLoader {
    /// The longest window one guide request may span.
    static let window: TimeInterval = 6 * 60 * 60
    /// The grid starts on a half hour, so its ruler reads :00 and :30.
    static let step: TimeInterval = 30 * 60
    /// How far Earlier and Later move the window.
    static let shift: TimeInterval = 3 * 60 * 60
    /// The server keeps each channel's timeline from 48 hours back to 14 days ahead.
    static let pastLimit: TimeInterval = 48 * 60 * 60
    static let futureLimit: TimeInterval = 14 * 24 * 60 * 60

    static let pageLimit = 50
    // A window cut short by the response limits is read again from where it
    // ended. Each pass moves forward by at least one cell, so this only
    // bounds a server that keeps answering less than it was asked for.
    static let maxWindowPasses = 12
    // The lineup changing under a read ends its cursors; the read starts over.
    static let maxCursorRestarts = 3
    // Only a read of scheduled channels alone has no row limit. At the server's
    // ceiling of 500 of them, each dense enough that a page holds only one,
    // that is 500 pages. Past this bound, or on a cursor seen before, the
    // server is repeating itself: the read fails instead of showing a guide
    // with channels missing.
    static let maxPagesPerPass = 600

    /// The guide could not be read whole.
    enum ReadError: Error, Equatable {
        /// The server kept handing out cursors past ``maxPagesPerPass``, or
        /// handed out one twice.
        case pagingDidNotEnd
        case revisionChanged
    }

    /// The half hour that holds `now`. Apple TV starts there and leaves its
    /// width to what is still to come. Other screens start one step earlier, so
    /// the now-line never sits on the edge.
    static func windowStart(now: Date) -> Date {
        #if os(tvOS)
        halfHour(of: now)
        #else
        halfHour(of: now).addingTimeInterval(-step)
        #endif
    }

    private static func halfHour(of date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / step).rounded(.down) * step)
    }

    /// Keeps a window start inside what the server holds.
    static func clampStart(_ start: Date, now: Date) -> Date {
        let earliest = halfHour(of: now.addingTimeInterval(-pastLimit))
        let latest = halfHour(of: now.addingTimeInterval(futureLimit - window - step))
        return min(max(start, earliest), latest)
    }

    /// Joins a block from a later pass onto a row. The rows of one pass do
    /// not all end at the same instant: a page cut short in time ends earlier
    /// than the pages read before it, so the next pass repeats time some rows
    /// already have. Only the part of `next` past the row's end is new. It
    /// extends the row's last block when both are the same program (or both
    /// unavailable time), the usual case of one program cut in two by a page;
    /// otherwise it starts where the row ends, so the row has neither an
    /// overlap nor a hole.
    static func append(_ next: LiveTVGuideBlock, to row: inout LiveTVGuideChannelRow) {
        guard let last = row.blocks.last else {
            row.blocks.append(next)
            return
        }
        if next.end <= last.end { return }
        if next.start <= last.end, last.isSameBroadcast(as: next) {
            row.blocks[row.blocks.count - 1].end = next.end
            return
        }
        if next.start >= last.end {
            row.blocks.append(next)
            return
        }
        var trimmed = next
        trimmed.start = last.end
        row.blocks.append(trimmed)
    }

    /// Reads one guide window: every page of channels, and the rest of the
    /// window when the server cut a page short in time.
    ///
    /// A page ends early in two ways. It can hold fewer channels than asked,
    /// which `page.next_cursor` continues. Or one dense channel alone passes
    /// the response limits, and then that page and the ones after it report
    /// an `end` before the requested one; the remainder is read with a new
    /// request starting there and joined row by row. A cursor from a lineup
    /// that has since changed answers `invalid_cursor`, and the whole read
    /// starts again, at most ``maxCursorRestarts`` times.
    @MainActor
    static func load(
        _ request: LiveTVGuideRequest,
        now: () -> Date = Date.init,
        readPage: (LiveTVGuideQuery) async throws -> LiveTVGuidePage
    ) async throws -> LiveTVGuideWindow {
        try await restarting { try await read(request, now: now, readPage: readPage) }
    }

    /// Runs a paged read again from its first page when the list it reads
    /// changed between two pages, at most ``maxCursorRestarts`` times.
    @MainActor
    static func restarting<Answer>(_ read: () async throws -> Answer) async throws -> Answer {
        var restart = 0
        while true {
            do {
                return try await read()
            } catch {
                guard restart < maxCursorRestarts,
                      LiveTVRefusal(error) == .invalidCursor || error as? ReadError == .revisionChanged else { throw error }
                restart += 1
            }
        }
    }

    @MainActor
    private static func read(
        _ request: LiveTVGuideRequest,
        now: () -> Date,
        readPage: (LiveTVGuideQuery) async throws -> LiveTVGuidePage
    ) async throws -> LiveTVGuideWindow {
        var order: [String] = []
        var rows: [String: LiveTVGuideChannelRow] = [:]
        var lineupRevision = ""
        var searchRevision: String?
        var timezone = "UTC"
        var utcOffsetSeconds: Int?
        var summaries: [String: LiveTVProgramSummary] = [:]
        var serverTime: Date?
        var receivedAt: Date?
        var passStart = request.start
        var hasMoreChannels = false
        var startOffset = 0
        var totalChannels: Int?
        var searchPartial = false

        var pass = 0
        while pass < maxWindowPasses, passStart < request.end {
            pass += 1
            var cursor: String?
            var passCount = 0
            var passEnd = request.end
            var pages = 0
            var seenCursors: Set<String> = []
            repeat {
                try Task.checkCancellation()
                pages += 1
                // A cut page still has to fill the requested time span.
                // Each pass reads the same bounded range of channel positions.
                let limit = min(pageLimit, request.listing.map { $0.rowLimit - passCount } ?? pageLimit)
                let page = try await readPage(LiveTVGuideQuery(
                    start: passStart, end: request.end, limit: limit,
                    cursor: cursor, collectionId: request.collectionId,
                    listing: request.listing ?? request.scope, favoritesOnly: request.favoritesOnly,
                    includeSummary: request.includeSummary,
                    backdropWidth: request.backdropWidth
                ))
                if serverTime != nil, page.lineupRevision != lineupRevision || page.searchRevision != searchRevision {
                    throw ReadError.revisionChanged
                }
                if let pageSummaries = page.summaries {
                    summaries.merge(pageSummaries) { _, newer in newer }
                }
                if serverTime == nil {
                    serverTime = page.serverTime
                    receivedAt = now()
                    startOffset = page.position?.offset ?? request.listing?.offset ?? 0
                    totalChannels = page.position?.total
                }
                if page.searchPartial == true { searchPartial = true }
                lineupRevision = page.lineupRevision
                searchRevision = page.searchRevision
                timezone = page.timezone
                if utcOffsetSeconds == nil { utcOffsetSeconds = page.utcOffsets?.first?.utcOffsetSeconds }
                passEnd = min(passEnd, page.end)
                for item in page.items {
                    let channelId = item.channel.id
                    if rows[channelId] == nil {
                        order.append(channelId)
                        rows[channelId] = LiveTVGuideChannelRow(channel: item.channel, blocks: [])
                    }
                    for cell in item.cells {
                        append(LiveTVGuideBlock(channelId: channelId, cell: cell), to: &rows[channelId]!)
                    }
                }
                passCount += page.items.count
                if let listing = request.listing, passCount >= listing.rowLimit {
                    hasMoreChannels = page.page?.hasMore == true
                    break
                }
                cursor = page.page?.hasMore == true ? page.page?.nextCursor : nil
                if let cursor, pages >= max(maxPagesPerPass, request.listing?.rowLimit ?? 0) || !seenCursors.insert(cursor).inserted {
                    throw ReadError.pagingDidNotEnd
                }
            } while cursor != nil
            guard passEnd > passStart else { break }
            passStart = passEnd
        }

        // A server that kept cutting pages short until the passes ran out
        // leaves rows that stop before the window does. What was not read is
        // shown as unavailable time, so every row still tiles the window.
        for channelId in order {
            let covered = rows[channelId]?.blocks.last?.end ?? request.start
            guard covered < request.end else { continue }
            append(
                LiveTVGuideBlock(channelId: channelId, start: covered, end: request.end, program: nil),
                to: &rows[channelId]!
            )
        }

        return LiveTVGuideWindow(
            startOffset: startOffset, hasMoreChannels: hasMoreChannels, totalChannels: totalChannels, rows: order.compactMap { rows[$0] },
            start: request.start,
            end: request.end,
            lineupRevision: lineupRevision,
            searchRevision: searchRevision,
            timezone: timezone,
            utcOffsetSeconds: utcOffsetSeconds,
            summaries: summaries,
            serverTime: serverTime,
            receivedAt: receivedAt,
            searchPartial: searchPartial
        )
    }
}
