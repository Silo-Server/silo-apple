import Foundation
#if canImport(AetherEngine)
import AetherEngine
#endif

/// Binds rotating media credentials to the source a validated playback plan
/// named. A playlist or redirect cannot expand that credential scope.
enum PlaybackMediaAuthorization {
    enum ValidationError: Error, Equatable {
        case invalidSourceURL
        case outsideSessionScope
        case credentialOwnerMismatch
    }

    /// Foundation-only so URL admission can be tested without loading Aether.
    struct Scope: Sendable {
        private let sourceURL: URL
        private let sourcePath: [String]
        private let hlsPrefix: [String]?

        init(sourceURL: URL, serverURL: String, sessionID: String) throws {
            guard Self.isSafeComponent(sessionID),
                  let server = URL(string: serverURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let serverComponents = Self.checkedComponents(server),
                  serverComponents.query == nil,
                  let basePath = Self.pathComponents(serverComponents.percentEncodedPath, allowsTrailingSlash: true),
                  let sourceComponents = Self.checkedComponents(sourceURL),
                  Self.hasAllowedQuery(sourceComponents),
                  let path = Self.pathComponents(sourceComponents.percentEncodedPath) else {
                throw ValidationError.invalidSourceURL
            }

            let apiHLS = basePath + ["api", "v2", "playback", "transcode", sessionID, "master.m3u8"]
            let apiProgressive = basePath + ["api", "v2", "stream", sessionID]
            let proxyHLS = ["stream", "v3", sessionID, "master.m3u8"]
            let proxyProgressive = ["stream", "v3", sessionID]
            let apiSource = StreamRequest.hasSameOrigin(sourceURL, server)
                && (path == apiHLS || path == apiProgressive)
            // StreamRequest already validated the server-designated proxy.
            // Recheck the route and prevent a cleartext downgrade here too.
            let proxySource = (path == proxyHLS || path == proxyProgressive)
                && (sourceComponents.scheme?.lowercased() == "https"
                    || serverComponents.scheme?.lowercased() == "http")
            guard apiSource || proxySource else { throw ValidationError.invalidSourceURL }

            self.sourceURL = sourceURL
            self.sourcePath = path
            self.hlsPrefix = path.last == "master.m3u8" ? Array(path.dropLast()) : nil
        }

        func allows(_ url: URL) -> Bool {
            guard StreamRequest.hasSameOrigin(url, sourceURL),
                  let components = Self.checkedComponents(url),
                  let path = Self.pathComponents(components.percentEncodedPath) else {
                return false
            }
            // A transcode carrying its subtitle in the stream answers master.m3u8
            // with a multivariant playlist whose variant and subtitle playlists
            // are the same route under `silo_rendition`. A stream with a
            // rendition per embedded track names each subtitle playlist's track
            // with `silo_track`.
            if hlsPrefix != nil, path == sourcePath, Self.hasRenditionQuery(components) { return true }
            guard Self.hasAllowedQuery(components) else { return false }
            if path == sourcePath { return true }
            guard let hlsPrefix,
                  path.count == hlsPrefix.count + 2,
                  Array(path.prefix(hlsPrefix.count)) == hlsPrefix,
                  path[hlsPrefix.count] == "segment" else {
                return false
            }
            return true
        }

        fileprivate static func checkedComponents(_ url: URL) -> URLComponents? {
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  let host = components.host, !host.isEmpty,
                  components.user == nil, components.password == nil,
                  components.fragment == nil else {
                return nil
            }
            return components
        }

        fileprivate static func pathComponents(_ path: String, allowsTrailingSlash: Bool = false) -> [String]? {
            if path.isEmpty { return [] }
            guard path.hasPrefix("/") else { return nil }
            let lowercased = path.lowercased()
            // Reject encoded path structure before decoding, including a second
            // encoding layer that an intermediary could decode again.
            guard !["%2e", "%2f", "%5c", "%25"].contains(where: lowercased.contains) else {
                return nil
            }
            var segments = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if allowsTrailingSlash, segments.last == "" { segments.removeLast() }
            var decoded: [String] = []
            for segment in segments {
                guard let value = segment.removingPercentEncoding, isSafeComponent(value) else { return nil }
                decoded.append(value)
            }
            return decoded
        }

        fileprivate static func isSafeComponent(_ value: String) -> Bool {
            guard !value.isEmpty, value != ".", value != ".." else { return false }
            return value.utf8.allSatisfy { byte in
                (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                    || byte == 45 || byte == 46 || byte == 95 || byte == 126
            }
        }

        private static func hasRenditionQuery(_ components: URLComponents) -> Bool {
            guard let items = components.queryItems,
                  let rendition = items.first(where: { $0.name == "silo_rendition" }) else { return false }
            switch items.count {
            case 1:
                return ["video", "subtitles"].contains(rendition.value)
            case 2:
                guard rendition.value == "subtitles",
                      let track = items.first(where: { $0.name == "silo_track" })?.value else { return false }
                return isContainerTrackNumber(track)
            default:
                return false
            }
        }

        /// A container track number as the server writes it: decimal, no
        /// leading zero, at most 20 digits.
        private static func isContainerTrackNumber(_ value: String) -> Bool {
            guard let first = value.utf8.first, first != UInt8(ascii: "0"), value.utf8.count <= 20 else { return false }
            return value.utf8.allSatisfy { (48...57).contains($0) }
        }

        private static func hasAllowedQuery(_ components: URLComponents) -> Bool {
            guard let items = components.queryItems, !items.isEmpty else { return true }
            guard items.count == 1, items[0].name == "seek",
                  let value = items[0].value, let seconds = Double(value),
                  seconds.isFinite, seconds >= 0 else {
                return false
            }
            return true
        }
    }

    /// Subtitle artifacts and fonts remain on the API server even when the
    /// media comes from a proxy. They never inherit the proxy's authority.
    struct SubtitleScope: Sendable {
        private let server: URL
        private let prefix: [String]
        private let sessionID: String

        init(serverURL: String, sessionID: String) throws {
            guard Scope.isSafeComponent(sessionID),
                  let server = URL(string: serverURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let components = Scope.checkedComponents(server), components.query == nil,
                  let base = Scope.pathComponents(components.percentEncodedPath, allowsTrailingSlash: true) else {
                throw ValidationError.invalidSourceURL
            }
            self.server = server
            self.sessionID = sessionID
            prefix = base + ["api", "v2", "stream", sessionID, "subtitles"]
        }

        func allows(_ url: URL) -> Bool {
            guard StreamRequest.hasSameOrigin(url, server),
                  let components = Scope.checkedComponents(url),
                  let path = Scope.pathComponents(components.percentEncodedPath),
                  Array(path.prefix(prefix.count)) == prefix else { return false }
            let tail = path.dropFirst(prefix.count)
            guard tail.count == 1 || (tail.count == 2 && tail.last == "fonts") else { return false }
            return StreamRequest.hasAllowedHeaderAuthenticatedMediaQuery(
                path: StreamRequest.mediaRoot + "stream/\(sessionID)/subtitles/" + tail.joined(separator: "/"),
                items: components.queryItems ?? []
            )
        }
    }

    #if canImport(AetherEngine)
    /// The authorization of the subtitle and font requests of `source`. Its
    /// credentials belong to the saved address, and its scope admits only the
    /// address the requests are on: the Local route's when they take it
    /// (``StreamRequest/SubtitleSource``).
    static func makeSubtitleAuthorization(
        source: StreamRequest.SubtitleSource, sessionID: String,
        expectedAuth: CapturedOrdinaryRequestAuth,
        baseHeaders: [String: String], http: HTTPClient
    ) throws -> HTTPRequestAuthorization {
        HTTPRequestAuthorization(resolver: try makeSubtitleResolver(
            source: source, sessionID: sessionID,
            expectedAuth: expectedAuth, baseHeaders: baseHeaders, http: http))
    }

    /// The closure behind ``makeSubtitleAuthorization``.
    static func makeSubtitleResolver(
        source: StreamRequest.SubtitleSource, sessionID: String,
        expectedAuth: CapturedOrdinaryRequestAuth,
        baseHeaders: [String: String], http: HTTPClient
    ) throws -> HTTPRequestAuthorization.Resolver {
        guard ServerRegistry.normalize(url: expectedAuth.account.serverURL)
                == ServerRegistry.normalize(url: source.serverURL) else {
            throw ValidationError.credentialOwnerMismatch
        }
        // The scope below admits the route's address. It must be the route of
        // the owner's own server and saved address, whoever made the source.
        if let route = source.route {
            guard route.serverID == expectedAuth.account.serverId,
                  LocalRoute.origin(of: source.serverURL) == route.savedOrigin else {
                throw ValidationError.credentialOwnerMismatch
            }
        }
        let scope = try SubtitleScope(serverURL: source.origin, sessionID: sessionID)
        return { url, rejectedHeaders in
            guard scope.allows(url) else { throw ValidationError.outsideSessionScope }
            return try await http.mediaRequestHeaders(
                expectedAuth: expectedAuth, baseHeaders: baseHeaders, rejectedHeaders: rejectedHeaders
            )
        }
    }

    /// `transportServerURL` is the local route's origin when the media moved
    /// to it (`StreamRequest.localRoute`): the credentials still belong to
    /// `serverURL`, and the scope admits only the origin the media is on.
    static func make(
        sourceURL: URL,
        serverURL: String,
        transportServerURL: String? = nil,
        sessionID: String,
        expectedAuth: CapturedOrdinaryRequestAuth,
        baseHeaders: [String: String],
        http: HTTPClient
    ) throws -> HTTPRequestAuthorization {
        HTTPRequestAuthorization(resolver: try makeResolver(
            sourceURL: sourceURL,
            serverURL: serverURL,
            transportServerURL: transportServerURL,
            sessionID: sessionID,
            expectedAuth: expectedAuth,
            baseHeaders: baseHeaders,
            http: http
        ))
    }

    /// The closure behind ``make``. Aether keeps an `HTTPRequestAuthorization`'s
    /// closure to itself and asks it only for HLS, so direct play holds this
    /// one and pushes its answers into the engine (`AetherPlaybackController`).
    static func makeResolver(
        sourceURL: URL,
        serverURL: String,
        transportServerURL: String? = nil,
        sessionID: String,
        expectedAuth: CapturedOrdinaryRequestAuth,
        baseHeaders: [String: String],
        http: HTTPClient
    ) throws -> HTTPRequestAuthorization.Resolver {
        guard ServerRegistry.normalize(url: expectedAuth.account.serverURL)
                == ServerRegistry.normalize(url: serverURL) else {
            throw ValidationError.credentialOwnerMismatch
        }
        let scope = try Scope(sourceURL: sourceURL, serverURL: transportServerURL ?? serverURL, sessionID: sessionID)
        return { url, rejectedHeaders in
            guard scope.allows(url) else { throw ValidationError.outsideSessionScope }
            return try await http.mediaRequestHeaders(
                expectedAuth: expectedAuth,
                baseHeaders: baseHeaders,
                rejectedHeaders: rejectedHeaders
            )
        }
    }
    #endif
}
