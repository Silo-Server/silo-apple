import Foundation

/// What this device says it plays when it starts a live channel. Every player
/// gets H.264. One that says it takes HEVC gets the source's own video, which
/// the server would otherwise convert (docs/tv-api.md in silo-server, "HEVC
/// channels").
struct LiveTVHEVC: Equatable {
    var maxWidth: Int
    var maxHeight: Int
    /// The HDR the screen in use shows. AVPlayer refuses any other.
    var dynamicRanges: [String] = []
    /// The viewer's limit for this connection, in bits a second.
    var maxBitrate: Int?

    var capabilities: [String: Any] {
        var payload: [String: Any] = [
            "video_codecs": ["hevc"], "dynamic_ranges": dynamicRanges,
            "max_width": maxWidth, "max_height": maxHeight
        ]
        payload["max_bitrate"] = maxBitrate
        return payload
    }

    /// Asked at each start: the screen and the connection can have changed. Nil
    /// for a device, or a server, that does not take it.
    @MainActor static func now() -> LiveTVHEVC? {
        guard LiveTVFeatureStore.shared.takesHEVC,
              let decoder = AppleDecodeCapabilities.videoDecodeAttestation().first(where: { $0.codec == "hevc" && $0.hardware })
        else { return nil }
        let screen = ApplePlaybackHDRAvailability.probe()
        var ranges: [String] = []
        if screen.hdrPlaybackEligible {
            if screen.supportsHDR10 { ranges.append("hdr10") }
            if screen.supportsHLG { ranges.append("hlg") }
        }
        return LiveTVHEVC(maxWidth: decoder.maxWidth, maxHeight: decoder.maxHeight, dynamicRanges: ranges,
                          maxBitrate: PlayerSettings.shared.liveBitrateLimit)
    }
}

extension PlayerSettings {
    /// The viewer's limit for this connection, in bits a second.
    @MainActor var liveBitrateLimit: Int? {
        playbackQualityAxes(for: PlaybackNetworkMonitor.shared.tier).bitrateKbps.flatMap { $0 > 0 ? $0 * 1000 : nil }
    }
}
