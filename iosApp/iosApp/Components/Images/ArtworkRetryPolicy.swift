import Foundation
import Nuke

/// When a visible artwork load that failed is worth trying again.
///
/// - Transport failures and transient server statuses retry after 2 s, 5 s,
///   then 15 s, and then wait for the app to become active again.
/// - 401, 404, and 429 never retry. The server answers an expired artwork
///   signature with 404, so the same URL keeps failing; only a refetched
///   response with a fresh URL fixes it.
enum ArtworkRetryPolicy {
    static let delays: [Duration] = [.seconds(2), .seconds(5), .seconds(15)]

    private static let retryableStatusCodes: Set<Int> = [408, 500, 502, 503, 504]

    /// Network conditions that a later attempt can plausibly get past.
    private static let retryableURLErrorCodes: Set<URLError.Code> = [
        .timedOut,
        .cannotFindHost,
        .cannotConnectToHost,
        .networkConnectionLost,
        .dnsLookupFailed,
        .notConnectedToInternet,
        .internationalRoamingOff,
        .callIsActive,
        .dataNotAllowed,
    ]

    /// The wait before the next attempt after `failedAttempts` consecutive
    /// failures ending in `error`, or nil when the load should stay failed.
    static func delay(afterFailure error: Error, failedAttempts: Int) -> Duration? {
        guard isRetryable(error), delays.indices.contains(failedAttempts - 1) else { return nil }
        return delays[failedAttempts - 1]
    }

    /// Whether the app becoming active should start a fresh load: the
    /// current load failed on a retryable error and loading is allowed.
    static func retriesOnActivation(after error: Error?, loadingEnabled: Bool) -> Bool {
        guard loadingEnabled, let error else { return false }
        return isRetryable(error)
    }

    /// Whether a failed load means the server has no image at this URL, so
    /// a screen that would rather show something else can stop asking for
    /// it this session. Only 404 and 410: a 401, 403, or 429 can pass once
    /// the session or the rate limit recovers.
    static func isKnownMissing(_ error: Error) -> Bool {
        guard case let ImagePipeline.Error.dataLoadingFailed(underlying) = error,
              case let DataLoader.Error.statusCodeUnacceptable(status) = underlying else { return false }
        return status == 404 || status == 410
    }

    static func isRetryable(_ error: Error) -> Bool {
        guard case let ImagePipeline.Error.dataLoadingFailed(underlying) = error else { return false }
        if case let DataLoader.Error.statusCodeUnacceptable(status) = underlying {
            return retryableStatusCodes.contains(status)
        }
        if let urlError = underlying as? URLError {
            return retryableURLErrorCodes.contains(urlError.code)
        }
        return false
    }
}

/// Consecutive retryable failures of one artwork URL.
struct ArtworkRetryBackoff: Equatable {
    private(set) var failedAttempts = 0

    /// Records a failed load and returns the wait before the next attempt,
    /// or nil when the load should stay failed. Cancellation and permanent
    /// failures leave the count alone.
    mutating func delay(afterFailure error: Error) -> Duration? {
        guard ArtworkRetryPolicy.isRetryable(error) else { return nil }
        failedAttempts += 1
        return ArtworkRetryPolicy.delay(afterFailure: error, failedAttempts: failedAttempts)
    }

    /// After a successful load, a new URL, or the app becoming active.
    mutating func reset() {
        failedAttempts = 0
    }
}
