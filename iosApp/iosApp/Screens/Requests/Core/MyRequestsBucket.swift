import Foundation

/// The three My Requests sections (and filters), derived purely from
/// `RequestDisplayState` so bucketing and chip color can never disagree.
/// Requests that need the user sit above finished ones.
/// A user's cancellation drops off the list. An administrator closing
/// the outstanding copies leaves a record the requester can inspect.
enum MyRequestsBucket: CaseIterable {
    case inMotion
    case needsAttention
    case landed

    var title: LocalizedStringResource {
        switch self {
        case .inMotion: .requestsBucketInProgress
        case .needsAttention: .requestsBucketNeedsYou
        case .landed: .requestsBucketAvailable
        }
    }

    var systemImage: String {
        switch self {
        case .inMotion: "arrow.down.circle"
        case .needsAttention: "exclamationmark.circle"
        case .landed: "checkmark.circle"
        }
    }

    init?(_ state: RequestDisplayState) {
        switch state {
        case .pending, .onTheWay: self = .inMotion
        case .inLibrary: self = .landed
        case .needsAttention: self = .needsAttention
        case .unavailable: return nil
        }
    }

    /// Groups requests into the ordered buckets, newest-first within each,
    /// omitting empty buckets.
    static func bucket(_ requests: [MediaRequest]) -> [(bucket: MyRequestsBucket, requests: [MediaRequest])] {
        var grouped: [MyRequestsBucket: [MediaRequest]] = [:]
        for request in requests {
            guard let bucket = request.wasClosed ? .needsAttention : MyRequestsBucket(RequestDisplayState(record: request))
            else { continue }
            grouped[bucket, default: []].append(request)
        }
        return MyRequestsBucket.allCases.compactMap { bucket in
            guard let items = grouped[bucket], !items.isEmpty else { return nil }
            return (bucket, items.sorted { $0.createdAt > $1.createdAt })
        }
    }
}
