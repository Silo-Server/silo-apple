import Foundation

/// `silo://pin?server=<server_id>&url=<origin>&code=<code>`: the server's PIN
/// page's "Open in the Silo app" link for a TV waiting at its PIN prompt.
///
/// The code is a secret. It is only ever sent to a server this device has
/// saved; for any other server the link goes back to that server's own page.
struct PhonePINLink: Equatable, Sendable {
    /// The deployment identity, when the page knew it.
    let serverId: String?
    /// The page's origin, normalized.
    let serverURL: String
    let code: String

    init?(url: URL) {
        guard SiloURLScheme.isAppURL(url), url.host?.lowercased() == "pin",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user == nil, components.password == nil, components.port == nil,
              components.fragment == nil, components.path.isEmpty || components.path == "/" else { return nil }
        let items = components.queryItems ?? []
        /// Nil when the parameter is missing or given twice.
        func value(_ name: String) -> String? {
            let matches = items.filter { $0.name == name }
            return matches.count == 1 ? matches[0].value : nil
        }
        guard items.filter({ $0.name == "server" }).count <= 1,
              let code = value("code"), code.wholeMatch(of: #/[A-Za-z0-9_-]{43}/#) != nil,
              let serverURL = value("url").flatMap(Self.origin) else { return nil }
        self.code = code
        self.serverURL = serverURL
        self.serverId = ServerIdentity.usable(value("server"))
    }

    /// The same page in the browser, for a server this device hasn't saved.
    var webPage: URL? { URL(string: "\(serverURL)/unlock#\(code)") }

    private static func origin(_ raw: String) -> String? {
        guard let parts = URLComponents(string: raw),
              let scheme = parts.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, parts.path.isEmpty || parts.path == "/" else { return nil }
        return ServerRegistry.normalize(url: raw)
    }

    /// The saved server the link means, signed in or not. An identity in the
    /// link wins; a saved server without a recorded one is asked for it. The
    /// address alone matches only while the identities don't disagree. The
    /// link's own address is never contacted.
    func savedServer(among saved: [ServerEntry],
                     probe: (String) async -> ServerIdentityProbeResult) async -> ServerEntry? {
        guard let serverId else { return saved.first { $0.url == serverURL } }
        if let match = saved.first(where: { $0.verifiedServerId == serverId }) { return match }
        var unknown: ServerEntry?
        for server in saved where server.verifiedServerId == nil {
            switch await probe(server.url) {
            case .identity(let identity) where identity == serverId: return server
            case .identity: continue
            case .unsupportedServer, .unreachable: if server.url == serverURL { unknown = server }
            }
        }
        return unknown
    }
}
