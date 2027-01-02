#if os(iOS) || os(tvOS)
import AetherEngine
import AVFoundation
import Combine
import MediaAccessibility
import UIKit

/// What a player does with the live picture, whichever one shows it.
enum LiveTVMotion {
    /// Loads, or has run dry.
    case waiting
    case moving
    case paused
    /// It cannot go on by itself.
    case failed
}

/// Shows a live channel's own transport stream and keeps what can be rewound to.
@MainActor
protocol LiveTVDirectPicture: AnyObject {
    var onChange: () -> Void { get set }
    var motion: LiveTVMotion { get }
    /// Its first picture is there, also while it is paused.
    var hasPicture: Bool { get }
    /// Also when Play came from the small window.
    var isPlaying: Bool { get }
    /// It failed because the server or the network gave nothing, which says
    /// nothing about the stream.
    var wasNotReached: Bool { get }
    /// As ``LiveTVStreamPlayer/timeline``. Nil where nothing is kept.
    var timeline: (position: Double, seekable: ClosedRange<Double>)? { get }
    /// The video carries closed captions.
    var hasCaptions: Bool { get }
    var showsCaptions: Bool { get set }
    /// `window`: how many seconds to keep for rewind. `switchesScreen`: the TV
    /// was asked for another picture mode and is dark meanwhile.
    func open(_ url: URL, window: Int, plays: Bool, switchesScreen: Bool)
    func close()
    func play()
    func pause()
    func seek(to seconds: Double) async
    #if os(tvOS)
    var audioTracks: [LiveTVAudioTrack] { get }
    func selectAudio(_ id: Int)
    func fit(_ gravity: VideoGravity)
    /// 0 to 1, on top of the TV's own.
    func setVolume(_ volume: Float)
    /// What reaches the screen, for the player's Info and Stats.
    var stats: PlaybackStats? { get }
    #endif
}

#if os(tvOS)
struct LiveTVAudioTrack: Equatable, Identifiable {
    let id: Int
    let name: String
    let detail: String?
    let isSelected: Bool
}

extension LiveTVDirectPicture {
    var audioTracks: [LiveTVAudioTrack] { [] }
    func selectAudio(_ id: Int) {}
    func fit(_ gravity: VideoGravity) {}
    func setVolume(_ volume: Float) {}
    var stats: PlaybackStats? { nil }
}
#endif

/// Aether reads the endless stream, decodes it and keeps it on disk. After a
/// break it asks for the same address again by itself.
@MainActor
final class LiveTVEnginePicture: LiveTVDirectPicture {
    let engine: AetherEngine
    let assSubtitles: ASSSubtitleSession
    let cueHold = SubtitleCueHold()
    var onChange: () -> Void = {}

    private let claim: AetherAudioSessionOwnership.Claim
    private var loading: Task<Void, Never>?
    /// Tells an overtaken load apart.
    private var number = 0
    private var isLoaded = false
    private var hasFailed = false
    /// The engine still tells of the stream before the one just opened.
    private var isStale = false
    private var plays = false
    private var startTime = 0.0
    private var opened: (url: URL, window: Int)?
    private var changes: Set<AnyCancellable> = []

    init() throws {
        engine = try AetherEngine()
        assSubtitles = ASSSubtitleSession(engine: engine)
        assSubtitles.cueHold = cueHold
        // Otherwise a pause outside the app ends what Play goes on with.
        engine.retainsVideoPipelineWhenBackgrounded = true
        claim = AetherAudioSessionOwnership.Claim(engine: engine)
        engine.$state
            .filter { $0 == .loading }
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.isStale = false } }
            .store(in: &changes)
        // The values are read once they are set, not while they change.
        Publishers.MergeMany(
            engine.$state.map { _ in () }.eraseToAnyPublisher(),
            engine.$isBuffering.map { _ in () }.eraseToAnyPublisher(),
            engine.$hasFirstFrameReadyForDisplay.map { _ in () }.eraseToAnyPublisher(),
            engine.$subtitleTracks.map { _ in () }.eraseToAnyPublisher(),
            engine.$audioTracks.map { _ in () }.eraseToAnyPublisher(),
            engine.$activeAudioTrackIndex.map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in
            MainActor.assumeIsolated {
                self?.applyCaptions()
                self?.onChange()
            }
        }
        .store(in: &changes)
    }

    var motion: LiveTVMotion {
        if hasFailed { return .failed }
        if isStale { return .waiting }
        switch engine.state {
        case .error, .ended: return .failed
        case .idle: return isLoaded ? .failed : .waiting
        case .loading, .seeking: return .waiting
        case .paused: return isLoaded ? .paused : .waiting
        case .playing: return !engine.isBuffering && (engine.hasFirstFrameReadyForDisplay || isHeardOnly) ? .moving : .waiting
        }
    }

    /// Outside the app only the sound goes on, and no picture is made.
    private var isHeardOnly: Bool {
        UIApplication.shared.applicationState == .background && isLoaded && engine.currentTime > startTime + 0.2
    }

    var hasPicture: Bool { isLoaded && engine.hasFirstFrameReadyForDisplay }

    var isPlaying: Bool { engine.state == .playing }

    var wasNotReached: Bool {
        guard motion == .failed, let error = engine.errorInfo else { return false }
        return [.sourceRefused, .sourceRateLimited, .liveSourceUnavailable].contains(error.kind)
            || error.underlyingDomain == NSURLErrorDomain
    }

    var timeline: (position: Double, seekable: ClosedRange<Double>)? {
        guard isLoaded, let range = engine.seekableLiveRange else { return nil }
        return (engine.currentTime, range)
    }

    func open(_ url: URL, window: Int, plays: Bool, switchesScreen: Bool) {
        number += 1
        let current = number
        isLoaded = false
        hasFailed = false
        isStale = true
        self.plays = plays
        opened = (url, window)
        #if os(iOS)
        // LiveTVStreamPlayer gives the channel back when it must not go on. The
        // small window goes on whatever the setting says.
        engine.backgroundPlaybackEnabled = true
        #else
        engine.backgroundPlaybackEnabled = PlayerSettings.shared.backgroundPlaybackEnabled
        #endif
        engine.deactivatesAudioSessionOnStop = false
        let options = Self.options(window: window, plays: plays, switchesScreen: switchesScreen)
        loading = Task { [weak self, engine] in
            do {
                try await engine.load(url: url, options: options)
                self?.loaded(current)
            } catch {
                self?.failed(current)
            }
        }
    }

    static func options(window: Int, plays: Bool, switchesScreen: Bool) -> LoadOptions {
        var options = LoadOptions()
        options.isLive = true
        options.autoplay = plays
        options.preferredDecodePath = .software
        options.softwarePathHardwareDecode = true
        // The server begins at a picture and sends what the channel has at
        // once. That is the buffer: skipping to its end would throw it away.
        options.liveSourcePlacesStart = true
        // The server matched this one. Another can be in a language nobody chose.
        options.startsWithFirstAudioTrack = true
        options.dvrWindowSeconds = window > 0 ? Double(window) : nil
        // The sound can be declared before its first packet comes, but a
        // channel without any must not wait long for it.
        options.probesize = 8 << 20
        options.maxAnalyzeDuration = 3_000_000
        options.generatesBackgroundScrubPreviews = false
        // LiveTVStreamPlayer asks the TV for the mode, only when it is another,
        // and the engine then holds picture and sound until the screen is back.
        if switchesScreen { options.displayCriteriaOwner = .host } else { options.suppressDisplayCriteria = true }
        options.deinterlaceMode = PlayerSettings.shared.deinterlaceMode == .software ? .software : .auto
        options.deinterlaceFieldRate = PlayerSettings.shared.deinterlaceFieldRate == .film ? .frame : .field
        return options
    }

    private func loaded(_ load: Int) {
        guard load == number else { return }
        isLoaded = true
        startTime = engine.currentTime
        // Pause or Play can have come while it loaded.
        if plays, engine.state == .paused { engine.play() }
        if !plays, engine.state == .playing { engine.pause() }
        onChange()
    }

    private func failed(_ load: Int) {
        guard load == number else { return }
        hasFailed = true
        onChange()
    }

    func close() {
        number += 1
        loading?.cancel()
        loading = nil
        isLoaded = false
        hasFailed = false
        opened = nil
        showsCaptions = Self.wantsCaptions
        engine.deactivatesAudioSessionOnStop = AetherAudioSessionOwnership.canReleaseSharedSession(excluding: claim)
        engine.stop(finalTeardown: true)
    }

    func play() {
        // Outside the app the engine can have given up its picture.
        if engine.needsForegroundVideoRestore, let opened {
            return open(opened.url, window: opened.window, plays: true, switchesScreen: false)
        }
        plays = true
        engine.play()
    }

    func pause() {
        plays = false
        engine.pause()
    }

    func seek(to seconds: Double) async { await engine.seek(to: seconds) }

    #if os(tvOS)
    var audioTracks: [LiveTVAudioTrack] {
        guard isLoaded else { return [] }
        return engine.audioTracks.enumerated().map { index, track in
            let language = track.language.flatMap { $0.isEmpty || $0 == "und" ? nil : $0 }
                .flatMap { AppLanguage.formattingLocale.localizedString(forLanguageCode: $0) }
            let format = [TrackLabels.audioCodec(track.codec), TrackLabels.audioLayout(channelLayout: track.channelLayout, channels: track.channels)]
                .compactMap { $0 }.joined(separator: " ")
            return LiveTVAudioTrack(
                id: track.id, name: language ?? "\(AppLanguage.string(.optionsTabAudio)) \(LocaleFormat.integer(index + 1))",
                detail: format.isEmpty ? nil : format, isSelected: track.id == engine.activeAudioTrackIndex
            )
        }
    }

    func selectAudio(_ id: Int) { engine.selectAudioTrack(index: id) }

    func setVolume(_ volume: Float) { engine.volume = volume }

    func fit(_ gravity: VideoGravity) { engine.videoGravity = gravity.avGravity }

    var stats: PlaybackStats? {
        guard isLoaded else { return nil }
        return AetherPlaybackStatsProjection.make(
            snapshot: AetherPlaybackStatsSnapshot(engine: engine),
            source: AetherPlaybackStatsSourceMetadata(
                sourceURL: opened?.url, delivery: PlaybackProtocolV3.PlanDelivery.originalHTTP, container: "mpegts",
                playbackRate: 1
            )
        )
    }
    #endif

    // MARK: Captions

    var hasCaptions: Bool { captionTrack != nil }
    var showsCaptions = LiveTVEnginePicture.wantsCaptions { didSet { applyCaptions() } }
    /// Closed captions are in the picture data, or rarely a track of their own.
    private var captionTrack: Int? { engine.subtitleTracks.first { $0.codec == "eia_608" }?.id }

    /// Settings, Accessibility: closed captions are always on.
    private static var wantsCaptions: Bool { MACaptionAppearanceGetDisplayType(.user) == .alwaysOn }

    /// The track appears with the first caption, some time after the picture.
    private func applyCaptions() {
        let isShown = engine.activeSubtitleTrackIndex != nil
        if showsCaptions, let captionTrack, !isShown {
            engine.selectSubtitleTrack(index: captionTrack)
        } else if !showsCaptions, isShown {
            engine.clearSubtitle()
        }
    }
}
#endif
