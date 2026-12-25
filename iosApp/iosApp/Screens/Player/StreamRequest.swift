import Foundation

/// Resolved media URL plus request headers at the session/Aether boundary.
struct StreamRequest {
    let url: URL
    let headers: [String: String]
    let serverUrl: String
    /// Owner of the credentials resolved for this load, excluding future
    /// access-token rotations. Never recapture a new owner during playback.
    let capturedAuth: CapturedOrdinaryRequestAuth?
    /// The local route `url` was moved to, if any (`LocalRoute`). `serverUrl`
    /// stays the saved address and owns the credentials on both routes.
    var localRoute: LocalRoute? = nil
    /// `url` is the Direct gateway's loopback URL for an opened plan
    /// (``PlaybackGatewayURL``). The gateway sends the media authorization,
    /// so the request carries no credential and no header, never takes the
    /// Local route, and its URL is never logged or shown.
    var isGateway = false

    /// The request for a plan the Direct connections client routes through
    /// its gateway. Nil unless `rawURL` has the gateway's exact shape.
    static func gateway(
        rawURL: String, serverURL: String, capturedAuth: CapturedOrdinaryRequestAuth?
    ) -> StreamRequest? {
        guard let url = PlaybackGatewayURL.admit(rawURL) else { return nil }
        let normalizedServer = serverURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return StreamRequest(url: url, headers: [:], serverUrl: normalizedServer, capturedAuth: capturedAuth,
                             isGateway: true)
    }

    /// The request for media an AirPlay receiver fetches itself. The URL is
    /// signed for this one session, so it goes out as the server named it,
    /// with no header, and may be on a media node's own address.
    static func receiver(
        rawURL: String, serverURL: String, capturedAuth: CapturedOrdinaryRequestAuth?
    ) -> StreamRequest? {
        let normalizedServer = serverURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let server = URL(string: normalizedServer), let serverScheme = server.scheme?.lowercased(),
              let url = URL(string: rawURL.hasPrefix(mediaRoot) ? normalizedServer + rawURL : rawURL),
              let scheme = url.scheme?.lowercased(), url.host?.isEmpty == false,
              url.user == nil, url.password == nil,
              // A server on https never sends its media over plain http.
              scheme == "https" || (scheme == "http" && serverScheme == "http"),
              // The Direct gateway is on this device.
              PlaybackGatewayURL.admit(url.absoluteString) == nil else { return nil }
        return StreamRequest(url: url, headers: [:], serverUrl: normalizedServer, capturedAuth: capturedAuth)
    }

    /// This request with its media moved to `route`'s local origin, when the
    /// route belongs to the credential owner's server and the media is on the
    /// saved origin. A proxy-node origin or a local file stays as it is.
    func routed(over route: LocalRoute?) -> StreamRequest {
        guard let route, localRoute == nil, !isGateway,
              let owner = capturedAuth, owner.account.serverId == route.serverID,
              LocalRoute.origin(of: serverUrl) == route.savedOrigin,
              let local = route.localURL(for: url) else { return self }
        return StreamRequest(url: local, headers: headers, serverUrl: serverUrl, capturedAuth: capturedAuth, localRoute: route)
    }

    /// Keep a Local stream's subtitles and fonts on its route for the entire
    /// load. Switching to Direct only keeps that load, including its registered
    /// tracks and their credential scope (Silo rule 5). A proxy stream's
    /// sidecars stay on the API server. Gateway plans name their sidecars
    /// on the gateway itself.
    struct SubtitleSource: Sendable, Equatable {
        /// The saved address, which owns the credentials.
        let serverURL: String
        /// The Local route the requests take, if any.
        let route: LocalRoute?
        /// The plan plays through the Direct gateway, which serves its
        /// subtitle files and font bundles too and takes no credentials.
        var usesGateway = false

        /// The address the requests' credentials are scoped to, as the
        /// stream's are to the address the stream is on.
        var origin: String { route?.localOrigin ?? serverURL }

        /// A subtitle or font route the plan names, as it is fetched. For a
        /// plan on the gateway, nothing but a gateway URL. For any other,
        /// nothing but an API route of the saved address, which is all the
        /// stream's own resolver accepts.
        func resolve(_ raw: String) -> URL? {
            if usesGateway { return PlaybackGatewayURL.admit(raw) }
            return StreamRequest.resolve(
                rawURL: raw, serverURL: serverURL, additionalHeaders: [:], accessToken: nil,
                requiresHeaderAuthenticatedMedia: true
            ).map { routed($0.url) }
        }

        /// `url`, a subtitle file or font bundle of the saved address, as it
        /// is fetched.
        func routed(_ url: URL) -> URL {
            route?.localURL(for: url) ?? url
        }
    }

    var subtitleSource: SubtitleSource {
        SubtitleSource(serverURL: serverUrl, route: localRoute, usesGateway: isGateway)
    }

    /// Resolve the server's engine-neutral transport without allowing the
    /// user's API credential to cross an origin boundary. Header-authenticated
    /// V3 deliberately accepts only the two API-local v2 media route families
    /// the server contract promises (`/api/v2/stream/...` and
    /// `/api/v2/playback/transcode/...`); an absolute URL is a contract
    /// violation even when it happens to name the same host.
    ///
    /// `authorized_media_origins_v1` is the one negotiated exception: an
    /// attempt that opted in may receive absolute media URLs on a
    /// server-designated proxy origin. Only the `/stream/v3/{session}` family
    /// is accepted there, only `seek` may qualify it. `authorizedMediaOriginSessionId`
    /// carries both the opt-in and the pin: a non-nil, non-empty value means the
    /// attempt negotiated `authorized_media_origins_v1` and absolute proxy URLs
    /// are allowed, pinned to exactly this session — a plan cannot point the
    /// bearer at some other session's grant. Nil (or empty) means origins are
    /// not allowed at all, identical to behavior before the feature existed.
    /// Everything else — including every relative URL and every non-negotiated
    /// attempt — keeps the API-origin rule byte-for-byte.
    static func resolve(
        rawURL: String,
        serverURL: String,
        additionalHeaders: [String: String],
        accessToken: String?,
        requiresHeaderAuthenticatedMedia: Bool,
        authorizedMediaOriginSessionId: String? = nil,
        capturedAuth: CapturedOrdinaryRequestAuth? = nil
    ) -> StreamRequest? {
        let raw = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }

        let normalizedServer = serverURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        if raw.hasPrefix("file://") {
            guard !requiresHeaderAuthenticatedMedia, let fileURL = URL(string: raw) else {
                return nil
            }
            return StreamRequest(url: fileURL, headers: [:], serverUrl: normalizedServer, capturedAuth: nil)
        }

        guard let baseURL = URL(string: normalizedServer),
              ["http", "https"].contains(baseURL.scheme?.lowercased() ?? ""),
              baseURL.host != nil,
              baseURL.user == nil,
              baseURL.password == nil else {
            return nil
        }

        let resolvedURL: URL
        // A validated proxy-origin URL is by definition a different origin than
        // the API server, so it is the only value that may skip the same-origin
        // check below. Its own validation is stricter in exchange.
        var isAuthorizedMediaOrigin = false
        let trimmedSessionId = authorizedMediaOriginSessionId?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if requiresHeaderAuthenticatedMedia,
           let sid = trimmedSessionId,
           !sid.isEmpty,
           raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            guard let proxyURL = Self.authorizedMediaOriginURL(
                raw,
                sessionId: sid,
                serverScheme: baseURL.scheme?.lowercased() ?? ""
            ) else {
                return nil
            }
            resolvedURL = proxyURL
            isAuthorizedMediaOrigin = true
        } else if requiresHeaderAuthenticatedMedia {
            guard !raw.contains("://"),
                  !raw.hasPrefix("//"),
                  let components = URLComponents(string: raw),
                  components.scheme == nil,
                  components.host == nil,
                  Self.isAllowedHeaderAuthenticatedMediaPath(components.percentEncodedPath),
                  Self.hasAllowedHeaderAuthenticatedMediaQuery(
                      path: components.percentEncodedPath,
                      items: components.queryItems ?? []
                  ),
                  components.fragment == nil else {
                return nil
            }
            guard let resolved = URL(string: normalizedServer + raw) else {
                return nil
            }
            resolvedURL = resolved
        } else if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            guard let resolved = URL(string: raw), Self.hasSameOrigin(resolved, baseURL) else {
                return nil
            }
            resolvedURL = resolved
        } else {
            // v2 decisions mint API-rooted media URLs; a bare relative path
            // names no API version and is refused rather than guessed.
            guard raw.hasPrefix(Self.mediaRoot) else { return nil }
            guard let resolved = URL(string: normalizedServer + raw) else { return nil }
            resolvedURL = resolved
        }

        guard isAuthorizedMediaOrigin || Self.hasSameOrigin(resolvedURL, baseURL) else { return nil }
        var headers = additionalHeaders.filter {
            $0.key.caseInsensitiveCompare("Authorization") != .orderedSame
        }
        if let accessToken, !accessToken.isEmpty {
            headers["Authorization"] = "Bearer \(accessToken)"
        }
        return StreamRequest(url: resolvedURL, headers: headers, serverUrl: normalizedServer, capturedAuth: capturedAuth)
    }

    /// The absolute form `authorized_media_origins_v1` permits. The server may
    /// designate any origin, so nothing about the host is checked beyond it
    /// being a credential-free `http(s)` origin — the path, query and session
    /// identity carry the whole contract, and the bearer only ever travels to a
    /// URL the current plan named for the current session.
    ///
    /// Scheme policy: `https` is always accepted. `http` is accepted only when
    /// the API server itself is `http` — a self-hosted http deployment already
    /// sends the bearer to the http API origin, so an http proxy adds no new
    /// exposure, but an https deployment must never be downgraded to a
    /// cleartext proxy origin.
    private static func authorizedMediaOriginURL(
        _ raw: String,
        sessionId: String,
        serverScheme: String
    ) -> URL? {
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || (scheme == "http" && serverScheme == "http"),
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.fragment == nil,
              isAllowedAuthorizedMediaOriginPath(
                  components.percentEncodedPath,
                  sessionId: sessionId
              ),
              hasAllowedAuthorizedMediaOriginQuery(components.queryItems ?? []),
              let url = components.url else {
            return nil
        }
        return url
    }

    /// `/stream/v3/{session}`, `/stream/v3/{session}/master.m3u8` and
    /// `/stream/v3/{session}/segment/{name}` — nothing else, and never a
    /// session other than the attempt's own.
    static func isAllowedAuthorizedMediaOriginPath(_ path: String, sessionId: String) -> Bool {
        let lowered = path.lowercased()
        guard !lowered.contains("%2f"),
              !lowered.contains("%5c"),
              !path.contains("\\") else {
            return false
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard segments.count >= 4, segments[0].isEmpty else { return false }
        let decoded = segments.map { $0.removingPercentEncoding ?? $0 }
        guard decoded.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return false
        }
        guard decoded[1] == "stream", decoded[2] == "v3" else { return false }
        guard decoded[3] == sessionId else { return false }
        switch segments.count {
        case 4:
            return true
        case 5:
            return decoded[4] == "master.m3u8"
        case 6:
            return decoded[4] == "segment"
        default:
            return false
        }
    }

    /// Absolute media URLs carry the media family's seek-only query contract.
    /// The subtitle-artifact identifiers allowed on API-origin paths are
    /// deliberately not accepted here: proxies never serve subtitle artifacts.
    private static func hasAllowedAuthorizedMediaOriginQuery(_ items: [URLQueryItem]) -> Bool {
        guard !items.isEmpty else { return true }
        var seenNames = Set<String>()
        for item in items {
            guard seenNames.insert(item.name).inserted,
                  item.name == "seek",
                  let value = item.value,
                  let seconds = Double(value),
                  seconds.isFinite,
                  seconds >= 0 else {
                return false
            }
        }
        return true
    }

    /// Every server-minted media, subtitle and font URL lives under this root.
    static let mediaRoot = "/api/v2/"

    static func isAllowedHeaderAuthenticatedMediaPath(_ path: String) -> Bool {
        guard path.hasPrefix(mediaRoot + "stream/") || path.hasPrefix(mediaRoot + "playback/transcode/") else {
            return false
        }
        let lowered = path.lowercased()
        guard !lowered.contains("%2f"),
              !lowered.contains("%5c"),
              !path.contains("\\") else {
            return false
        }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { segment in
            let decoded = String(segment).removingPercentEncoding ?? String(segment)
            return decoded != "." && decoded != ".."
        }
    }

    /// The V3 progressive-remux contract uses one non-secret `seek` value to
    /// anchor the media transport. The subtitle artifact family
    /// (`/api/v2/stream/<session>/subtitles/...`, including its `/fonts` variant)
    /// additionally carries `file_id` and one subtitle identity: an embedded
    /// stream index, external file key, or downloaded subtitle ID. These pin
    /// the selected track when inventory order changes; they are not credentials
    /// or signed grants. Every other query field is rejected in
    /// header-authenticated mode — and duplicates are rejected too — so an old
    /// or compromised server cannot smuggle a signed media credential into
    /// Aether's source URL. Media (non-subtitle) routes keep the seek-only rule.
    static func hasAllowedHeaderAuthenticatedMediaQuery(
        path: String,
        items: [URLQueryItem]
    ) -> Bool {
        guard !items.isEmpty else { return true }
        let allowsSubtitleArtifactIdentifiers = isSubtitleArtifactPath(path)
        var seenNames = Set<String>()
        var hasSubtitleIdentity = false
        for item in items {
            guard seenNames.insert(item.name).inserted, let value = item.value else {
                return false
            }
            switch item.name {
            case "seek":
                guard let seconds = Double(value), seconds.isFinite, seconds >= 0 else {
                    return false
                }
            case "file_id":
                guard allowsSubtitleArtifactIdentifiers, isNonNegativeInteger(value) else {
                    return false
                }
            case "downloaded_subtitle_id", "embedded_stream_index":
                guard allowsSubtitleArtifactIdentifiers, !hasSubtitleIdentity,
                      isNonNegativeInteger(value) else {
                    return false
                }
                hasSubtitleIdentity = true
            case "external_subtitle_key":
                guard allowsSubtitleArtifactIdentifiers, !hasSubtitleIdentity,
                      value.utf8.count == 64,
                      value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                    return false
                }
                hasSubtitleIdentity = true
            default:
                return false
            }
        }
        return true
    }

    /// Matches the server's subtitle artifact shapes
    /// `/api/v2/stream/<session>/subtitles/<index><ext>` and
    /// `/api/v2/stream/<session>/subtitles/<index>/fonts`.
    private static func isSubtitleArtifactPath(_ path: String) -> Bool {
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count >= 7 else { return false }
        return segments[0].isEmpty
            && segments[1] == "api"
            && segments[2] == "v2"
            && segments[3] == "stream"
            && !segments[4].isEmpty
            && segments[5] == "subtitles"
            && !segments[6].isEmpty
    }

    private static func isNonNegativeInteger(_ value: String) -> Bool {
        !value.isEmpty
            && value.allSatisfy { $0.isASCII && $0.isNumber }
            && Int(value) != nil
    }

    static func hasSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard lhs.scheme?.lowercased() == rhs.scheme?.lowercased(),
              lhs.host?.lowercased() == rhs.host?.lowercased() else {
            return false
        }
        return effectivePort(lhs) == effectivePort(rhs)
    }

    private static func effectivePort(_ url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "http": return 80
        case "https": return 443
        default: return nil
        }
    }
}
