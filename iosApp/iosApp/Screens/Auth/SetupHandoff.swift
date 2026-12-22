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
/// host, the port when it isn't the scheme's default, and the path of a
/// server behind a reverse proxy (`example.com/silo`), so two servers on one
/// host look different. No scheme, user info, query or trailing slash. The
/// App Clip's ready screen and the sign-in screen's "Continue as …" both
/// show it, so the two match.
enum SetupAddress {
    static func label(_ server: String) -> String {
        guard let components = URLComponents(string: server), let bare = components.host, !bare.isEmpty else {
            return server
        }
        // An IPv6 address keeps its brackets, so the port stays readable.
        let host = bare.contains(":") && !bare.hasPrefix("[") ? "[\(bare)]" : bare
        let scheme = components.scheme?.lowercased()
        var label = host
        if let port = components.port, !(scheme == "https" && port == 443), !(scheme == "http" && port == 80) {
            label += ":\(port)"
        }
        let path = components.percentEncodedPath
        if path != "/" { label += path.hasSuffix("/") ? String(path.dropLast()) : path }
        return label
    }
}

/// One setup link being followed, from the App Clip or opened in the app:
/// the server it named, its one-time code, what the Clip verified, and when.
/// Server and code live in this one record, written at once, so a code can
/// never pair with another link's server. Kept in the shared App Group so
/// the full app reads it on first launch (an App Clip and its app share the
/// group, and the group survives the Clip being replaced by the app).
struct SetupHandoff: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        /// The server answered with its identity.
        case verified
        /// The Clip couldn't reach it (a home server seen from mobile data,
        /// say), or the link was opened in the app. Setup connects next.
        case pending
    }

    /// A setup code is good for ten minutes from when the page made it. The
    /// app can't know exactly when that was, so it counts from the link
    /// opening, once, and the server has the final say.
    static let codeLifetime: TimeInterval = 10 * 60

    let server: String
    /// The deployment the Clip found at `server`. Sign-in sends the code only
    /// to that same deployment.
    var serverID: String?
    var serverName: String?
    let savedAt: Date
    var state: State
    /// Which link this is. A later result for a link changes only its own
    /// record, and finishing one link never removes a newer one. nil in
    /// records saved before this field (see `id`).
    var linkID: String? = nil
    /// The link's one-time code; nil without one or once it has expired.
    var code: String? = nil
    /// When `code` stops working: one time, never restarted.
    var codeExpires: Date? = nil

    /// The link's identity, also for a record saved before `linkID`.
    var id: String { linkID ?? "saved-\(savedAt.timeIntervalSinceReferenceDate)" }

    /// A link that has just opened, not yet checked.
    static func opened(server: String, code: String?, now: Date = Date(),
                       linkID: String = UUID().uuidString) -> SetupHandoff {
        SetupHandoff(server: server, serverID: nil, serverName: nil, savedAt: now, state: .pending,
                     linkID: linkID, code: code, codeExpires: code == nil ? nil : now.addingTimeInterval(codeLifetime))
    }

    /// The code, while it still works at `now`.
    func usableCode(now: Date = Date()) -> String? {
        guard let code, let codeExpires, codeExpires > now else { return nil }
        return code
    }
}

/// Reads and writes the link record in the shared App Group, where both the
/// Clip and the app can reach it. The code is never logged and goes as soon
/// as it expires or its link is finished. It can't go in the shared Keychain
/// group: iOS refuses to install an App Clip with `keychain-access-groups`.
/// Contract C1 allows the App Group for it.
enum SetupHandoffStore {
    static let appGroup = "group.org.siloserver.silo"
    static let handoffKey = "setup.handoff.v1"
    /// Where builds before the one record kept the code. Only ever removed.
    static let legacyCodeKey = "setup.handoff.code.v1"
    /// A link older than this is ignored: the person has moved on.
    static let maxAge: TimeInterval = 7 * 24 * 60 * 60
    /// How long a link may send the app to setup by itself: a setup code's
    /// ten minutes. Past it, a link that never signed in stops reopening setup.
    static let reopenWindow: TimeInterval = 10 * 60
    static var shared: UserDefaults? { UserDefaults(suiteName: appGroup) }

    static func save(_ handoff: SetupHandoff, defaults: UserDefaults? = shared) {
        guard let defaults, let data = try? JSONEncoder().encode(handoff) else { return }
        defaults.set(data, forKey: handoffKey)
        defaults.removeObject(forKey: legacyCodeKey)
    }

    /// A setup link opened in the installed app: kept the way the Clip keeps
    /// one, so setup connects to it and offers "Continue as …". The server
    /// isn't checked here; setup connects to it next.
    @discardableResult
    static func save(_ link: SetupLink, now: Date = Date(), defaults: UserDefaults? = shared) -> SetupHandoff {
        let handoff = SetupHandoff.opened(server: link.server, code: link.code, now: now)
        save(handoff, defaults: defaults)
        return handoff
    }

    /// The link waiting, if any. A stale one is removed; an expired code is
    /// removed from it, so its bytes don't outlive their ten minutes.
    static func current(now: Date = Date(), defaults: UserDefaults? = shared) -> SetupHandoff? {
        guard let defaults else { return nil }
        defaults.removeObject(forKey: legacyCodeKey)
        guard let data = defaults.data(forKey: handoffKey) else { return nil }
        guard var handoff = try? JSONDecoder().decode(SetupHandoff.self, from: data),
              now.timeIntervalSince(handoff.savedAt) < maxAge, handoff.savedAt <= now.addingTimeInterval(60)
        else {
            defaults.removeObject(forKey: handoffKey)
            return nil
        }
        if handoff.code != nil, handoff.usableCode(now: now) == nil {
            handoff.code = nil
            handoff.codeExpires = nil
            save(handoff, defaults: defaults)
        }
        return handoff
    }

    /// The link that should open setup by itself now: saved within
    /// `reopenWindow`.
    static func fresh(now: Date = Date(), defaults: UserDefaults? = shared) -> SetupHandoff? {
        current(now: now, defaults: defaults).flatMap { now.timeIntervalSince($0.savedAt) < reopenWindow ? $0 : nil }
    }

    static func hasFresh(now: Date = Date(), defaults: UserDefaults? = shared) -> Bool {
        fresh(now: now, defaults: defaults) != nil
    }

    /// Setup's read of the waiting link, left in place until it is finished
    /// (`discard`): a launch that re-routes before sign-in finishes opens
    /// setup again instead of losing it. A server the person brought to
    /// setup another way (`hasPrefill`) wins, and the waiting link goes.
    static func peekForFirstLaunch(hasPrefill: Bool, now: Date = Date(),
                                   defaults: UserDefaults? = shared) -> SetupHandoff? {
        guard !hasPrefill else {
            removeAll(defaults: defaults)
            return nil
        }
        return current(now: now, defaults: defaults)
    }

    // MARK: Changing one link's record

    /// Replaces the record with `handoff` only while it still belongs to
    /// `linkID`, keeping its code and expiry. Returns false, changing
    /// nothing, when a newer link replaced it or it was finished.
    @discardableResult
    static func update(linkID: String, to handoff: SetupHandoff, defaults: UserDefaults? = shared) -> Bool {
        guard let defaults, let existing = stored(defaults), existing.id == linkID else { return false }
        var merged = handoff
        merged.code = existing.code
        merged.codeExpires = existing.codeExpires
        save(merged, defaults: defaults)
        return true
    }

    /// Removes the record, code included, only while it is still `linkID`'s:
    /// that link signed in, can't, or was left. A newer link stays.
    @discardableResult
    static func discard(linkID: String, defaults: UserDefaults? = shared) -> Bool {
        guard let defaults, let existing = stored(defaults), existing.id == linkID else { return false }
        removeAll(defaults: defaults)
        return true
    }

    /// Removes whatever link is waiting, code included.
    static func removeAll(defaults: UserDefaults? = shared) {
        defaults?.removeObject(forKey: handoffKey)
        defaults?.removeObject(forKey: legacyCodeKey)
    }

    private static func stored(_ defaults: UserDefaults) -> SetupHandoff? {
        defaults.data(forKey: handoffKey).flatMap { try? JSONDecoder().decode(SetupHandoff.self, from: $0) }
    }
}
