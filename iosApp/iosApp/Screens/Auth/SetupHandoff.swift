import Foundation

/// A setup link from a Silo web page (contract C1 in silo-server):
///
///     https://<link host>/setup?server=<origin>#code=<one-time code>
///
/// `server` is the server's origin. The optional `code` is a ten-minute,
/// single-use sign-in code; it rides in the fragment so the link host never
/// logs it. Anything else in the link (user info, other query items, other
/// fragment fields) is refused, so a crafted link can't smuggle in more.
struct SetupLink: Equatable, Sendable {
    /// The server origin, in the scan code's one spelling.
    let server: String
    /// The one-time sign-in code, 43 characters of unpadded base64url.
    let code: String?

    init?(_ url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              components.path == "/setup" || components.path == "/setup/",
              let items = components.queryItems, items.count == 1,
              items[0].name == "server", let server = items[0].value,
              ScanCode.isServerAddress(server),
              // An origin: no path prefix.
              URLComponents(string: server)?.path.isEmpty == true
        else { return nil }

        var code: String?
        if let fragment = components.fragment, !fragment.isEmpty {
            let pair = fragment.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2, pair[0] == "code", Self.isAppCode(pair[1]) else { return nil }
            code = pair[1]
        }
        self.server = server
        self.code = code
    }

    /// 32 bytes of unpadded base64url, as the server issues app codes.
    static func isAppCode(_ value: String) -> Bool {
        guard value.utf8.count == 43 else { return false }
        let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)
        // The last character carries 4 bits and 2 zero bits.
        let lastAllowed = Set("AEIMQUYcgkosw048".utf8)
        return value.utf8.dropLast().allSatisfy(alphabet.contains) && lastAllowed.contains(value.utf8.last!)
    }
}

/// A server's address as setup shows it to check where a sign-in goes: the
/// host, and the port when it isn't the scheme's default. No scheme, path or
/// user info. The App Clip's ready screen and the sign-in screen's
/// "Continue as …" both show it, so the two match.
enum SetupAddress {
    static func label(_ server: String) -> String {
        guard let components = URLComponents(string: server), let bare = components.host, !bare.isEmpty else {
            return server
        }
        // An IPv6 address keeps its brackets, so the port stays readable.
        let host = bare.contains(":") && !bare.hasPrefix("[") ? "[\(bare)]" : bare
        let scheme = components.scheme?.lowercased()
        guard let port = components.port,
              !(scheme == "https" && port == 443), !(scheme == "http" && port == 80) else { return host }
        return "\(host):\(port)"
    }
}

/// What the App Clip hands the full app: the server a setup link named,
/// whether the Clip could reach it, and when. Kept in the shared App Group
/// so the full app reads it on first launch (an App Clip and its app share
/// the group, and the group survives the Clip being replaced by the app).
struct SetupHandoff: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        /// The server answered with its identity.
        case verified
        /// The Clip couldn't reach it (a home server seen from mobile data,
        /// say). The app tries again.
        case pending
    }

    let server: String
    let serverID: String?
    let serverName: String?
    let savedAt: Date
    let state: State
    /// The setup link this record came from, so a later result for that
    /// link updates or removes only its own record: a newer link's, or one
    /// the app has already taken, is left alone. nil in records saved before
    /// this field.
    var linkID: String? = nil
}

/// Reads and writes the handoff in the shared App Group, where both the
/// Clip and the app can reach it. The one-time sign-in code is kept apart
/// from the record, never logged, and read once and deleted. It can't go in
/// the shared Keychain group: iOS refuses to install an App Clip with
/// `keychain-access-groups`. Contract C1 allows the App Group for it.
enum SetupHandoffStore {
    static let appGroup = "group.org.siloserver.silo"
    static let handoffKey = "setup.handoff.v1"
    static let codeKey = "setup.handoff.code.v1"
    /// A handoff older than this is ignored: the person has moved on.
    static let maxAge: TimeInterval = 7 * 24 * 60 * 60
    static var shared: UserDefaults? { UserDefaults(suiteName: appGroup) }

    // MARK: Handoff record

    static func save(_ handoff: SetupHandoff, defaults: UserDefaults? = shared) {
        guard let defaults, let data = try? JSONEncoder().encode(handoff) else { return }
        defaults.set(data, forKey: handoffKey)
    }

    /// The handoff, removed as it is read. A stale one is removed and ignored.
    static func take(now: Date = Date(), defaults: UserDefaults? = shared) -> SetupHandoff? {
        guard let defaults, let data = defaults.data(forKey: handoffKey) else { return nil }
        defaults.removeObject(forKey: handoffKey)
        guard let handoff = try? JSONDecoder().decode(SetupHandoff.self, from: data),
              now.timeIntervalSince(handoff.savedAt) < maxAge, handoff.savedAt <= now.addingTimeInterval(60)
        else { return nil }
        return handoff
    }

    /// How long a link may send the app to setup by itself: a setup code's
    /// ten minutes. Past it, a link that never connected stops reopening setup.
    static let reopenWindow: TimeInterval = 10 * 60

    /// Whether a link is waiting that should open setup now, without taking
    /// it: saved within `reopenWindow`.
    static func hasFresh(now: Date = Date(), defaults: UserDefaults? = shared) -> Bool {
        freshServer(now: now, defaults: defaults) != nil
    }

    /// The server of a link waiting within `reopenWindow`, if any.
    static func freshServer(now: Date = Date(), defaults: UserDefaults? = shared) -> String? {
        guard let defaults, let data = defaults.data(forKey: handoffKey),
              let handoff = try? JSONDecoder().decode(SetupHandoff.self, from: data),
              now.timeIntervalSince(handoff.savedAt) < reopenWindow,
              handoff.savedAt <= now.addingTimeInterval(60) else { return nil }
        return handoff.server
    }

    /// Setup's read of the waiting link: its server and its code if still
    /// good, left in place until sign-in for it finishes or the person
    /// backs out (`drop`). A launch that re-routes before then opens setup again
    /// instead of losing the link. A link opened in the app itself
    /// (`hasPrefill`) wins: the waiting one is dropped.
    static func peekForFirstLaunch(hasPrefill: Bool, now: Date = Date(),
                                   defaults: UserDefaults? = shared) -> (server: String, code: String?)? {
        guard !hasPrefill, let defaults, let data = defaults.data(forKey: handoffKey),
              let handoff = try? JSONDecoder().decode(SetupHandoff.self, from: data),
              now.timeIntervalSince(handoff.savedAt) < maxAge, handoff.savedAt <= now.addingTimeInterval(60)
        else {
            drop(defaults: defaults)
            return nil
        }
        return (handoff.server, peekCode(for: handoff.server, now: now, defaults: defaults))
    }

    /// Removes the waiting link and its code: sign-in for it finished, its
    /// code can't sign in, or the person backed out of it.
    static func drop(defaults: UserDefaults? = shared) {
        defaults?.removeObject(forKey: handoffKey)
        deleteCode(defaults: defaults)
    }

    /// A setup link opened in the installed app: kept the way the Clip keeps
    /// one, so setup connects to it and offers "Continue as …". The server
    /// isn't checked here; setup connects to it next.
    static func save(_ link: SetupLink, now: Date = Date(), defaults: UserDefaults? = shared) {
        save(SetupHandoff(server: link.server, serverID: nil, serverName: nil, savedAt: now, state: .pending),
             defaults: defaults)
        if let code = link.code {
            saveCode(code, server: link.server, now: now, defaults: defaults)
        } else {
            deleteCode(defaults: defaults)
        }
    }

    /// The app's first launch: the server the Clip left, and its one-time
    /// code if one came and is still good, if setup should connect to it. A
    /// link the person opened in the app itself (`hasPrefill`) wins, and the
    /// Clip's handoff and code are dropped. The stored code is removed either
    /// way; the caller holds it in memory for the sign-in screen.
    static func takeForFirstLaunch(hasPrefill: Bool, now: Date = Date(),
                                   defaults: UserDefaults? = shared) -> (server: String, code: String?)? {
        let handoff = take(now: now, defaults: defaults)
        guard !hasPrefill, let handoff else {
            deleteCode(defaults: defaults)
            return nil
        }
        return (handoff.server, takeCode(for: handoff.server, now: now, defaults: defaults))
    }

    // MARK: Updating one link's record

    /// Replaces the record with `handoff` only while it still belongs to
    /// `linkID`. Returns false, changing nothing, when a newer link replaced
    /// it or the app already took it.
    @discardableResult
    static func update(linkID: String, to handoff: SetupHandoff, defaults: UserDefaults? = shared) -> Bool {
        guard let defaults, current(defaults)?.linkID == linkID else { return false }
        save(handoff, defaults: defaults)
        return true
    }

    /// Removes the record and its code only while they still belong to
    /// `linkID`.
    @discardableResult
    static func discard(linkID: String, defaults: UserDefaults? = shared) -> Bool {
        guard let defaults, current(defaults)?.linkID == linkID else { return false }
        defaults.removeObject(forKey: handoffKey)
        deleteCode(defaults: defaults)
        return true
    }

    private static func current(_ defaults: UserDefaults) -> SetupHandoff? {
        defaults.data(forKey: handoffKey).flatMap { try? JSONDecoder().decode(SetupHandoff.self, from: $0) }
    }

    // MARK: One-time code

    private struct StoredCode: Codable {
        let code: String
        let server: String
        let expiresAt: Date
    }

    /// Saves the setup link's code for the server it came with. The code
    /// is good for ten minutes from when the page made it; the Clip can't
    /// know exactly when that was, so it counts ten minutes from now and the
    /// server has the final say.
    static func saveCode(_ code: String, server: String, now: Date = Date(), defaults: UserDefaults? = shared) {
        guard let defaults,
              let data = try? JSONEncoder().encode(StoredCode(code: code, server: server,
                                                              expiresAt: now.addingTimeInterval(10 * 60)))
        else { return }
        defaults.set(data, forKey: codeKey)
    }

    /// The code for `server`, removed as it is read. Expired or for another
    /// server: removed and nil.
    static func takeCode(for server: String, now: Date = Date(), defaults: UserDefaults? = shared) -> String? {
        guard let defaults, let data = defaults.data(forKey: codeKey) else { return nil }
        defaults.removeObject(forKey: codeKey)
        guard let stored = try? JSONDecoder().decode(StoredCode.self, from: data),
              stored.server == server, stored.expiresAt > now
        else { return nil }
        return stored.code
    }

    /// The code for `server`, left in place. Expired or for another server: nil.
    static func peekCode(for server: String, now: Date = Date(), defaults: UserDefaults? = shared) -> String? {
        guard let defaults, let data = defaults.data(forKey: codeKey),
              let stored = try? JSONDecoder().decode(StoredCode.self, from: data),
              stored.server == server, stored.expiresAt > now
        else { return nil }
        return stored.code
    }

    static func deleteCode(defaults: UserDefaults? = shared) {
        defaults?.removeObject(forKey: codeKey)
    }
}
