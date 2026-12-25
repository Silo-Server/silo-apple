#if os(iOS) || os(tvOS)
import XCTest
@testable import Silo

/// What a hosted report keeps of a request's route and of a failed launch
/// read, and what it must still hide.
final class HostedReportRedactionTests: XCTestCase {
    func testHostedReportKeepsTheRouteOfAFailedRequest() throws {
        for (requested, kept) in [
            ("/api/v2/home/sections", "/api/v2/home/sections"),
            (ConnectionMonitor.healthPath, ConnectionMonitor.healthPath),
            ("/api/v2/profile-avatars/12345", "/api/v2/{id}/{id}"),
            ("/api/v2/catalog/items/12345/collections?token=abc", "/api/v2/catalog/items/{id}/collections"),
            ("/api/v2/settings/values/downloads.default_quality", "/api/v2/settings/values/{id}"),
        ] {
            let captured = HTTPDiagnosticsPath.attribute(forRawPath: requested)
            XCTAssertEqual(try hostedPath(captured), kept, requested)
        }
    }

    /// The report goes to a third party, so only the fixed text of the app's
    /// own routes survives, whatever a call site put in `path`.
    func testHostedReportHidesEverythingInAPathThatIsNotFixedRouteText() throws {
        for (captured, kept) in [
            ("/api/v2/catalog/items/Inception", "/api/v2/catalog/items/{id}"),
            ("/api/v2/catalog/items/tt12345", "/api/v2/catalog/items/{id}"),
            ("/api/v2/profiles/alice/verify-pin", "/api/v2/profiles/{id}/verify-pin"),
            ("/api/v2/catalog/items/0198a8f8-6c2d-7e31-8f44-62d198a10111", "/api/v2/catalog/items/{id}"),
            ("/api/v2/playback/session_abcdefgh/progress", "/api/v2/playback/{id}/progress"),
            ("/api/v2/auth/eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.c2ln", "/api/v2/{id}/{id}"),
            ("/api/v2/catalog/media.example.com", "/api/v2/{id}/{id}"),
            // Words of other routes, where this route has an ID.
            ("/api/v2/profiles/admin/verify-pin", "/api/v2/profiles/{id}/verify-pin"),
            ("/api/v2/catalog/items/watchlist", "/api/v2/catalog/items/{id}"),
            ("/api/v2/home/calendar/search", "/api/v2/{id}/{id}/{id}"),
            // A server behind a reverse proxy: the prefix is the owner's.
            ("/alice-media/api/v2/home/sections", "/{id}/api/v2/home/sections"),
            ("/api/v2/home/api/v2/home/sections", "/{id}/{id}/{id}/api/v2/home/sections"),
        ] {
            XCTAssertEqual(try hostedPath(captured), kept, captured)
        }
        for captured in [
            "/Users/alice/Movies/Inception.mkv",
            "/private/var/mobile/Containers/Data/downloads/items",
            "/home/alice/catalog/items",
            "/api/v2/catalog/items/12345?token=abc",
            "https://media.example.com/api/v2/home/sections",
            "//media.example.com/api/v2/home/sections",
        ] {
            let path = try hostedPath(captured)
            for leak in ["alice", "Inception", "Containers", "12345", "token", "example"] {
                XCTAssertFalse(path.contains(leak), "\(captured) left \(path)")
            }
        }
    }

    /// Only `network.path` keeps a route. Anywhere else a path can't be told
    /// from a file name.
    func testHostedReportStillHidesPathsOutsideTheNetworkPathAttribute() throws {
        let line = try hostedLine(
            category: .lifecycle, message: "opened /api/v2/home/sections",
            attrs: ["reason": .string("/api/v2/home/sections")]
        )
        XCTAssertEqual(line.msg, "opened [redacted_path]")
        XCTAssertEqual(line.attrs?["reason"], .string("[redacted_path]"))
    }

    /// The collector hides `server_…` and `user_…` values too, so the words
    /// the app logs have to avoid that shape.
    func testHostedReportNamesWhyALaunchReadFailed() throws {
        let reason = StartupContentPrefetcher.prefetchFailureReason(APIv2Error.serverUpdateRequired)
        let line = try hostedLine(
            category: .lifecycle, message: "prefetch finished", attrs: ["reason": .string(reason)]
        )
        XCTAssertEqual(line.attrs?["reason"], .string(reason))
    }

    private func hostedPath(_ captured: String) throws -> String {
        let line = try hostedLine(
            category: .network, message: "transport failure", attrs: ["path": .string(captured)]
        )
        guard case .string(let path) = line.attrs?["path"] else {
            XCTFail("The path attribute is gone")
            return ""
        }
        return path
    }

    private func hostedLine(
        category: DiagnosticsLogCategory, message: String, attrs: [String: DiagnosticsJSONValue]
    ) throws -> DiagnosticsLogLine {
        let line = DiagnosticsLogLine(
            ts: "2026-08-11T18:00:00Z", run: "run", lvl: .error, cat: category,
            tag: "HTTP", msg: message, attrs: attrs
        )
        let sanitized = DiagnosticsBundleBuilder.sanitizeHostedLogJSONL(
            try DiagnosticsJSONCoding.makeEncoder().encode(line)
        )
        return try DiagnosticsJSONCoding.makeDecoder().decode(DiagnosticsLogLine.self, from: sanitized)
    }
}
#endif
