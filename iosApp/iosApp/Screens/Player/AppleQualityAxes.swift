//
//  AppleQualityAxes.swift
//  Silo (iOS + tvOS + macOS)
//
//  Translation between the single quality id the Apple UI picks from and the
//  two orthogonal values the settings contract stores.
//
//  The contract has no compound quality. `playback.preferred_quality` is an
//  enum of bare resolutions (auto, 480p, 720p, 1080p, 2160p, and the
//  deprecated original, which this client reads as auto) and
//  `playback.max_bitrate_kbps` is a separate nullable bandwidth cap. Apple's
//  ladder — "1080p-high", "720p-medium", "328p" — is not a third axis, only a
//  bitrate written into the resolution string. The server rejects such an id
//  with `invalid_value`, so it is split here. Older builds stored compound ids
//  on the device, and `PlayerSettings` still migrates them through ``split``.
//

import Foundation

/// The contract's two quality axes, as one value.
struct AppleQualityAxes: Equatable {
    /// A member of the contract's `playback.preferred_quality` enum.
    let resolution: String
    /// The `playback.max_bitrate_kbps` cap, or nil for uncapped.
    let bitrateKbps: Int?

    static let auto = AppleQualityAxes(resolution: "auto", bitrateKbps: nil)

    /// Contract enum members this client writes, most to least constrained.
    static let resolutionMembers = ["auto", "480p", "720p", "1080p", "2160p"]

    /// Split one of this client's stored quality ids into the two axes.
    ///
    /// `328p` has no enum member — it predates the contract's ladder. It maps
    /// to `480p` and keeps its 700 kbps cap on the bitrate axis rather than
    /// widening to `auto`: the user asked for the tightest tier, and dropping
    /// the cap would silently uncap their connection.
    static func split(_ qualityId: String) -> AppleQualityAxes {
        let normalized = ApplePlaybackQuality.normalizeStoredId(qualityId)
        if normalized == ApplePlaybackQuality.ultraHDId {
            return AppleQualityAxes(resolution: "2160p", bitrateKbps: nil)
        }
        // Auto is no rung, so it lands in the fallback.
        guard let option = ApplePlaybackQuality.rungs.first(where: { $0.id == normalized }) else {
            return .auto
        }
        let resolution = resolutionMembers.contains(option.resolution) ? option.resolution : "480p"
        return AppleQualityAxes(resolution: resolution, bitrateKbps: option.bitrateKbps)
    }

    /// Recompose the two stored axes into the id this client's pickers use.
    ///
    /// The **resolution axis is authoritative**: the returned tier always names
    /// the resolution that was stored. The bitrate axis only chooses *which
    /// rung of that resolution* — the highest one within the cap, or the
    /// smallest one when the cap sits under all of them.
    ///
    /// It has to work that way because V3 sends the bare resolution and bitrate
    /// cap as separate request fields. A join that traded the resolution away
    /// to fit Apple's local rung table would still change a shared "1080p at
    /// 6 Mbps" preference into 720p. Apple's ladder simply has no 1080p rung
    /// below 8 Mbps; that is a fact about this client's table, not the user's
    /// authored resolution.
    ///
    /// V3 sends the stored bandwidth cap independently of the local rung.
    /// The deprecated `original` joins as `auto`. The contract's 2160p
    /// member remains a resolution-only id without a fabricated 4K bitrate
    /// rung. Unknown resolution members fall back to `auto`.
    static func join(resolution: String?, bitrateKbps: Int?) -> String {
        let resolution = (resolution?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()).flatMap {
            $0.isEmpty ? nil : $0
        } ?? "auto"
        if resolution == "auto" || ApplePlaybackQuality.legacySourceIds.contains(resolution) {
            // A bandwidth cap with no resolution cap has no tier to name: this
            // client's picker is keyed on the resolution axis. The cap remains
            // independent and is sent to V3.
            return ApplePlaybackQuality.autoId
        }
        if resolution == "2160p" {
            return ApplePlaybackQuality.ultraHDId
        }

        // Matched on each tier's *contract* resolution rather than its own
        // label, so 328p — whose contract member is 480p — stays a candidate
        // for a stored 480p and round-trips instead of widening to the 480p
        // tier above it. Any member this build has never seen matches nothing,
        // which is the `auto` fallback.
        let atResolution = ApplePlaybackQuality.rungs.filter {
            split($0.id).resolution == resolution
        }
        guard !atResolution.isEmpty else { return ApplePlaybackQuality.autoId }

        guard let cap = bitrateKbps, cap > 0 else {
            // Uncapped: the best rung this resolution offers.
            return atResolution.max(by: { $0.bitrateKbps < $1.bitrateKbps })?.id
                ?? ApplePlaybackQuality.autoId
        }
        if let withinCap = atResolution.filter({ $0.bitrateKbps <= cap })
            .max(by: { $0.bitrateKbps < $1.bitrateKbps }) {
            return withinCap.id
        }
        // The cap is under every rung this resolution has. The resolution is
        // still what the user asked for and what the request carries, so keep
        // it and take the smallest rung; the cap itself is enforced at request
        // time rather than by silently shrinking the picture.
        return atResolution.min(by: { $0.bitrateKbps < $1.bitrateKbps })?.id
            ?? ApplePlaybackQuality.autoId
    }

    /// Resolve the bandwidth half of the active playback intent.
    ///
    /// A fixed in-player rung is a complete temporary override, so its local
    /// tier replaces the fallback cap. Auto, picked in the player or not,
    /// keeps the fallback: the saved cap for the connection, nil for "No
    /// limit". With no override the exact fallback survives untouched. That
    /// distinction matters for pairs authored by another client: Apple's
    /// local 1080p rung is 8 Mbps, so splitting a stored 1080p/6 Mbps pair
    /// would silently widen it.
    static func resolvedBitrateCap(
        qualityOverride: String?,
        fallbackBitrateKbps: Int?
    ) -> Int? {
        if let qualityOverride,
           ApplePlaybackQuality.protocolV3QualityId(qualityOverride) != ApplePlaybackQuality.autoId {
            return split(qualityOverride).bitrateKbps
        }
        return fallbackBitrateKbps.flatMap { $0 > 0 ? $0 : nil }
    }
}
