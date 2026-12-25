import AVFoundation

/// Output-path HDR evidence for Protocol V3 capability reporting and
/// diagnostics.
/// Aether owns display-criteria programming and media routing.
struct ApplePlaybackHDRAvailability: Equatable {
    let hdrPlaybackEligible: Bool
    let supportsHDR10: Bool
    let supportsHLG: Bool
    let supportsDolbyVision: Bool

    var supportsAnyHDRMode: Bool {
        supportsHDR10 || supportsHLG || supportsDolbyVision
    }

    static func probe() -> ApplePlaybackHDRAvailability {
        #if os(macOS)
        let eligible = AVPlayer.eligibleForHDRPlayback
        return ApplePlaybackHDRAvailability(
            hdrPlaybackEligible: eligible,
            supportsHDR10: eligible,
            supportsHLG: eligible,
            supportsDolbyVision: false
        )
        #else
        let modes = AVPlayer.availableHDRModes
        return ApplePlaybackHDRAvailability(
            hdrPlaybackEligible: AVPlayer.eligibleForHDRPlayback,
            supportsHDR10: modes.contains(.hdr10),
            supportsHLG: modes.contains(.hlg),
            supportsDolbyVision: modes.contains(.dolbyVision)
        )
        #endif
    }
}
