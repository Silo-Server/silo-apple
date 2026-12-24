#if os(iOS)
import SwiftUI
import UIKit
import XCTest
@testable import Silo

/// Every streaming play on iOS funnels through `AppRouter.presentPlayer`,
/// where one interceptor decides between the engaged TV and the local
/// player. These guard the funnel: an engaged TV takes the request and the
/// local cover never appears; with no TV the cover appears as before; a
/// second Play during the decision cannot slip past it; offline plays
/// prompt instead of silently starting a second player.
@MainActor
final class RemotePlaybackRoutingTests: XCTestCase {
    func testEngagedTVTakesTheRequestAndNoLocalPlayerAppears() async {
        let router = AppRouter()
        var received: [SiloControlPlaybackRequest] = []
        router.remotePlaybackInterceptor = { request, _ in
            received.append(request)
            return true
        }

        router.presentPlayer(contentId: "c1", fileId: 7, startFromBeginning: false, resumePosition: 120)

        await expectEventually("the decision finished") { received.count == 1 && !router.isRoutingRemotePlayback }
        XCTAssertNil(router.presentedPlayer)
        XCTAssertEqual(received.first?.contentId, "c1")
        XCTAssertEqual(received.first?.fileId, 7)
        XCTAssertEqual(received.first?.resumePosition, 120)
    }

    func testNoEngagedTVOpensTheLocalPlayer() async {
        let router = AppRouter()
        router.remotePlaybackInterceptor = { _, _ in false }

        router.presentPlayer(contentId: "c1")

        await expectEventually("local player presented") { router.presentedPlayer?.contentId == "c1" }
    }

    func testWithoutAnInterceptorTheLocalPlayerOpensSynchronously() {
        let router = AppRouter()
        router.presentPlayer(contentId: "c1")
        XCTAssertEqual(router.presentedPlayer?.contentId, "c1")
    }

    func testSecondPlayDuringTheDecisionIsDropped() async {
        let router = AppRouter()
        var calls = 0
        let gate = AsyncGate()
        router.remotePlaybackInterceptor = { _, _ in
            calls += 1
            await gate.wait()
            return true
        }

        router.presentPlayer(contentId: "first")
        router.presentPlayer(contentId: "second")
        await expectEventually("first decision started") { calls == 1 }
        gate.open()
        await expectEventually("the decision finished") { !router.isRoutingRemotePlayback }

        XCTAssertEqual(calls, 1, "the second tap must not reach the interceptor or the local player")
        XCTAssertNil(router.presentedPlayer)
    }

    func testOfflinePlayPromptsWhileATVIsEngagedAndHonoursTheChoice() async {
        let router = AppRouter()
        var sentToTV: [SiloControlPlaybackRequest] = []
        router.isRemotePlaybackEngaged = { true }
        router.remotePlaybackInterceptor = { request, _ in
            sentToTV.append(request)
            return true
        }

        router.presentOfflinePlayer(downloadId: "d1", contentId: "c1", resumePosition: 30)
        XCTAssertNil(router.presentedPlayer)
        XCTAssertEqual(router.pendingOfflinePlayChoice?.presentation.offlineDownloadId, "d1")

        router.confirmOfflinePlayHere()
        XCTAssertEqual(router.presentedPlayer?.offlineDownloadId, "d1")
        XCTAssertNil(router.pendingOfflinePlayChoice)

        router.presentedPlayer = nil
        router.presentOfflinePlayer(downloadId: "d1", contentId: "c1", resumePosition: 30)
        router.sendPendingOfflinePlayToTV()
        await expectEventually("streamed to TV") { sentToTV.count == 1 }
        XCTAssertEqual(sentToTV.first?.contentId, "c1")
        XCTAssertEqual(sentToTV.first?.resumePosition, 30)
        XCTAssertNil(router.presentedPlayer)
    }

    func testOfflinePlayWithoutATVOpensLocallyWithoutPrompting() {
        let router = AppRouter()
        router.isRemotePlaybackEngaged = { false }
        router.presentOfflinePlayer(downloadId: "d1", contentId: "c1")
        XCTAssertNil(router.pendingOfflinePlayChoice)
        XCTAssertEqual(router.presentedPlayer?.offlineDownloadId, "d1")
    }

    func testPlayingADifferentTitleAsksBeforeReplacingWhatTheTVIsPlaying() async {
        let router = AppRouter()
        var sent: [String] = []
        var consents: [SiloControlReplaceConsent?] = []
        router.remotePlaybackInterceptor = { request, replaceConsent in
            sent.append(request.contentId)
            consents.append(replaceConsent)
            return true
        }
        router.remotePlaybackCurrentTitle = { (title: "Oak Street", contentId: "oak", targetName: "Living Room") }

        router.presentPlayer(contentId: "miasma")
        XCTAssertEqual(router.pendingReplaceRemotePlayback?.currentTitle, "Oak Street")
        XCTAssertEqual(router.pendingReplaceRemotePlayback?.targetName, "Living Room")
        XCTAssertNil(router.presentedPlayer, "the local player must never open behind the prompt")
        XCTAssertTrue(sent.isEmpty)

        router.confirmReplaceRemotePlayback()
        await expectEventually("sent after confirmation") { sent == ["miasma"] }
        XCTAssertNil(router.pendingReplaceRemotePlayback)
        XCTAssertEqual(consents, [SiloControlReplaceConsent(contentId: "oak")],
                       "the TV must not ask again after the user agreed here to replace Oak Street")
    }

    /// Same title, so nothing asked here; the TV still asks when another
    /// profile is the one watching it.
    /// They chose the TV, so the title neither starts here nor goes nowhere
    /// without a word.
    func testATVThatLeftWhileTheUserWasAskedIsReported() async {
        let router = AppRouter()
        var reports = 0
        router.remotePlaybackInterceptor = { _, _ in false }
        router.reportEngagedTVLeft = { reports += 1 }
        router.remotePlaybackCurrentTitle = { (title: "Oak Street", contentId: "oak", targetName: "Living Room") }
        router.presentPlayer(contentId: "maple")
        router.confirmReplaceRemotePlayback()
        await expectEventually("the replacement was reported") { reports == 1 }

        router.isRemotePlaybackEngaged = { true }
        router.presentOfflinePlayer(downloadId: "d1", contentId: "c1")
        router.sendPendingOfflinePlayToTV()
        await expectEventually("the download was reported") { reports == 2 }
        XCTAssertNil(router.presentedPlayer)
    }

    func testResumingTheSameTitleDoesNotAsk() async {
        let router = AppRouter()
        var sent: [String] = []
        var consents: [SiloControlReplaceConsent?] = []
        router.remotePlaybackInterceptor = { request, replaceConsent in
            sent.append(request.contentId)
            consents.append(replaceConsent)
            return true
        }
        router.remotePlaybackCurrentTitle = { (title: "Oak Street", contentId: "oak", targetName: "Living Room") }

        router.presentPlayer(contentId: "oak", resumePosition: 90)
        await expectEventually("sent without a prompt") { sent == ["oak"] }
        XCTAssertNil(router.pendingReplaceRemotePlayback)
        XCTAssertEqual(consents, [nil])
    }

    func testIdleTVDoesNotAsk() async {
        let router = AppRouter()
        var sent: [String] = []
        router.remotePlaybackInterceptor = { request, _ in sent.append(request.contentId); return true }
        router.remotePlaybackCurrentTitle = { nil }

        router.presentPlayer(contentId: "miasma")
        await expectEventually("sent without a prompt") { sent == ["miasma"] }
        XCTAssertNil(router.pendingReplaceRemotePlayback)
    }

    // MARK: - Engaged predicate

    /// The mode button, mini-bar, and routing all read one predicate. A
    /// fresh client has nothing engaged, and the predicate is what the
    /// legacy per-site `hasActiveSession` checks were replaced with.
    func testFreshClientIsNotEngagedAndLaunchOnEngagedTVDeclines() async {
        let client = SiloControlClient()
        XCTAssertFalse(client.remotePlaybackEngaged)
        let taken = await client.launchOnEngagedTV(SiloControlPlaybackRequest(
            contentId: "c1", fileId: nil, audioTrackIndex: nil, subtitleTrackIndex: nil,
            startFromBeginning: true, resumePosition: nil
        ))
        XCTAssertFalse(taken, "no TV engaged ⇒ the caller may play locally")
        XCTAssertFalse(client.isShowingRemoteControl)
    }

    // MARK: - Remote presentation continuity across rotation & folds

    func testRemotePresentationCoversWindowStablyAcrossEveryDuoPose() {
        // Every iPhone Duo pose resolves to full-window coverage so rotating
        // Portrait <-> Landscape or folding Closed <-> Open never dismisses a
        // sheet to reopen a full-screen cover.
        XCTAssertTrue(SiloControlRemotePresentation.coversWindow(
            isPhoneIdiom: true,
            presentsDetailFullWindow: false,
            hasStatusColumn: true,
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular
        ), "Closed Duo")
        XCTAssertTrue(SiloControlRemotePresentation.coversWindow(
            isPhoneIdiom: true,
            presentsDetailFullWindow: false,
            hasStatusColumn: false,
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ), "Open Duo Portrait")
        XCTAssertTrue(SiloControlRemotePresentation.coversWindow(
            isPhoneIdiom: true,
            presentsDetailFullWindow: true,
            hasStatusColumn: true,
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ), "Open Duo Landscape")

        // Regular iPhone (including Plus/Pro Max landscape, which is regular x compact)
        // stays in a native sheet across both orientations.
        XCTAssertFalse(SiloControlRemotePresentation.coversWindow(
            isPhoneIdiom: true,
            presentsDetailFullWindow: false,
            hasStatusColumn: false,
            horizontalSizeClass: .compact,
            verticalSizeClass: .regular
        ), "Regular iPhone Portrait")
        XCTAssertFalse(SiloControlRemotePresentation.coversWindow(
            isPhoneIdiom: true,
            presentsDetailFullWindow: false,
            hasStatusColumn: false,
            horizontalSizeClass: .regular,
            verticalSizeClass: .compact
        ), "Pro Max Landscape")

        // iPad stays in a native sheet in every orientation.
        XCTAssertFalse(SiloControlRemotePresentation.coversWindow(
            isPhoneIdiom: false,
            presentsDetailFullWindow: true,
            hasStatusColumn: false,
            horizontalSizeClass: .regular,
            verticalSizeClass: .regular
        ), "iPad Landscape")
    }

    func testRemotePresentationLatchesActiveModeWhileOpen() {
        // Once presented as full-screen cover, even a transient trait flicker
        // during rotation cannot switch back to a sheet.
        XCTAssertTrue(SiloControlRemotePresentation.effectiveCoversWindow(
            isPresented: true,
            liveCoversWindow: false,
            latchedCoversWindow: true
        ))
        // Once presented as a sheet, a transient cover signal cannot dismiss it.
        XCTAssertFalse(SiloControlRemotePresentation.effectiveCoversWindow(
            isPresented: true,
            liveCoversWindow: true,
            latchedCoversWindow: false
        ))
        // When dismissed, live mode takes effect for the next presentation.
        XCTAssertTrue(SiloControlRemotePresentation.effectiveCoversWindow(
            isPresented: false,
            liveCoversWindow: true,
            latchedCoversWindow: false
        ))
    }

    func testSwipeBackDismissalIgnoresInteractiveSliderTouches() {
        let card = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        let container = UIView(frame: card.bounds)
        let slider = UISlider(frame: CGRect(x: 20, y: 300, width: 360, height: 32))
        let thumbChild = UIView(frame: CGRect(x: 100, y: 0, width: 28, height: 28))
        let artworkView = UIView(frame: CGRect(x: 40, y: 40, width: 200, height: 200))
        slider.addSubview(thumbChild)
        container.addSubview(slider)
        container.addSubview(artworkView)
        card.addSubview(container)

        XCTAssertTrue(
            DetailSwipeBackCoordinator.isInteractiveSliderTouch(slider, within: card),
            "Direct slider touches must stay with the slider"
        )
        XCTAssertTrue(
            DetailSwipeBackCoordinator.isInteractiveSliderTouch(thumbChild, within: card),
            "Internal slider thumb/track subview touches must stay with the slider"
        )
        XCTAssertFalse(
            DetailSwipeBackCoordinator.isInteractiveSliderTouch(artworkView, within: card),
            "Non-slider areas allow pull-down and swipe-away dismissal"
        )
        XCTAssertFalse(
            DetailSwipeBackCoordinator.isInteractiveSliderTouch(card, within: card),
            "Root card touches allow dismissal"
        )
    }

    func testRemoteFullScreenCoverInstallsInteractiveSwipeAndPullDismissal() {
        let controller = SiloControlClient()
        let activeScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first

        let window: UIWindow
        if let activeScene {
            window = UIWindow(windowScene: activeScene)
        } else {
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 669, height: 951))
        }
        window.windowLevel = .alert + 2

        let presenter = UIViewController()
        window.rootViewController = presenter
        window.makeKeyAndVisible()

        let remoteHost = UIHostingController(rootView: SiloControlRemoteView(controller: controller))
        remoteHost.modalPresentationStyle = .fullScreen
        presenter.present(remoteHost, animated: false)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))

        let presentedView = remoteHost.presentationController?.presentedView ?? remoteHost.view
        let panRecognizers = (presentedView?.gestureRecognizers ?? []).compactMap { $0 as? UIPanGestureRecognizer }
        let swipeBackPan = panRecognizers.first { $0.delegate is DetailSwipeBackCoordinator }
        XCTAssertNotNil(
            swipeBackPan,
            "Full-screen remote cover should install DetailSwipeBackCoordinator pan gesture for pull-down and swipe-away dismissal"
        )

        presenter.dismiss(animated: false)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        window.isHidden = true
        window.rootViewController = nil
    }

    func testRemoteNowPlayingLandscapeAndPortraitRenderWithoutClipping() {
        let clock = RemotePlaybackClock()
        let movieState = SiloControlPlaybackState(
            contentId: "movie-1",
            sessionId: "s1",
            title: "The Man with the Bag",
            subtitle: "2026 · 1h 54m",
            isPlaying: true,
            isLoading: false,
            isBuffering: false,
            currentTime: 2245,
            duration: 6840,
            audioTracks: [SiloControlTrack(kind: "audio", trackId: 1, title: "English 5.1", detail: "EAC3")],
            subtitleTracks: [SiloControlTrack(kind: "subtitle", trackId: 10, title: "English", detail: "SRT")],
            selectedAudioTrackId: 1,
            selectedSubtitleTrackId: 10,
            qualityOptions: [
                SiloControlOption(id: "original", label: "Original (4K DV)", detail: nil),
                SiloControlOption(id: "1080", label: "1080p", detail: nil),
            ],
            activeQualityId: "original",
            isQualitySwitching: false,
            playbackSpeed: 1.0,
            videoGravity: VideoGravity.fit.rawValue,
            hdrEnabled: true,
            supportsVideoGravity: true,
            volume: 0.72,
            isMuted: false,
            hasNextEpisode: false,
            nextEpisodeTitle: nil,
            error: nil
        )
        let episodeState = SiloControlPlaybackState(
            contentId: "ep-1",
            sessionId: "s2",
            title: "The Bear",
            subtitle: "Season 3 · Episode 4 · Children",
            isPlaying: false,
            isLoading: false,
            isBuffering: false,
            currentTime: 1104,
            duration: 2895,
            audioTracks: movieState.audioTracks,
            subtitleTracks: movieState.subtitleTracks,
            selectedAudioTrackId: 1,
            selectedSubtitleTrackId: nil,
            qualityOptions: movieState.qualityOptions,
            activeQualityId: "original",
            isQualitySwitching: false,
            playbackSpeed: 1.0,
            videoGravity: VideoGravity.fit.rawValue,
            hdrEnabled: false,
            supportsVideoGravity: true,
            volume: 0.6,
            isMuted: false,
            hasNextEpisode: true,
            nextEpisodeTitle: "Forks",
            error: nil
        )

        // Layout split predicate: portrait stays stacked; open Duo landscape,
        // closed Duo landscape, and regular iPhone landscape split cleanly on
        // phone idioms while iPad stays stacked at every size.
        XCTAssertFalse(RemoteNowPlayingContent.splits(CGSize(width: 669, height: 951), isPhoneIdiom: true), "Open Duo Portrait")
        XCTAssertFalse(RemoteNowPlayingContent.splits(CGSize(width: 384, height: 678), isPhoneIdiom: true), "Closed Duo Portrait")
        XCTAssertTrue(RemoteNowPlayingContent.splits(CGSize(width: 869, height: 669), isPhoneIdiom: true), "Open Duo Landscape")
        XCTAssertTrue(RemoteNowPlayingContent.splits(CGSize(width: 596, height: 466), isPhoneIdiom: true), "Closed Duo Landscape")
        XCTAssertTrue(RemoteNowPlayingContent.splits(CGSize(width: 514, height: 466), isPhoneIdiom: true), "Closed Duo Landscape inside side column")
        XCTAssertTrue(RemoteNowPlayingContent.splits(CGSize(width: 734, height: 372), isPhoneIdiom: true), "Regular iPhone Landscape")
        XCTAssertFalse(RemoteNowPlayingContent.splits(CGSize(width: 869, height: 669), isPhoneIdiom: false), "iPad Landscape stays stacked")
        XCTAssertFalse(RemoteNowPlayingContent.splits(CGSize(width: 734, height: 372), isPhoneIdiom: false), "iPad compact landscape stays stacked")

        let cases: [(name: String, size: CGSize, state: SiloControlPlaybackState, ratio: CGFloat)] = [
            ("remote_portrait_movie", CGSize(width: 669, height: 951), movieState, 2.0 / 3.0),
            ("remote_landscape_movie", CGSize(width: 869, height: 669), movieState, 2.0 / 3.0),
            ("remote_landscape_episode", CGSize(width: 869, height: 669), episodeState, 16.0 / 9.0),
            ("remote_landscape_closed_duo", CGSize(width: 596, height: 466), movieState, 2.0 / 3.0),
            ("remote_landscape_phone", CGSize(width: 734, height: 372), movieState, 2.0 / 3.0),
        ]

        let activeScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first

        let snapshotDir = ProcessInfo.processInfo.environment["SILO_REMOTE_SNAPSHOT_DIR"]
        for entry in cases {
            let view = ZStack {
                // Warm poster-tinted backdrop approximating blurred artwork
                LinearGradient(
                    colors: [
                        Color(red: 0.22, green: 0.14, blue: 0.10),
                        Color(red: 0.08, green: 0.06, blue: 0.06),
                        Color.black,
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()
                RemoteNowPlayingContent(
                    state: entry.state,
                    clock: clock,
                    targetName: "Apple TV",
                    posterURL: nil,
                    posterAspectRatio: entry.ratio,
                    onCommand: { _ in },
                    onTogglePlayPause: {},
                    skipIntervals: SeekIntervalSurface.videoRemoteControl.legacy,
                    onSeek: { _ in },
                    onPlayNext: {},
                    onSetVolume: { _ in },
                    onSetMuted: { _ in }
                )
            }
            .preferredColorScheme(.dark)

            let container = UIViewController()
            container.overrideUserInterfaceStyle = .dark
            container.view.backgroundColor = .black
            container.view.clipsToBounds = false

            let host = UIHostingController(rootView: view)
            host.overrideUserInterfaceStyle = .dark
            container.addChild(host)
            host.view.translatesAutoresizingMaskIntoConstraints = true
            host.view.frame = CGRect(origin: .zero, size: entry.size)
            container.view.addSubview(host.view)
            host.didMove(toParent: container)

            let window: UIWindow
            if let activeScene {
                window = UIWindow(windowScene: activeScene)
            } else {
                window = UIWindow(frame: CGRect(origin: .zero, size: entry.size))
            }
            window.windowLevel = .alert + 1
            window.clipsToBounds = false
            window.rootViewController = container
            window.makeKeyAndVisible()
            container.view.layoutIfNeeded()
            host.view.frame = CGRect(origin: .zero, size: entry.size)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))

            XCTAssertEqual(host.view.bounds.size, entry.size, entry.name)

            if let snapshotDir, !snapshotDir.isEmpty {
                let renderer = UIGraphicsImageRenderer(size: entry.size)
                let image = renderer.image { _ in
                    host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
                }
                if let png = image.pngData() {
                    let url = URL(fileURLWithPath: snapshotDir).appendingPathComponent("\(entry.name).png")
                    try? png.write(to: url)
                }
            }
            window.isHidden = true
            window.rootViewController = nil
        }
    }
}

@MainActor
private final class AsyncGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuations.append($0) }
    }
    func open() {
        isOpen = true
        let waiting = continuations
        continuations.removeAll()
        waiting.forEach { $0.resume() }
    }
}
#endif
