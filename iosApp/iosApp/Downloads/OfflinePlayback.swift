import Foundation

/// Failure modes for the local offline prepare. Terminal — there is no
/// server to fall back to, so these surface through the player's standard
/// error wall via `errorDescription`.
enum OfflinePlaybackError: LocalizedError {
    case downloadNotFound
    case manifestUnavailable
    case mediaFileMissing

    var errorDescription: String? {
        switch self {
        case .downloadNotFound:
            return AppLanguage.string(.downloadsOfflineErrorNotFound)
        case .manifestUnavailable:
            return AppLanguage.string(.downloadsOfflineErrorManifestMissing)
        case .mediaFileMissing:
            return AppLanguage.string(.downloadsOfflineErrorMediaMissing)
        }
    }
}

/// A locally-synthesized playback bundle plus the identity the player needs
/// to route watch progress into the offline queue instead of a server
/// session.
struct OfflinePreparedPlayback {
    let prepared: PreparedPlayback
    let downloadId: String
    /// Leaf media item id progress is keyed by — the episode id for an
    /// episode download, otherwise the movie content id.
    let mediaItemId: String
    /// Cached poster on disk, so the Now Playing widget gets artwork
    /// without a catalog fetch.
    let posterFileURL: URL?
    /// The file is an MP4 the server remuxed or transcoded, not the source.
    /// Its container metadata needs `OfflinePreparedTrackInventory`.
    let isServerPreparedFile: Bool
    /// The download and scope this playback opened, for recording picks.
    let owner: DownloadManager.OfflinePlaybackOwner
    /// Series-pref key picks are saved under; nil when the series is unknown.
    let trackPrefKey: String?
}

/// Synthesizes the same `PreparedPlayback` the online path produces, but
/// from a stored offline manifest + local media file, so AetherEngine loads
/// with no server session. Aether probes the delivered file itself; the
/// manifest remains authoritative for catalog metadata, chapters,
/// intro/credits markers and downloaded subtitles. Track choices start from
/// the series preference streaming uses (`OfflineTrackPrefs`).
enum OfflinePlaybackBuilder {
    /// Near-end resume points restart from zero, mirroring the session
    /// bridge's suppression window so offline resume feels identical to
    /// the online path.
    private static let nearEndResumeSuppressionSeconds: Double = 5
    /// How long opening a download waits for the series track preferences.
    private static let trackPrefReadLimit: Duration = .seconds(2)

    /// Assemble a fully local `OfflinePreparedPlayback` for a completed
    /// download from the on-device record/manifest/media, so it works in
    /// airplane mode. The only request is a short read of the series track
    /// preferences when the server is reachable.
    @MainActor
    static func loadPreparedPlayback(
        downloadId: String,
        startFromBeginning: Bool,
        resumePositionOverride: Double?
    ) async throws -> OfflinePreparedPlayback {
        let manager = DownloadManager.shared
        guard let record = manager.record(id: downloadId), record.isPlayableOffline else {
            throw OfflinePlaybackError.downloadNotFound
        }
        guard let owner = manager.offlinePlaybackOwner(for: record) else {
            throw OfflinePlaybackError.downloadNotFound
        }
        guard let manifest = await manager.loadManifest(for: record) else {
            throw OfflinePlaybackError.manifestUnavailable
        }
        let trackPrefKey = OfflineTrackPrefs.prefKey(manifest: manifest, recordSeriesId: record.seriesId)
        if let trackPrefKey {
            await manager.refreshTrackPrefs(key: trackPrefKey, owner: owner, limit: trackPrefReadLimit)
        }
        guard manager.isCurrentOfflinePlayback(owner) else {
            throw OfflinePlaybackError.downloadNotFound
        }
        let trackPrefs = manager.trackPrefs
        guard let mediaURL = manager.absoluteMediaURL(for: record),
              FileManager.default.fileExists(atPath: mediaURL.path) else {
            throw OfflinePlaybackError.mediaFileMissing
        }

        let leafId = record.leafMediaItemId
        let progress = manager.localProgress(forMediaItemId: leafId)
        let prepared = makePreparedPlayback(
            leafContentId: leafId,
            manifest: manifest,
            mediaURL: mediaURL,
            subtitleURLs: localSubtitleUrls(record: record, manifest: manifest, manager: manager),
            subtitlePrefs: trackPrefKey.flatMap(trackPrefs.subtitlePrefs(forKey:)),
            audioPref: trackPrefKey.flatMap(trackPrefs.audioPref(forKey:)),
            resumePosition: resolvedResumePosition(
                startFromBeginning: startFromBeginning,
                explicitPosition: resumePositionOverride,
                storedPosition: progress?.position,
                duration: manifest.durationSeconds
            ),
            episodeLabels: record.episodeLabels,
            airDate: record.airDate
        )
        return OfflinePreparedPlayback(
            prepared: prepared,
            downloadId: record.id,
            mediaItemId: leafId,
            posterFileURL: posterFileURL(
                type: manifest.type, progress: progress, spoilers: EpisodeSpoilerPreferences.shared.settings,
                poster: manager.posterImageURL(for: record), seriesPoster: manager.seriesPosterImageURL(for: record)
            ),
            isServerPreparedFile: manifest.isServerPreparedFile,
            owner: owner,
            trackPrefKey: trackPrefKey
        )
    }

    /// An episode's cached poster is a still. Now Playing cannot blur it,
    /// so use only the series poster when the Downloads row would blur it.
    static func posterFileURL(
        type: String, progress: LocalProgressEntry?, spoilers: EpisodeSpoilerSettings,
        poster: @autoclosure () -> URL?, seriesPoster: @autoclosure () -> URL?
    ) -> URL? {
        let state = EpisodeWatchState(played: progress?.completed == true, positionSeconds: progress?.position)
        return SiloMediaType.isEpisode(type) && spoilers.hidesImage(for: state) ? seriesPoster() : poster()
    }

    /// Map the manifest's sidecar subtitles to their cached on-disk files.
    /// Entries whose fetch never completed are skipped rather than surfaced
    /// as broken tracks.
    @MainActor
    private static func localSubtitleUrls(
        record: DownloadRecord,
        manifest: OfflineManifest,
        manager: DownloadManager
    ) -> [SubtitleUrl] {
        var urls: [SubtitleUrl] = []
        for (index, subtitle) in (manifest.subtitles ?? []).enumerated() {
            guard let filename = record.subtitleFilenames[subtitle.fetchUrl],
                  let fileURL = manager.absoluteFileURL(for: record, filename: filename),
                  FileManager.default.fileExists(atPath: fileURL.path) else {
                continue
            }
            urls.append(SubtitleUrl(
                index: index,
                language: subtitle.language,
                codec: subtitle.format,
                label: subtitle.title,
                // Manifest subtitles are always sidecar files, never streams
                // of the downloaded file: `external:{i}`, `downloaded:{id}`,
                // or an `embedded:{i}` ASS/PGS track extracted for a prepared
                // MP4, which a pick saves as the track it was.
                source: subtitle.fetchUrl.contains("/subtitles/embedded:") ? "embedded" : "external",
                forced: subtitle.forced,
                hearingImpaired: subtitle.hearingImpaired,
                url: fileURL.absoluteString
            ))
        }
        return urls
    }

    /// Offline mirror of the session bridge's resume resolution: explicit
    /// "start over" wins, then the caller's position, then the stored local
    /// resume point — with near-end positions restarting from zero.
    private static func resolvedResumePosition(
        startFromBeginning: Bool,
        explicitPosition: Double?,
        storedPosition: Double?,
        duration: Double?
    ) -> Double? {
        if startFromBeginning { return 0 }
        let candidate = [explicitPosition, storedPosition]
            .compactMap { value -> Double? in
                guard let value, value.isFinite, value >= 0 else { return nil }
                return value
            }
            .first
        guard let candidate else { return nil }
        guard let duration, duration.isFinite, duration > 0 else { return candidate }
        return candidate >= max(0, duration - nearEndResumeSuppressionSeconds) ? 0 : candidate
    }

    /// Map the manifest's audio tracks into the catalog `AudioTrack` shape the
    /// player and detail views read.
    ///
    /// `index` is deliberately dropped rather than forwarded. `AudioTrack.index`
    /// means the source stream index, while the manifest's `index` is only the
    /// ordinal within this list. Aether's probe maps that ordinal to the real
    /// source stream identifier immediately before the offline load.
    ///
    /// `embeddedTitle` stays nil because the server already collapsed the
    /// cleaned and embedded titles into one field; echoing the same string back
    /// as both would corrupt the audio-pref signature that compares them
    /// separately.
    private static func audioTracks(from manifest: OfflineManifest) -> [AudioTrack]? {
        manifest.audioTracks.map { tracks in
            tracks.map { track in
                AudioTrack(
                    index: nil,
                    codec: track.codec,
                    channels: track.channels,
                    channelLayout: track.layout,
                    bitrate: track.bitrate,
                    sampleRate: track.sampleRate,
                    language: track.language,
                    title: track.title,
                    embeddedTitle: nil,
                    isDefault: track.isDefault
                )
            }
        }
    }

    /// Overall bitrate in kbps, matching the probed value the server puts on an
    /// online `FileVersion` and keeping offline metadata consistent with the
    /// same file streamed.
    ///
    /// The manifest carries no probed bitrate, so derive the real average from
    /// the delivered file. `targetBitrateKbps` is only a transcode target and
    /// is absent for original downloads, so it is the fallback, not the source.
    /// A sub-second duration would be a corrupt manifest, not real content, and
    /// dividing by it produces a value `Int(_:)` traps on. Both bounds below
    /// keep a bad manifest falling back rather than crashing playback.
    private static func averageBitrateKbps(from manifest: OfflineManifest) -> Int? {
        guard let fileSize = manifest.fileSize, fileSize > 0,
              let duration = manifest.durationSeconds, duration >= 1 else {
            return manifest.targetBitrateKbps
        }
        let kbps = Double(fileSize) * 8 / duration / 1_000
        guard kbps.isFinite, kbps >= 1, kbps < Double(Int32.max) else {
            return manifest.targetBitrateKbps
        }
        return Int(kbps)
    }

    static func makePreparedPlayback(
        leafContentId: String,
        manifest: OfflineManifest,
        mediaURL: URL,
        subtitleURLs: [SubtitleUrl],
        subtitlePrefs: EffectiveSubtitlePrefs? = nil,
        audioPref: AudioPrefRequest? = nil,
        resumePosition: Double?,
        episodeLabels: String? = nil,
        airDate: String? = nil
    ) -> PreparedPlayback {
        // The player's models still key files by integer id. A download plays
        // from its local file, so a non-numeric id only turns off what asks
        // the server about the file: v2 subtitle calls refuse id 0.
        let fileId = Int(manifest.mediaFileId)
        let version = FileVersion(
            fileId: fileId ?? 0,
            fileName: nil,
            resolution: manifest.resolution,
            codecVideo: manifest.codecVideo,
            codecAudio: manifest.codecAudio,
            hdr: manifest.hdr,
            container: manifest.container,
            fileSize: manifest.fileSize,
            duration: manifest.durationSeconds,
            bitrate: averageBitrateKbps(from: manifest),
            // AetherEngine probes the actual downloaded file. The manifest
            // intentionally does not pretend to describe delivered streams.
            videoTracks: nil,
            audioTracks: audioTracks(from: manifest),
            subtitleTracks: nil,
            chapters: manifest.chapters,
            intro: manifest.intro,
            credits: manifest.credits,
            recap: manifest.recap,
            markerSegments: manifest.markerSegments,
            // Without a manifest audio list the player picks by language. The
            // original-language sentinel names no language the player can
            // match; only the server resolves it, so the profile's applies.
            effectiveAudioLanguage: audioPref.map(\.audioLanguage).flatMap {
                $0.isEmpty || PlaybackPrefSentinel.isOriginalLanguage($0) ? nil : $0
            }
        )

        var watchDetail = WatchDetail(
            offlineLeafContentId: leafContentId,
            manifest: manifest,
            version: version,
            subtitlePrefs: subtitlePrefs
        )
        // The manifest carries neither; the download record stored them from
        // the request, so a downloaded game plays under its date.
        watchDetail.episodeLabels = episodeLabels
        watchDetail.airDate = airDate

        let session = PlaybackSessionResponse(
            sessionId: "offline-\(manifest.downloadId)",
            userId: nil,
            profileId: nil,
            mediaFileId: fileId,
            playMethod: "direct",
            position: resumePosition ?? 0,
            isPaused: false,
            streamUrl: mediaURL.absoluteString,
            audioTrackIndex: OfflineTrackPrefs.audioOrdinal(
                tracks: manifest.audioTracks ?? [],
                pref: audioPref,
                sourceOrdinals: !manifest.isServerPreparedFile,
                fallback: manifest.selectedAudioTrackIndex
            ),
            durationSeconds: manifest.durationSeconds,
            timelineOffsetSeconds: 0,
            subtitleUrls: subtitleURLs.isEmpty ? nil : subtitleURLs,
            playbackInfo: nil
        )

        return PreparedPlayback(
            watchDetail: watchDetail,
            selectedVersion: version,
            session: session
        )
    }
}

extension WatchDetail {
    /// Build a `WatchDetail` from a stored offline manifest. `userData` is
    /// nil — the offline resume point is carried on the synthetic session's
    /// `position` instead. `subtitlePrefs` stands in for the server's
    /// `effective_subtitle_*`, so the player's resolver picks the track.
    init(offlineLeafContentId: String, manifest: OfflineManifest, version: FileVersion,
         subtitlePrefs: EffectiveSubtitlePrefs? = nil) {
        contentId = offlineLeafContentId
        type = manifest.type
        title = manifest.title
        year = manifest.year
        overview = manifest.overview
        versions = [version]
        subtitles = nil
        intro = manifest.intro
        credits = manifest.credits
        recap = manifest.recap
        userData = nil
        seriesId = manifest.seriesId
        seriesTitle = manifest.seriesTitle
        seasonNumber = manifest.seasonNumber
        episodeNumber = manifest.episodeNumber
        effectiveSubtitleLanguage = subtitlePrefs?.language
        effectiveSubtitleFallbackLanguage = subtitlePrefs?.fallbackLanguage
        effectiveSubtitleMode = subtitlePrefs?.mode
        // With no settings known, nothing starts: a missing value means on.
        effectiveShowForcedSubtitles = subtitlePrefs == nil ? false : subtitlePrefs?.showForced
        effectiveSubtitleTrackSignature = manifest.isServerPreparedFile
            ? OfflinePreparedTrackInventory.signature(subtitlePrefs?.signature)
            : subtitlePrefs?.signature
    }
}
