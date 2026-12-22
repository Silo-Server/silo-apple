import Foundation

/// A setup link (setup-signin-spec.md, "Setup links"):
///
///     https://connect.siloserver.org/setup#v1.<address>.<code>
///
/// `<address>` is the server address in its one canonical spelling, as
/// unpadded base64url of its UTF-8 text; `<code>` is the 43-character app
/// code (32 bytes, unpadded base64url). The same encoding as the
/// `siloserver.org/join#v1.` link. Both ride in the fragment, so the site
/// never receives them. Only this exact host and path are read, and the
/// decoding is strict: a value has one spelling or is refused.
struct SetupLink: Equatable, Sendable {
    static let host = "connect.siloserver.org"
    static let prefix = "https://connect.siloserver.org/setup#"
    static let version = "v1"
    /// The longest address a link may carry, as the link site reads it.
    static let maxAddressBytes = 2048

    /// The server address, canonical.
    let server: String
    /// The one-time sign-in code, 43 characters of unpadded base64url.
    let code: String?

    init?(_ url: URL) {
        self.init(text: url.absoluteString)
    }

    init?(text: String) {
        guard text.hasPrefix(Self.prefix) else { return nil }
        let parts = text.dropFirst(Self.prefix.count).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == Self.version,
              let addressBytes = Base64URL.decodeStrict(parts[1]),
              addressBytes.count <= Self.maxAddressBytes,
              let address = String(bytes: addressBytes, encoding: .utf8),
              ScanCode.isServerAddress(address),
              let codeBytes = Base64URL.decodeStrict(parts[2]), codeBytes.count == 32
        else { return nil }
        server = address
        code = String(parts[2])
    }

    /// Text that is meant to be a setup link (the setup page on the link
    /// site), so a malformed one is refused rather than read as an address.
    static func isMeantAsSetupLink(_ text: String) -> Bool {
        guard let components = URLComponents(string: text),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == host else { return false }
        return components.path == "/setup" || components.path == "/setup/"
    }

    /// The link for `server` and `code`, as the server writes it. For tests.
    static func make(server: String, code: String) -> String {
        prefix + version + "." + Base64URL.encode(Array(server.utf8)) + "." + code
    }

    /// 32 bytes of unpadded base64url, as the server issues app codes.
    static func isAppCode(_ value: String) -> Bool {
        value.utf8.count == 43 && Base64URL.decodeStrict(Substring(value))?.count == 32
    }
}

/// Unpadded base64url, decoded strictly as the server's `decodeB64` does:
/// only the base64url alphabet (no padding, no line breaks), and unused
/// trailing bits must be zero, so every value has one spelling.
enum Base64URL {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)
    private static let values: [UInt8: UInt8] = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($1, UInt8($0)) })

    static func decodeStrict(_ text: Substring) -> [UInt8]? {
        let input = Array(text.utf8)
        guard input.count % 4 != 1 else { return nil }
        var sextets: [UInt8] = []
        sextets.reserveCapacity(input.count)
        for byte in input {
            guard let value = values[byte] else { return nil }
            sextets.append(value)
        }
        var out: [UInt8] = []
        var index = 0
        while index + 4 <= sextets.count {
            let a = sextets[index], b = sextets[index + 1], c = sextets[index + 2], d = sextets[index + 3]
            out += [a << 2 | b >> 4, (b & 0x0F) << 4 | c >> 2, (c & 0x03) << 6 | d]
            index += 4
        }
        switch sextets.count - index {
        case 2:
            let a = sextets[index], b = sextets[index + 1]
            guard b & 0x0F == 0 else { return nil }
            out.append(a << 2 | b >> 4)
        case 3:
            let a = sextets[index], b = sextets[index + 1], c = sextets[index + 2]
            guard c & 0x03 == 0 else { return nil }
            out += [a << 2 | b >> 4, (b & 0x0F) << 4 | c >> 2]
        default:
            break
        }
        return out
    }

    static func encode(_ bytes: [UInt8]) -> String {
        var out: [UInt8] = []
        var index = 0
        while index < bytes.count {
            let chunk = Array(bytes[index..<min(index + 3, bytes.count)])
            let b0 = chunk[0], b1 = chunk.count > 1 ? chunk[1] : 0, b2 = chunk.count > 2 ? chunk[2] : 0
            out.append(alphabet[Int(b0 >> 2)])
            out.append(alphabet[Int((b0 & 0x03) << 4 | b1 >> 4)])
            if chunk.count > 1 { out.append(alphabet[Int((b1 & 0x0F) << 2 | b2 >> 6)]) }
            if chunk.count > 2 { out.append(alphabet[Int(b2 & 0x3F)]) }
            index += 3
        }
        return String(decoding: out, as: UTF8.self)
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
    /// "Same person, switch to their account" was tried for this link.
    var switchTried: Bool? = nil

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
    /// A link older than this is ignored: the person has moved on.
    static let maxAge: TimeInterval = 7 * 24 * 60 * 60
    /// How long a link may send the app to setup by itself: a setup code's
    /// ten minutes. Past it, a link that never signed in stops reopening setup.
    static let reopenWindow: TimeInterval = 10 * 60
    static var shared: UserDefaults? { UserDefaults(suiteName: appGroup) }

    static func save(_ handoff: SetupHandoff, defaults: UserDefaults? = shared) {
        guard let defaults, let data = try? JSONEncoder().encode(handoff) else { return }
        defaults.set(data, forKey: handoffKey)
    }

    /// The link waiting, if any. A stale one is removed; an expired code is
    /// removed from it, so its bytes don't outlive their ten minutes.
    static func current(now: Date = Date(), defaults: UserDefaults? = shared) -> SetupHandoff? {
        guard let defaults else { return nil }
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
        merged.switchTried = existing.switchTried
        save(merged, defaults: defaults)
        return true
    }

    /// Notes on `linkID`'s record that its account switch was tried.
    static func markSwitchTried(linkID: String, defaults: UserDefaults? = shared) {
        guard let defaults, var record = stored(defaults), record.id == linkID else { return }
        record.switchTried = true
        save(record, defaults: defaults)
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
    }

    private static func stored(_ defaults: UserDefaults) -> SetupHandoff? {
        defaults.data(forKey: handoffKey).flatMap { try? JSONDecoder().decode(SetupHandoff.self, from: $0) }
    }
}
