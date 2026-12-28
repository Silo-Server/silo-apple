import AVFoundation
#if os(iOS)
import UIKit
#endif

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
    /// bitrate limit, which nothing but a conversion can meet. `lastResort`:
    /// there is no playlist, so a receiver gets the sound alone.
    @MainActor static func now(hevc: LiveTVHEVC?, lastResort: Bool = false) -> LiveTVDirect? {
        guard LiveTVFeatureStore.shared.takesDirect, lastResort || !LiveTVAirPlay.isOn, PlayerSettings.shared.liveBitrateLimit == nil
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
    @MainActor static func now(lastResort: Bool) -> LiveTVForms {
        let hevc = LiveTVHEVC.now()
        return LiveTVForms(hevc: hevc, direct: .now(hevc: hevc, lastResort: lastResort))
    }
}

enum LiveTVAirPlay {
    /// The picture is to go to a receiver, which only AVPlayer can do. Screen
    /// Mirroring has the same sound output, but sends what this screen shows,
    /// so any picture will do. An Apple TV has no receiver: its own AirPlay
    /// outputs are speakers.
    @MainActor static var isOn: Bool {
        #if os(iOS)
        isOn(ports: AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType), isMirrored: isMirrored)
        #else
        false
        #endif
    }

    #if os(iOS)
    static func isOn(ports: [AVAudioSession.Port], isMirrored: Bool) -> Bool {
        ports.contains(.airPlay) && !isMirrored
    }

    /// True for a screen recording too, which then keeps the picture here when
    /// a receiver is chosen.
    @MainActor private static var isMirrored: Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .contains { $0.traitCollection.sceneCaptureState == .active }
    }
    #endif
}
