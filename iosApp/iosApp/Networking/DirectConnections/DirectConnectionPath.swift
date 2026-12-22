import Foundation
import os
import SiloDirect

/// How an account's media may reach this device. Every account is Automatic:
/// a start takes the direct path when there is one, unless the regular path
/// measured much faster (``DirectRouteComparison``). No screen offers a
/// choice. Direct only refuses every remote path but the direct one; the
/// Local route still counts. It is for debug builds and tests.
enum DirectConnectionPath: String, Sendable {
    case automatic
    case directOnly = "direct_only"

    var engineValue: SiloDirect.ConnectionPath {
        self == .directOnly ? .directOnly : .automatic
    }
}

/// The accounts' Connection paths while the app runs. Nothing is saved, and
/// a "Direct only" an earlier build saved is not read: that account plays as
/// every other does.
struct DirectConnectionPathStore {
    private static let choices = OSAllocatedUnfairLock<[String: DirectConnectionPath]>(initialState: [:])

    func path(for account: AccountSelection) -> DirectConnectionPath {
        Self.choices.withLock { $0[Self.key(for: account)] } ?? Self.initial
    }

    func set(_ path: DirectConnectionPath, for account: AccountSelection) {
        Self.choices.withLock { $0[Self.key(for: account)] = path }
    }

    private static func key(for account: AccountSelection) -> String {
        "\(account.serverId)/\(account.localAccountId)"
    }

    /// The path of an account that nothing set one for. A debug build
    /// launched with `-debugDirectOnly` starts every account on Direct only,
    /// to prove that a play needs no regular path.
    private static var initial: DirectConnectionPath {
        #if DEBUG
        if CommandLine.arguments.contains("-debugDirectOnly") { return .directOnly }
        #endif
        return .automatic
    }
}
