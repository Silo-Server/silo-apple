import Foundation

/// Maps detail payload subtitle metadata into the exact candidate shape the
/// player's auto resolver consumes.
///
/// Candidates are ordered external-first to match the Protocol V3 combined
/// ordinal space (externals, then embedded, then downloaded), so an ordinal
/// here is the index a start request sends. The watch detail lists embedded
/// tracks before externals. The resolver ranks embedded tracks above external
/// ones itself and keeps list order only for full ties, so it lands on the
/// same track here as over the plan inventory after load. A disagreement
/// forces a `subtitle_track_changed` replan, and a full engine reload, on
/// every episode start.
enum SubtitleTrackCandidates {
    static func playerTracks(from tracks: [SubtitleTrack]) -> [PlayerTrack] {
        var externalOrdinal = 0
        let combinedOrder = tracks.filter { $0.external == true }
            + tracks.filter { $0.external != true }
        return combinedOrder.map { track in
            let isExternal = track.external == true
            let trackId: Int64
            let sourceIndex: Int?
            if isExternal {
                sourceIndex = externalOrdinal
                trackId = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: externalOrdinal)
                externalOrdinal += 1
            } else {
                // Embedded tracks always resolve: `selectionIndex` reads a
                // missing wire index (`index,omitempty`) as FFmpeg stream 0.
                let index = track.selectionIndex ?? 0
                sourceIndex = nil
                trackId = Int64(index)
            }

            var candidate = PlayerTrack(
                trackId: trackId,
                kind: .sub,
                title: track.title ?? track.embeddedTitle,
                lang: track.language,
                codec: track.codec,
                audioChannelCount: nil,
                bitrate: nil,
                isDefault: track.isDefault ?? false,
                isForced: track.forced ?? false,
                isHearingImpaired: track.hearingImpaired ?? false,
                isExternal: isExternal,
                isSelected: false,
                ffIndex: isExternal ? nil : track.selectionIndex,
                srcId: sourceIndex
            )
            // The auto resolver never picks it, and a default fallback skips it.
            candidate.hasUnsupportedFormat = track.hasUnsupportedFormat
            return candidate
        }
    }
}
