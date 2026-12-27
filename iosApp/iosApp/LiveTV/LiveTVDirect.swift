import AVFoundation

/// What this device takes of a channel's own transport stream, without a
/// playlist (docs/tv-api.md in silo-server, "The stream as it came"). It starts
/// sooner and costs the server nothing, but does not go to an AirPlay receiver.
struct LiveTVDirect: Equatable {
    var videoCodecs: [String]
    /// Any HDR on a screen that takes HDR: the list of its modes can leave HLG
    /// out. LiveTVStreamPlayer asks an Apple TV to match it. Where that is off
    /// and the output is SDR, the system converts the picture.
    var dynamicRanges: [String] = []

    var capabilities: [String: Any] {
        [
            "video_codecs": videoCodecs, "dynamic_ranges": dynamicRanges, "interlaced": true,
            "audio_codecs": ["aac", "aac_latm", "ac3", "eac3", "mp2"]
        ]
    }

    /// Nil for a server without it, on an AirPlay receiver, and under a
    /// bitrate limit, which nothing but a conversion can meet.
    @MainActor static func now(hevc: LiveTVHEVC?) -> LiveTVDirect? {
        guard LiveTVFeatureStore.shared.takesDirect, !LiveTVAirPlay.isOn, PlayerSettings.shared.liveBitrateLimit == nil
        else { return nil }
        return LiveTVDirect(videoCodecs: ["h264", "mpeg2video"] + (hevc == nil ? [] : ["hevc"]),
                            dynamicRanges: hevc != nil && ApplePlaybackHDRAvailability.probe().hdrPlaybackEligible ? ["hdr10", "hlg"] : [])
    }
}

/// What a start may ask for besides H.264 in a playlist, which every player gets.
struct LiveTVForms: Equatable {
    var hevc: LiveTVHEVC?
    var direct: LiveTVDirect?

    var capabilities: [String: Any] {
        var payload = hevc?.capabilities ?? [:]
        payload["direct"] = direct?.capabilities
        return payload
    }

    /// Asked at each start: the screen, the sound output and the connection
    /// can have changed.
    @MainActor static func now() -> LiveTVForms {
        let hevc = LiveTVHEVC.now()
        return LiveTVForms(hevc: hevc, direct: .now(hevc: hevc))
    }
}

enum LiveTVAirPlay {
    /// Only AVPlayer sends video to a receiver. An Apple TV has none: its own
    /// AirPlay outputs are speakers.
    static var isOn: Bool {
        #if os(iOS)
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
        #else
        false
        #endif
    }
}
