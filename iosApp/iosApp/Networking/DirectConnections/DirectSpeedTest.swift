import Foundation

/// A finished speed test, as the Direct connections client is told of it
/// (silo-direct contract v1, step 10: every finished test is recorded).
struct DirectSpeedTestReading: Equatable, Sendable {
    enum Path: Equatable, Sendable {
        case regular
        case direct
    }

    let path: Path
    let kbps: Int
    let lowerBound: Bool
    let bytes: Int
    let durationMs: Int
    let startedAt: Date
    /// **Test speed**, as opposed to an automatic test.
    let manual: Bool
    /// URLSession's name for the protocol the test's connection negotiated.
    let networkProtocol: String?
}

extension DirectSpeedTestReading {
    /// What `rate` measured on `path`, in a test that began at `startedAt`.
    init(path: Path, rate: BandwidthProbeMeter.Measurement, startedAt: Date, manual: Bool, networkProtocol: String?) {
        self.init(
            path: path, kbps: rate.kbps, lowerBound: rate.lowerBound, bytes: rate.bytes, durationMs: rate.durationMs,
            startedAt: startedAt, manual: manual, networkProtocol: networkProtocol)
    }
}

/// No direct path was ready for a speed test. Nothing was measured, and a
/// regular reading is never filed in its place.
struct DirectSpeedTestUnavailable: Error, Equatable {}

/// The direct leg of a speed test could not be asked for: the account has
/// no client now or its client is closing, there is no token to authorize
/// the download with, or the bundle refused for a reason other than
/// `not_ready`. It never got as far as having or lacking a path, so it says
/// nothing of one.
struct DirectSpeedTestNotStarted: Error, Equatable {}
