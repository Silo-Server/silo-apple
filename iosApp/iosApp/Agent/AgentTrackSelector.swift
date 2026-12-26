#if DEBUG && (os(iOS) || os(tvOS))
import Foundation

/// A track as the commands list it, from a file's metadata or from the player.
struct AgentTrack: Equatable {
    /// What selects this track. Nil for a subtitle that only the player can
    /// select, such as a separate file.
    let id: Int?
    let language: String?
    let title: String?
    var codec: String? = nil
    var flags: [String] = []

    var json: SettingJSONValue {
        .compact([
            "id": id.map { .int($0) }, "language": language.map { .string($0) }, "title": title.map { .string($0) },
            "codec": codec.map { .string($0) }, "flags": flags.isEmpty ? nil : .array(flags.map { .string($0) }),
        ])
    }

    fileprivate var searchText: String {
        ([title, codec].compactMap { $0 } + flags).joined(separator: " ").lowercased()
    }

    /// A plain language asks for the main track, never a commentary or a
    /// track with only signs.
    fileprivate var isSpecial: Bool {
        flags.contains("forced") || flags.contains("sdh") || searchText.contains("commentary")
    }
}

/// How a command names a track: its `id`, a language (`ja`, `jpn`), text from
/// its title or flags (`commentary`), or both (`en:sdh`).
enum AgentTrackSelector {
    static func track(_ selector: String, in tracks: [AgentTrack]) throws -> AgentTrack {
        let wanted = selector.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let found: AgentTrack? = if let id = Int(wanted) {
            tracks.first { $0.id == id }
        } else {
            named(wanted, in: tracks)
        }
        guard !wanted.isEmpty, let found else {
            let available = tracks.map { track in
                [track.id.map(String.init) ?? "-", track.language ?? "und", track.title ?? ""]
                    .joined(separator: " ").trimmingCharacters(in: .whitespaces)
            }
            throw AgentError("track_not_found",
                             "No track matches \"\(selector)\". Available: \(available.isEmpty ? "none" : available.joined(separator: "; ")).")
        }
        return found
    }

    private static func named(_ wanted: String, in tracks: [AgentTrack]) -> AgentTrack? {
        let parts = wanted.split(separator: ":", maxSplits: 1).map(String.init)
        guard let first = parts.first else { return nil }
        let language = SubtitleDisplayOrder.canonicalLanguageKey(first)
        let inLanguage = tracks.filter {
            language != nil && SubtitleDisplayOrder.canonicalLanguageKey($0.language) == language
        }
        if parts.count == 2 { return inLanguage.first { $0.searchText.contains(parts[1]) } }
        return inLanguage.first { !$0.isSpecial } ?? inLanguage.first ?? tracks.first { $0.searchText.contains(wanted) }
    }
}

extension SettingJSONValue {
    /// An object without the members that have no value.
    static func compact(_ members: [String: SettingJSONValue?]) -> SettingJSONValue {
        .object(members.compactMapValues { $0 })
    }

    static func text(_ value: String?) -> SettingJSONValue? { value.map { .string($0) } }
    static func number(_ value: Int?) -> SettingJSONValue? { value.map { .int($0) } }
    /// Milliseconds are enough, and NaN has no JSON.
    static func seconds(_ value: Double?) -> SettingJSONValue? {
        guard let value, value.isFinite else { return nil }
        return .double((value * 1_000).rounded() / 1_000)
    }
}
#endif
