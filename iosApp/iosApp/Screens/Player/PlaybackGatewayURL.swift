import AetherEngine
import Foundation

/// A media URL the Silo Direct gateway serves for an open plan:
/// `http://127.0.0.1:<port>/d/<token>/<path>`, where the token is 32
/// lowercase hex characters (contract v1 in the silo-direct repository,
/// step 7). The gateway attaches the media authorization itself, so the
/// player sends these URLs no credential and no app header. The path holds
/// the plan's token: such a URL is never logged, shown, or sent anywhere.
enum PlaybackGatewayURL {
    /// `raw` as a URL when it has the gateway's exact shape; nil for
    /// anything else. A plan that says it runs through the gateway may point
    /// the player only here: plain HTTP to the IPv4 loopback address on an
    /// explicit port, no user information, no fragment, and a path under
    /// `/d/<token>/`.
    static func admit(_ raw: String) -> URL? {
        guard raw.hasPrefix("http://127.0.0.1:"),
              let components = URLComponents(string: raw),
              components.scheme == "http",
              components.host == "127.0.0.1",
              let port = components.port, (1...65_535).contains(port),
              components.user == nil, components.password == nil,
              components.fragment == nil else { return nil }
        let segments = components.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        // "", "d", token, then at least one segment of the plan's own path.
        guard segments.count >= 4, segments[0].isEmpty, segments[1] == "d",
              isToken(segments[2]), !segments[3].isEmpty else { return nil }
        return components.url
    }

    /// Whether `url` has the gateway's shape.
    static func isGateway(_ url: URL) -> Bool {
        admit(url.absoluteString) != nil
    }

    /// The token of every gateway URL in an opened plan's JSON, each once.
    /// A URL's slashes may be written `\/` there.
    static func tokens(inPlan plan: Data) -> [String] {
        let text = String(decoding: plan, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
        var tokens: [String] = []
        for part in text.components(separatedBy: "http://127.0.0.1:").dropFirst() {
            // "<port>/d/<token>/…"
            let segments = part.split(separator: "/", maxSplits: 3, omittingEmptySubsequences: false)
            guard segments.count == 4, UInt16(segments[0]) != nil, segments[1] == "d", isToken(segments[2]) else {
                continue
            }
            let token = String(segments[2])
            if !tokens.contains(token) { tokens.append(token) }
        }
        return tokens
    }

    /// `text` with the token of every gateway URL in it replaced, for an
    /// error message or a log line that quotes a URL the plan gave.
    static func redacted(_ text: String) -> String {
        guard text.contains("127.0.0.1:") else { return text }
        var result = text
        for token in tokens(inPlan: Data(text.utf8)) {
            result = result.replacingOccurrences(of: token, with: "<redacted>")
        }
        return result
    }

    /// Keeps `tokens` out of the player engine's logs, which name the URL
    /// they load. Balanced by ``releaseTokens(_:)`` when the plan closes.
    static func hideTokens(_ tokens: [String]) {
        for token in tokens { EngineLog.registerSecret(token) }
    }

    static func releaseTokens(_ tokens: [String]) {
        for token in tokens { EngineLog.unregisterSecret(token) }
    }

    private static func isToken(_ segment: Substring) -> Bool {
        segment.utf8.count == 32 && segment.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }
}
