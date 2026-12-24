#if os(iOS) || os(tvOS)
import Foundation

/// Replaces private-looking URL path segments with `{id}`.
///
/// Used at emission time by network instrumentation and at build time for
/// hosted bundles. The hosted collector's privacy scanner rejects an entire
/// report when any `network.path` attribute carries a numeric, UUID, hex, or
/// opaque segment, and self-hosted evidence full of raw ids cannot be
/// correlated by route either.
///
/// Two entry points, deliberately not the same:
///
/// * ``template(_:)`` / ``isPrivateSegment(_:)`` are the *hosted bundle* rules,
///   the four regexes hosted bundles are built with. Their output is
///   already-accepted evidence; do not change these.
/// * ``templatedPath(for:)`` / ``templatedPath(forRawPath:)`` are the
///   *emission* rules. They are strictly more aggressive, because a path this
///   app writes into `network.path` has to pass
///   `silo-diagnostics/src/privacy.ts` `hasPrivatePathSegment` on the first try
///   — one raw id rejects the whole bundle. Everything the collector treats as
///   private is templated here, including cases the bundle-builder regexes
///   miss: unanchored/any-version UUIDs, dotted sub-parts (`12345.json`),
///   `PRIVATE_ID_SEGMENT` prefixes (`session_…`, `item_…`), percent-encoding,
///   and `.`/`..`.
///
/// Mirrors privacy.ts `UUID_VALUE`, `PRIVATE_ID_SEGMENT`, `HEX_ID_SEGMENT`,
/// `OPAQUE_ID_SEGMENT`, `TEMPLATE_SEGMENT`, and `SAFE_VERSION_SEGMENT`. When
/// that file changes, change this one with it.
enum DiagnosticsPathTemplate {
    /// The placeholder emitted for a private segment. Matches the collector's
    /// `TEMPLATE_SEGMENT` (`^\{[a-z][a-z0-9_]*\}$`), which is always accepted.
    static let placeholder = "{id}"

    // MARK: - Hosted bundle rules

    /// Templates every private segment of an already-clean path, using the
    /// hosted-bundle segment rules.
    ///
    /// The input must not contain a query or fragment —
    /// `DiagnosticsBundleBuilder` feeds it a `percentEncodedPath`. Emission-time
    /// callers want ``templatedPath(for:)`` instead.
    static func template(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: false)
            .map { segment in
                let candidate = String(segment)
                return isPrivateSegment(candidate) ? placeholder : candidate
            }
            .joined(separator: "/")
    }

    /// Whether a single path segment looks like a private identifier under the
    /// hosted-bundle rules.
    static func isPrivateSegment(_ value: String) -> Bool {
        let range = NSRange(location: 0, length: (value as NSString).length)
        return anchoredUUIDSegmentRegex.firstMatch(in: value, range: range) != nil
            || numericSegmentRegex.firstMatch(in: value, range: range) != nil
            || hexSegmentRegex.firstMatch(in: value, range: range) != nil
            || opaqueSegmentRegex.firstMatch(in: value, range: range) != nil
    }

    // MARK: - Hosted route

    /// The route in a captured `network.path`, for a hosted report: `{id}` in
    /// every place that isn't fixed text of a route the app requests. Nil when
    /// the value isn't an API path, such as a file path or a URL.
    ///
    /// Matched against whole routes, because neither the shape of a segment
    /// nor the word in it can tell a route from a title or a username.
    static func hostedRoute(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.contains("?"), !path.contains("#") else { return nil }
        let segments = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard let api = segments.lastIndex(of: "api") else { return nil }
        let request = Array(segments[(api + 1)...])
        guard request.first == "v1" || request.first == "v2" else { return nil }
        let matches = (hostedRoutes[request.count] ?? []).filter { route in
            zip(route, request).allSatisfy { $0 == $1 || $0 == placeholder }
        }
        func fixedCount(_ route: [Substring]) -> Int { zip(route, request).count { $0 == $1 && $0 != placeholder } }
        let route = matches.max { fixedCount($0) < fixedCount($1) }
        let kept = request.enumerated().map { index, segment in
            index == 0 || route?[index] == segment ? String(segment) : placeholder
        }
        // Before the API root is the address of the owner's reverse proxy.
        return "/" + (segments[..<api].map { _ in placeholder } + ["api"] + kept).joined(separator: "/")
    }

    /// Every route the app requests, by length, from the API version on. The
    /// emission rules hide some fixed text too, such as `profile-avatars`.
    private static let hostedRoutes: [Int: [[Substring]]] = {
        let mutations = APIv2MutationCatalog.operations.map { String($0.template.dropFirst("/api/".count)) }
        let others = otherRoutes.split(whereSeparator: \.isWhitespace).map { "v2/\($0)" }
        let routes: [[Substring]] = (mutations + others + ["v1/health"]).map { route in
            route.split(separator: "/").map {
                $0.hasPrefix("{") || isEmissionPrivateSegment(String($0)) ? placeholder[...] : $0
            }
        }
        return Dictionary(grouping: routes, by: \.count)
    }()

    /// The routes that aren't in `APIv2MutationCatalog`. A new one left out
    /// only reads as `{id}` in a hosted report.
    private static let otherRoutes = """
        account/identities account/identities/link-complete account/identities/link-credentials
        account/identities/link-network account/identities/link-ticket account/me account/password
        account/password/capability admin/catalog/capabilities admin/items/{id}/files
        admin/items/{id}/images admin/items/{id}/match/hints admin/items/{id}/metadata-translation/jobs
        admin/jobs/{id} auth/device auth/device/approve auth/device/cancel auth/device/capability
        auth/device/poll auth/device/start auth/external-sign-in/capabilities auth/login
        auth/network/{id}/sign-in auth/oauth/capabilities auth/oauth/complete auth/oauth/{id}/native/start
        auth/providers auth/refresh auth/sessions auth/signup calendar capabilities/direct-connections
        capabilities/downloads capabilities/metadata-ai capabilities/not-interested
        capabilities/password-reset capabilities/ratings capabilities/title-allowances
        capabilities/unavailable-episodes catalog catalog/box-sets catalog/box-sets/{id} catalog/filters
        catalog/items/{id} catalog/items/{id}/box-set catalog/items/{id}/collections
        catalog/items/{id}/request-state catalog/items/{id}/unavailable-episodes catalog/letters
        catalog/people catalog/people/{id} catalog/search/capabilities catalog/series/{id}/seasons
        catalog/series/{id}/seasons/{id}/episodes catalog/themes/capabilities collections/capabilities
        collections/{id}/items/{id} devices/push/apple/capabilities devices/push/apple/retire
        diagnostics/capabilities downloads/{id}/file downloads/{id}/manifest events/capabilities events/ws
        events/ws-ticket favorites home/capabilities home/layout home/sections home/sections/{id}/items
        images/capabilities library/{id}/collections library/{id}/sections notifications/sync
        onboarding/flow onboarding/state password-resets playback/connection
        playback/sessions/control/capabilities playback/sessions/{id}/control/ws profile/sections
        profile/sections/settings profiles/avatar-catalog profiles/{id}/avatar progress
        recommendations/discover recommendations/similar/{id} requests/detail/{id}/{id} requests/discover
        requests/discover/rows/{id} requests/mine requests/search requests/status sections/recipes
        settings/contract/capabilities settings/overlay-config settings/values/effective
        shuffles/capabilities subtitles/ai/jobs/{id} subtitles/ai/quota subtitles/ai/status
        subtitles/providers/status subtitles/stored/{id}/metadata subtitles/sync/status subtitles/{id}
        subtitles/{id}/sync system/connections system/identity system/info system/setup theme/branding
        user/libraries watch-together/capabilities watch-together/rooms/{id}/picker
        watch-together/rooms/{id}/ws watch/{id} watch/{id}/trickplay watchlist
        """

    // MARK: - Emission rules

    /// Emission-time entry point: the templated path of `url`, with any query
    /// and fragment discarded. Never returns a string containing `?` or `#`.
    static func templatedPath(for url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return templatedPath(forRawPath: url.path)
        }
        return templatedEmissionPath(components.percentEncodedPath)
    }

    /// Emission-time entry point for a path that may still carry a query string
    /// or fragment (e.g. a route assembled as text). Everything from the first
    /// `?` or `#` onward is dropped before templating: a query string must never
    /// reach a log line, and its presence alone fails the hosted privacy scan.
    static func templatedPath(forRawPath rawPath: String) -> String {
        let pathOnly = rawPath.prefix { $0 != "?" && $0 != "#" }
        return templatedEmissionPath(String(pathOnly))
    }

    /// Whether the collector would consider this segment private. Exposed for
    /// tests and for callers assembling a path segment by segment.
    static func isEmissionPrivateSegment(_ value: String) -> Bool {
        if value.isEmpty { return false }
        if matches(templateSegmentRegex, value) || matches(safeVersionSegmentRegex, value) {
            return false
        }
        // Percent-encoding is templated unconditionally: the collector decodes
        // before matching, so an encoded id (or an encoded `/`) is rejected even
        // though the literal form looks harmless here.
        if value.contains("%") || value == "." || value == ".." { return true }
        // The collector tests the whole segment and each dotted/bracketed
        // sub-part, so `12345.json` is rejected on its `12345` part.
        let candidates = [value] + value.components(separatedBy: candidateSeparators)
        return candidates.contains { candidate in
            !candidate.isEmpty && (
                matches(unanchoredUUIDRegex, candidate)
                    || matches(numericSegmentRegex, candidate)
                    || matches(privateIDSegmentRegex, candidate)
                    || matches(hexSegmentRegex, candidate)
                    || matches(opaqueSegmentRegex, candidate)
                    || matches(alphanumericIDSegmentRegex, candidate)
            )
        }
    }

    private static func templatedEmissionPath(_ path: String) -> String {
        let templated = path.split(separator: "/", omittingEmptySubsequences: false)
            .map { segment -> String in
                let candidate = String(segment)
                return isEmissionPrivateSegment(candidate) ? placeholder : candidate
            }
            .joined(separator: "/")
        return templatingReservedLeadingSegment(of: templated)
    }

    /// The collector rejects any path under `/users/`, `/private/`,
    /// `/var/mobile/`, or `/data/user/` — on-device filesystem prefixes, not API
    /// routes. It rejects on the prefix alone, regardless of what follows, so
    /// templating only the private-looking tail segments would not save the
    /// report.
    ///
    /// A filesystem path reaching `network.path` is a call-site bug, and none of
    /// it is correlatable as a route, so template every segment: that both
    /// breaks the rejected prefix and guarantees the home directory name or
    /// container UUID sitting in the tail never ships. Failing closed here keeps
    /// one bad call site from rejecting the whole bundle.
    private static func templatingReservedLeadingSegment(of path: String) -> String {
        let lowercased = path.lowercased()
        let reservedPrefixes = ["/users/", "/private/", "/var/mobile/", "/data/user/"]
        guard reservedPrefixes.contains(where: lowercased.hasPrefix) else { return path }
        // A leading "/" yields an empty first element, which must stay empty so
        // the rejoined path keeps its leading slash.
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
            .enumerated()
            .map { index, segment in
                index == 0 && segment.isEmpty ? "" : placeholder
            }
        return segments.joined(separator: "/")
    }

    private static func matches(_ regex: NSRegularExpression, _ value: String) -> Bool {
        let range = NSRange(location: 0, length: (value as NSString).length)
        return regex.firstMatch(in: value, range: range) != nil
    }

    private static let candidateSeparators = CharacterSet(charactersIn: ".,;:()[]")

    // MARK: - Segment patterns

    /// The hosted-bundle UUID rule: anchored, RFC-version-shaped.
    private static let anchoredUUIDSegmentRegex = try! NSRegularExpression(
        pattern: #"(?i)^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"#
    )
    /// privacy.ts `UUID_VALUE`: unanchored and version-agnostic, so a UUID
    /// embedded in a longer segment still rejects the report.
    private static let unanchoredUUIDRegex = try! NSRegularExpression(
        pattern: #"(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#
    )
    private static let numericSegmentRegex = try! NSRegularExpression(
        pattern: #"^[0-9]+$"#
    )
    private static let hexSegmentRegex = try! NSRegularExpression(
        pattern: #"(?i)^[0-9a-f]{16,}$"#
    )
    private static let opaqueSegmentRegex = try! NSRegularExpression(
        pattern: #"^[A-Za-z0-9_-]{20,}$"#
    )
    /// privacy.ts `PRIVATE_ID_SEGMENT`.
    private static let privateIDSegmentRegex = try! NSRegularExpression(
        pattern: #"(?i)^(?:ps|playback|session|file|item|media|plan|attempt|profile|account|user|device|content|library|request|req|correlation|server|subtitle|track|run)[_-][a-z0-9_-]{4,}$"#
    )
    /// Not a collector rule — an emission-side tightening. ULIDs and other
    /// short base32/base36 ids (`/v1/reports/01H8XK3P2Q`) are too short for
    /// `OPAQUE_ID_SEGMENT` and not hex, so the collector would accept them, but
    /// they are still raw identifiers and a route templated inconsistently
    /// cannot be correlated. Requires both a digit and a letter, which no real
    /// Silo route segment has (`v1` is handled by `SAFE_VERSION_SEGMENT`).
    private static let alphanumericIDSegmentRegex = try! NSRegularExpression(
        pattern: #"^(?=[A-Za-z0-9_-]*[0-9])(?=[A-Za-z0-9_-]*[A-Za-z])[A-Za-z0-9_-]{8,}$"#
    )
    /// privacy.ts `TEMPLATE_SEGMENT` — an already-templated segment.
    private static let templateSegmentRegex = try! NSRegularExpression(
        pattern: #"^\{[a-z][a-z0-9_]*\}$"#
    )
    /// privacy.ts `SAFE_VERSION_SEGMENT` — `v1`, `v2`, …
    private static let safeVersionSegmentRegex = try! NSRegularExpression(
        pattern: #"(?i)^v[0-9]+$"#
    )
}
#endif
