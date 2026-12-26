import Foundation

/// One continuous fraction for a download, from the tap to a playable file.
/// The server may convert a file before the device can fetch it; people see
/// one bar for both, so the conversion fills the first part of it.
enum DownloadProgress {
    /// The part of the bar that conversion fills, for a file this device
    /// waited for. One the server had ready is all transfer.
    static let conversionShare = 0.4

    /// How far `record` is right now. It can step back when a transfer
    /// restarts; `DownloadManager.progress(for:)` keeps the furthest point.
    static func fraction(of record: DownloadRecord) -> Double {
        let start = record.waitedForConversion == true ? conversionShare : 0
        switch record.localStatus {
        case .completed, .revoked:
            return 1
        case .registering:
            return 0
        case .preparing:
            return conversionShare * clamped(record.preparation?.progress ?? 0)
        case .queued, .fetchingAssets, .downloading, .failed:
            return start + (1 - start) * record.progressFraction
        case .paused:
            // Paused before the server finished converting it.
            if record.serverStatus == "preparing" {
                return conversionShare * clamped(record.preparation?.progress ?? 0)
            }
            return start + (1 - start) * record.progressFraction
        }
    }

    private static func clamped(_ value: Double) -> Double { min(1, max(0, value)) }
}

/// What the person asked for, as one item of the Downloading section: a
/// movie, a book, an episode, or every episode of a series on its way.
struct DownloadUnit: Identifiable, Equatable, Sendable {
    enum ID: Hashable, Sendable {
        case single(String)
        case batch(series: String, request: String)
        case series(String)
    }

    let id: ID
    /// Every member in queue order. Episodes that finished stay in until the
    /// whole request has, so "3 of 10" keeps its 10.
    let records: [DownloadRecord]
    /// Mean of the members' progress. Sizes are estimates until a file is
    /// converted, so weighing by bytes would make the bar jump.
    let fraction: Double

    init(id: ID, members: [DownloadRecord], progress: (DownloadRecord) -> Double) {
        self.id = id
        records = members.sorted(by: DownloadManager.queuesBefore)
        fraction = members.reduce(0) { $0 + progress($1) } / Double(max(1, members.count))
    }

    var lead: DownloadRecord { records[0] }
    var seriesId: String? { Self.seriesId(for: lead) }
    var isSeries: Bool { seriesId != nil }
    var cancellableIds: [String] { (active + failed).map(\.id) }
    var isGroup: Bool { records.count > 1 }

    var active: [DownloadRecord] { records.filter(\.localStatus.isActive) }
    var failed: [DownloadRecord] { records.filter { $0.localStatus == .failed } }
    var readyCount: Int { records.count(where: \.isOnDevice) }
    /// Everything still on its way is paused.
    var isPaused: Bool { !active.isEmpty && active.allSatisfy { $0.localStatus == .paused } }
    var isFinished: Bool { records.allSatisfy(\.isOnDevice) }
    var bytesDownloaded: Int64 { active.reduce(0) { $0 + $1.bytesDownloaded } }

    /// The season of every numbered member; nil for several seasons, or until
    /// an episode is numbered.
    var seasonNumber: Int? {
        let numbers = Set(records.compactMap { $0.seasonNumber ?? $0.requestSeasonNumber })
        return numbers.count == 1 ? numbers.first : nil
    }

    /// Whole percent: at least 1 once started, and 100 only when every file
    /// is saved.
    var percent: Int {
        if isFinished { return 100 }
        return min(99, max(1, Int((fraction * 100).rounded(.down))))
    }

    /// Groups what is on its way, or failed on it, by what was asked for. The
    /// order is the queue's, so a card keeps its place while its episodes
    /// start and finish.
    static func units(
        from records: some Sequence<DownloadRecord>, progress: (DownloadRecord) -> Double
    ) -> [DownloadUnit] {
        Dictionary(grouping: records, by: unitId).compactMap { id, members in
            guard members.contains(where: { $0.localStatus.isActive || $0.localStatus == .failed }) else {
                return nil
            }
            return DownloadUnit(id: id, members: members, progress: progress)
        }
        .sorted { DownloadManager.queuesBefore($0.lead, $1.lead) }
    }

    /// The title button follows all open requests, including the finished
    /// episodes of those requests, but not a season saved earlier.
    static func seriesProgress(
        id: String, records: [DownloadRecord], progress: (DownloadRecord) -> Double
    ) -> DownloadUnit? {
        let members = units(from: records, progress: progress).flatMap(\.records)
        guard !members.isEmpty else { return nil }
        return DownloadUnit(id: .series(id), members: members, progress: progress)
    }

    static func seriesId(for record: DownloadRecord) -> String? {
        guard record.type != "movie", !record.isAudiobook else { return nil }
        return DownloadManager.seriesKey(for: record)
    }

    static func unitId(for record: DownloadRecord) -> ID {
        guard let series = seriesId(for: record), let batch = record.batchId, !batch.isEmpty else {
            return .single(record.id)
        }
        return .batch(series: series, request: batch)
    }

    /// Only a new preparation failure can end a batch during a list read.
    /// A repeated read, a removal or a revocation must stay silent.
    static func failedBatches(
        before: [String: DownloadRecord], after: [String: DownloadRecord]
    ) -> [DownloadUnit] {
        let changed = Set(after.values.compactMap { record -> ID? in
            guard record.localStatus == .failed, record.lastError == "server_failed",
                  before[record.id]?.localStatus.isActive == true else { return nil }
            return unitId(for: record)
        })
        guard !changed.isEmpty else { return [] }
        return units(from: after.values.filter { changed.contains(unitId(for: $0)) },
                     progress: DownloadProgress.fraction)
            .filter { $0.isGroup && $0.active.isEmpty }
    }
}
