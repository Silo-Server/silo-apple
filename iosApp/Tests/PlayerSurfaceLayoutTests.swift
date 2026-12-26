import AetherEngine
import AVFoundation
import Combine
import SwiftUI
import XCTest
@testable import Silo

@MainActor
final class PlayerSurfaceLayoutTests: XCTestCase {
    @Observable final class Presentation {
        var preview = false
        var hasPreviewBounds = true
        var viewport: CGSize?
        var fitsSafeArea = false
    }

    private struct Harness: View {
        let presentation: Presentation
        let engine: AetherEngine
        var reduceMotion = true
        var nextUpModel: PlayerViewModel?

        var body: some View {
            PlayerSurfaceLayout(isPreview: presentation.preview, fitsSafeArea: presentation.fitsSafeArea) {
                AetherPlayerSurface(engine: engine)
            } content: {
                ZStack {
                    Color.black.ignoresSafeArea()
                    if presentation.preview, let nextUpModel {
                        PlayerNextUpScreen(viewModel: nextUpModel, onClose: {})
                    } else if presentation.preview && presentation.hasPreviewBounds {
                        Color.clear
                            .frame(width: 240, height: 135)
                            .anchorPreference(key: PlayerPreviewBoundsKey.self, value: .bounds) {
                                .init(bounds: $0)
                            }
                    }
                }
            }
            .frame(width: presentation.viewport?.width, height: presentation.viewport?.height)
            .transaction { $0.disablesAnimations = reduceMotion }
        }
    }

    private func surfaces(in view: UIView) -> [AetherPlayerView] {
        (view as? AetherPlayerView).map { [$0] } ?? view.subviews.flatMap { surfaces(in: $0) }
    }

    private func settle(_ window: UIWindow) async throws {
        window.setNeedsLayout()
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(40))
        window.layoutIfNeeded()
    }

    /// Lays the window out until `condition` holds, for a change with a
    /// concrete end state. The caller asserts the end state afterwards.
    private func settle(_ window: UIWindow, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while true {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            if condition() || ContinuousClock.now >= deadline { return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func makeWindow<Content: View>(_ content: Content, attachToScene: Bool = true) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 844, height: 390))
        if attachToScene {
            window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        }
        window.rootViewController = UIHostingController(rootView: content)
        window.isHidden = false
        return window
    }

    private final class MobileFrames {
        var preview = CGRect.zero
        var panel = CGRect.zero
        var rotation = CGRect.zero
        var viewport = CGRect.zero
        var bottomInset: CGFloat = 0
    }

    private struct MeasuredFramesKey: PreferenceKey {
        static var defaultValue: [String: CGRect] { [:] }
        static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
            value.merge(nextValue(), uniquingKeysWith: { _, new in new })
        }
    }

    private func nextUpFixture() throws -> PlayerViewModel {
        let episode = try JSONDecoder().decode(EpisodeListItem.self, from: Data(
            #"{"contentId":"synthetic-episode-b","seasonNumber":1,"episodeNumber":2,"title":"The next chapter"}"#.utf8
        ))
        let model = PlayerViewModel()
        model.nextUpEpisode = PlayerNextUpEpisode(episode: episode, seriesId: "synthetic-series", seriesTitle: "Playback regression fixture")
        model.nextUpCountdownSeconds = 5
        return model
    }

    func testMobileActionsStayBelowThePreviewAndFitBothOrientations() async throws {
        let model = try nextUpFixture()
        defer { model.cleanup() }
        for size in [CGSize(width: 568, height: 320), CGSize(width: 844, height: 390),
                     CGSize(width: 390, height: 844), CGSize(width: 1024, height: 768)] {
            let frames = MobileFrames()
            let layout = PlayerNextUpMobileLayout {
                Color.black.aspectRatio(16 / 9, contentMode: .fit)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("mobile-layout")) } action: { frames.preview = $0 }
            } panel: { compact in
                // Measure the real production metadata/buttons.
                PlayerNextUpScreen(viewModel: model, onClose: {}).mobileNextUpPanel(compact: compact)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("mobile-layout")) } action: { frames.panel = $0 }
            }
            let viewport = layout
                .frame(width: size.width, height: size.height - PlayerNextUpScreen.topClearance)
                .padding(.top, PlayerNextUpScreen.topClearance)
            let window = makeWindow(viewport
                .coordinateSpace(name: "mobile-layout").ignoresSafeArea())
            defer { window.isHidden = true; window.rootViewController = nil }
            try await settle(window)
            print("Mobile layout \(size): preview=\(frames.preview), actions=\(frames.panel)")
            // Render the requested viewport, not the host simulator's fixed
            // window size (which would crop portrait/iPad proof images).
            let renderer = ImageRenderer(content: viewport
                .coordinateSpace(name: "mobile-layout").ignoresSafeArea())
            let snapshot = try XCTUnwrap(renderer.uiImage)
            let attachment = XCTAttachment(image: snapshot)
            attachment.name = "Next Up controls \(Int(size.width))x\(Int(size.height))"
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTAssertGreaterThan(frames.panel.height, 0)
            XCTAssertGreaterThanOrEqual(frames.panel.minY, PlayerNextUpScreen.topClearance)
            XCTAssertLessThanOrEqual(frames.panel.maxY, size.height)
            XCTAssertLessThanOrEqual(frames.panel.maxX, size.width)
            XCTAssertGreaterThan(frames.panel.minY, frames.preview.maxY)
            XCTAssertGreaterThan(frames.preview.height, 30)
            XCTAssertLessThanOrEqual(frames.preview.width, 300)
            XCTAssertEqual(frames.preview.midX, frames.panel.midX, accuracy: 1)
        }
    }

    func testFullNextUpScreenFitsArtworkAndPopulatedOnDeckDataThroughRepeatedRotation() async throws {
        let model = try nextUpFixture()
        // A non-nil still exercises the complete background-artwork branch.
        // Empty URL paints its placeholder without contacting any server.
        let episode = try JSONDecoder().decode(EpisodeListItem.self, from: Data(
            #"{"contentId":"synthetic-episode","seasonNumber":1,"episodeNumber":2,"title":"A longer episode title for a narrow screen","stillUrl":""}"#.utf8
        ))
        model.nextUpEpisode = PlayerNextUpEpisode(episode: episode, seriesId: "fixture", seriesTitle: "Synthetic series title")
        model.nextUpOnDeckItems = try (0..<8).map { index in
            let item = try JSONDecoder().decode(SectionItem.self, from: Data(
                "{\"contentId\":\"fixture-deck-\(index)\",\"type\":\"movie\",\"title\":\"On Deck fixture \(index)\"}".utf8
            ))
            return PlayerOnDeckItem(item: item)
        }
        let state = Presentation()
        state.viewport = CGSize(width: 390, height: 844)
        let frames = MobileFrames()
        let viewport = FullNextUpHarness(presentation: state, model: model)
            .overlayPreferenceValue(PlayerPreviewBoundsKey.self) { anchors in
                GeometryReader { proxy in
                    Color.clear.preference(key: MeasuredFramesKey.self, value: [
                        "preview": anchors.bounds.map { proxy[$0] } ?? .zero,
                        "panel": anchors.actions.map { proxy[$0] } ?? .zero,
                        "viewport": CGRect(origin: .zero, size: proxy.size)
                    ])
                }
            }
            .onPreferenceChange(MeasuredFramesKey.self) { value in
                frames.preview = value["preview"] ?? .zero
                frames.panel = value["panel"] ?? .zero
                frames.viewport = value["viewport"] ?? .zero
            }
        let window = makeWindow(viewport)
        defer { window.isHidden = true; window.rootViewController = nil; model.cleanup() }
        for size in [CGSize(width: 390, height: 844), CGSize(width: 844, height: 390),
                     CGSize(width: 568, height: 320), CGSize(width: 390, height: 844),
                     CGSize(width: 844, height: 390), CGSize(width: 1024, height: 768)] {
            state.viewport = size
            try await settle(window)
            XCTAssertGreaterThan(frames.preview.height, 30)
            XCTAssertGreaterThan(frames.panel.height, 0)
            XCTAssertGreaterThan(frames.panel.minY, frames.preview.maxY)
            XCTAssertGreaterThanOrEqual(frames.preview.minY, PlayerNextUpScreen.topClearance)
            XCTAssertGreaterThanOrEqual(frames.panel.minX, 0)
            XCTAssertLessThanOrEqual(frames.panel.maxX, frames.viewport.width + 1)
            XCTAssertLessThanOrEqual(frames.panel.maxY, frames.viewport.height + 1)
            XCTAssertEqual(frames.preview.midX, frames.panel.midX, accuracy: 1)
            XCTAssertFalse(hasScrollView(in: window), "On Deck must not render on iOS")
        }
    }

    private struct FullNextUpHarness: View {
        let presentation: Presentation
        let model: PlayerViewModel
        var body: some View {
            PlayerNextUpScreen(viewModel: model, onClose: {})
                .frame(width: presentation.viewport?.width, height: presentation.viewport?.height)
        }
    }

    private func hasScrollView(in view: UIView) -> Bool {
        view is UIScrollView || view.subviews.contains { hasScrollView(in: $0) }
    }

    func testFivePlayerActionsFitSpanishAtLargeTextSizes() throws {
        let model = try nextUpFixture()
        defer { model.cleanup() }
        func track(_ id: Int64, _ kind: PlayerTrack.Kind) -> PlayerTrack {
            PlayerTrack(trackId: id, kind: kind, title: nil, lang: "es", codec: kind == .sub ? "subrip" : "aac",
                        audioChannelCount: nil, bitrate: nil, isDefault: false, isForced: false,
                        isHearingImpaired: false, isExternal: false, isSelected: false, ffIndex: nil, srcId: nil)
        }
        model.audioTracks = [track(1, .audio), track(2, .audio)]
        model.subtitleTracks = [track(3, .sub)]

        func measure(_ width: CGFloat, _ size: DynamicTypeSize) -> CGSize {
            let row = MobilePlayerActionRow(viewModel: model, open: { _ in }, openRooms: {})
                .environment(\.locale, Locale(identifier: "es"))
                .environment(\.dynamicTypeSize, size)
            return UIHostingController(rootView: row).sizeThatFits(in: CGSize(width: width, height: 100))
        }

        // Five 48pt buttons and four 8pt gaps. At 375pt even the Devices
        // caption alone would push Next off the leading edge.
        let icons: CGFloat = 5 * 48 + 4 * 8
        for size in [DynamicTypeSize.xxxLarge, .accessibility1, .accessibility5] {
            for width: CGFloat in [375, 343] {
                let row = measure(width, size)
                XCTAssertEqual(row.width, icons, accuracy: 0.5, "\(width) / \(size)")
                XCTAssertEqual(row.height, 48, accuracy: 0.5)
            }
        }
        XCTAssertGreaterThan(measure(375, .large).width, icons)
        XCTAssertGreaterThan(measure(1024, .large).width, 375)
    }

    func testLiveTimelineLeavesTheActionRowToTheChannelPlayer() throws {
        let model = try nextUpFixture()
        defer { model.cleanup() }
        let timeline = MobilePlayerTimeline(viewModel: model, showsRemainingTime: .constant(true))
            .environment(\.dynamicTypeSize, .large)
        let size = UIHostingController(rootView: timeline).sizeThatFits(in: CGSize(width: 375, height: 300))
        // Only the clock button and scrub strip.
        XCTAssertEqual(size.height, 44 + 48, accuracy: 0.5)
    }

    func testPlayerGlassButtonsMatchTheDetailControlSize() async throws {
        for size in [CGSize(width: 390, height: 844), CGSize(width: 844, height: 390)] {
            let frames = MobileFrames()
            let viewport = HStack {
                Button {} label: {
                    Image(systemName: "xmark").frame(width: SiloTheme.topBarIconHitSize)
                }
                .buttonStyle(MobilePlayerGlassButtonStyle())
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("button-sizing")) } action: { frames.preview = $0 }
                Button {} label: {
                    Label("Audio & Subtitles", systemImage: "captions.bubble").padding(.horizontal, 12)
                }
                .buttonStyle(MobilePlayerGlassButtonStyle())
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("button-sizing")) } action: { frames.panel = $0 }
                Menu { Button("Auto") {} } label: { Image(systemName: "slider.horizontal.3") }
                    .menuStyle(.button)
                    .buttonStyle(MobilePlayerGlassButtonStyle())
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("button-sizing")) } action: { frames.rotation = $0 }
            }
            .frame(width: size.width, height: size.height)
            .coordinateSpace(name: "button-sizing")
            let window = makeWindow(viewport)
            defer { window.isHidden = true; window.rootViewController = nil }
            try await settle(window)
            XCTAssertEqual(frames.preview.width, 44, accuracy: 0.5)
            for frame in [frames.preview, frames.panel, frames.rotation] {
                XCTAssertEqual(frame.height, SiloTheme.topBarIconHitSize, accuracy: 0.5)
                XCTAssertGreaterThanOrEqual(frame.width, SiloTheme.topBarIconHitSize)
            }
        }
    }

    /// Viewport sizes paired with the safe-area insets of the device they
    /// stand in for: iPhone portrait/landscape, a small landscape phone, iPad.
    private static let mobileControlViewports: [(name: String, size: CGSize, insets: EdgeInsets)] = [
        ("iphone-portrait", CGSize(width: 402, height: 874), EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0)),
        ("iphone-landscape", CGSize(width: 874, height: 402), EdgeInsets(top: 0, leading: 62, bottom: 21, trailing: 62)),
        ("small-landscape", CGSize(width: 667, height: 375), EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)),
        ("ipad-landscape", CGSize(width: 1210, height: 834), EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0))
    ]

    private func mobileControlsWindow(model: PlayerViewModel, size: CGSize, insets: EdgeInsets) -> UIWindow {
        let content = ZStack {
            Color(red: 0.2, green: 0.3, blue: 0.4)
            MobilePlayerControls(
                viewModel: model, showsLoadingSpinner: false,
                showsRemainingTime: .constant(true), showsStats: .constant(false),
                onDismiss: {}, onLockTouches: {}
            )
            .safeAreaPadding(insets)
        }
        .frame(width: size.width, height: size.height)
        .ignoresSafeArea()
        let window = makeWindow(content)
        window.frame = CGRect(origin: .zero, size: size)
        return window
    }

    private func render(_ window: UIWindow) -> UIImage {
        UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
    }

    /// Whether the rendered pixel at `point` is a white control. Glass blends
    /// the play/pause disc's white tint with the backdrop, so
    /// over this test's blue-grey background the disc renders near
    /// (215, 224, 234) on iOS 26.2, while the background stays under 60.
    private func isControlWhite(_ image: UIImage, at point: CGPoint) throws -> Bool {
        let cgImage = try XCTUnwrap(image.cgImage)
        let x = Int(point.x * image.scale), y = Int(point.y * image.scale)
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(cgImage, in: CGRect(x: -x, y: y - cgImage.height + 1,
                                             width: cgImage.width, height: cgImage.height))
        }
        return pixel[0] > 180 && pixel[1] > 180 && pixel[2] > 180
    }

    func testMobilePlayButtonIsLargeAndCentredOnThePlayer() async throws {
        XCTAssertNotNil(UIImage(systemName: "rectangle.landscape.rotate"))
        XCTAssertNotNil(UIImage(systemName: "lock.rotation"))
        XCTAssertNotNil(UIImage(systemName: "lock.rotation.open"))
        for viewport in Self.mobileControlViewports {
            let model = PlayerViewModel()
            defer { model.cleanup() }
            model.showControls = true
            let window = mobileControlsWindow(model: model, size: viewport.size, insets: viewport.insets)
            defer { window.isHidden = true; window.rootViewController = nil }
            try await settle(window)
            let image = render(window)
            let center = CGPoint(x: viewport.size.width / 2, y: viewport.size.height / 2)
            let radius = MobilePlayerControls.playButtonSize / 2
            // Inside the disc but clear of the glyph on all four sides, and
            // background just outside it: the disc is centred on the whole
            // player (not between the bars) and 64pt across.
            for (dx, dy) in [(0.0, -1.0), (0.0, 1.0), (-1.0, 0.0), (1.0, 0.0)] {
                let inside = CGPoint(x: center.x + dx * (radius - 6), y: center.y + dy * (radius - 6))
                let outside = CGPoint(x: center.x + dx * (radius + 4), y: center.y + dy * (radius + 4))
                XCTAssertTrue(try isControlWhite(image, at: inside), "\(viewport.name): disc at \(inside)")
                XCTAssertFalse(try isControlWhite(image, at: outside), "\(viewport.name): background at \(outside)")
            }
        }
    }

    func testTimelineUsesEitherDuoStatusColumnButAvoidsPhoneSensorInsets() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        model.duration = 100
        model.currentTime = 99
        model.showControls = true

        for (leading, trailing) in [(0.0, 84.0), (84.0, 0.0), (62.0, 62.0)] {
            let size = CGSize(width: 678, height: 466)
            let insets = EdgeInsets(top: 0, leading: leading, bottom: 34, trailing: trailing)
            let window = mobileControlsWindow(model: model, size: size, insets: insets)
            defer { window.isHidden = true; window.rootViewController = nil }
            try await settle(window)
            let image = render(window)
            // Sample the filled track above the 48 pt action row.
            let y = size.height - insets.bottom - 2 - 48 - 24
            XCTAssertTrue(try isControlWhite(image, at: CGPoint(x: size.width / 2, y: y)))
            for x in [32, size.width - 32] {
                XCTAssertEqual(try isControlWhite(image, at: CGPoint(x: x, y: y)), leading != trailing,
                               "Track at x=\(x) with insets \(insets)")
            }
        }
    }

    func testBottomCaptionsClearTheTimelineOnlyWhileItShows() async throws {
        let model = PlayerViewModel()
        defer { model.cleanup() }
        model.showControls = true
        let frames = MobileFrames()
        let window = makeWindow(
            MobilePlayerControls(
                viewModel: model, showsLoadingSpinner: false,
                showsRemainingTime: .constant(true), showsStats: .constant(false),
                onDismiss: {}, onLockTouches: {}
            )
            .onPreferenceChange(MobilePlayerBottomInsetKey.self) { frames.bottomInset = $0 }
            .frame(width: 667, height: 375)
        )
        defer { window.isHidden = true; window.rootViewController = nil }

        // Two lines do not fit between the clocks and Play on this phone.
        // Place them above Play, then restore their position when the HUD hides.
        let playTopFromBottom = (375 + MobilePlayerControls.playButtonSize) / 2
        try await settle(window, until: { frames.bottomInset >= playTopFromBottom })
        XCTAssertGreaterThanOrEqual(frames.bottomInset, playTopFromBottom)
        model.dismissControls()
        try await settle(window, until: { frames.bottomInset == 0 })
        XCTAssertEqual(frames.bottomInset, 0)
    }

    func testRevokingGuestSeekCancelsTheVisibleScrubWithoutSeeking() async throws {
        let model = PlayerViewModel()
        let adapter = WatchPartyPlaybackAdapter(player: model)
        defer { adapter.stop() }
        adapter.prepare(WatchPartyPlaybackContext(
            roomId: "room", selectionRevision: 1, contentId: "movie",
            fileId: 42, libraryId: nil, startPosition: 0
        ))
        adapter.canSeek = true
        adapter.onUserTransport = { _, _, _ in
            XCTFail("Revoking controls sent a room command")
            return false
        }
        model.duration = 180
        model.currentTime = 25
        model.showControls = true
        let window = mobileControlsWindow(model: model, size: CGSize(width: 667, height: 375), insets: EdgeInsets())
        defer { window.isHidden = true; window.rootViewController = nil }
        try await settle(window)

        model.beginScrub(fraction: 0.5)
        XCTAssertTrue(model.showsScrubPreview)
        adapter.canSeek = false
        try await settle(window, until: { !model.isScrubbing })
        XCTAssertFalse(model.isScrubbing)
        XCTAssertEqual(model.scrubPreviewTime, 25)
    }

    func testTwentyPreviewCyclesKeepOneActualAetherView() async throws {
        let engine = try AetherEngine()
        let presentation = Presentation()
        let window = makeWindow(Harness(presentation: presentation, engine: engine))
        defer { window.isHidden = true; window.rootViewController = nil; engine.stop() }
        try await settle(window)
        let original = try XCTUnwrap(surfaces(in: window).first)
        for _ in 0..<20 {
            presentation.preview = true
            try await settle(window) { abs(original.bounds.width - 240) < 1 }
            XCTAssertEqual(surfaces(in: window).count, 1)
            XCTAssertTrue(surfaces(in: window).first === original)
            XCTAssertEqual(original.bounds.width, 240, accuracy: 1)
            XCTAssertEqual(original.bounds.height, 135, accuracy: 1)
            presentation.preview = false
            try await settle(window) { original.bounds.width > 240 }
            XCTAssertTrue(surfaces(in: window).first === original)
            XCTAssertGreaterThan(original.bounds.width, 240)
        }
        print("Preview lifecycle: 40 transitions, 1 Aether view, 0 replacements")
    }

    func testFitUsesTheFullWidthWithTheDuoStatusColumnOnEitherSide() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        for leading in [true, false] {
            let engine = try AetherEngine()
            let presentation = Presentation()
            presentation.fitsSafeArea = true
            let window = makeWindow(Harness(presentation: presentation, engine: engine)
                .safeAreaPadding(leading ? .leading : .trailing, 84)
                .ignoresSafeArea())
            defer { window.isHidden = true; window.rootViewController = nil; engine.stop() }
            try await settle(window)
            let surface = try XCTUnwrap(surfaces(in: window).first)
            let frame = surface.convert(surface.bounds, to: window)
            XCTAssertEqual(frame.width, window.bounds.width, accuracy: 1)
            XCTAssertEqual(frame.midX, window.bounds.midX, accuracy: 1)
        }
    }

    /// A scope-width video in Fit ran under the Dynamic Island because the
    /// surface spanned the whole landscape screen. The picture must also stay
    /// centred, so the top inset is mirrored at the bottom.
    func testFitKeepsThePictureClearOfTheSensorHousing() async throws {
        let engine = try AetherEngine()
        let presentation = Presentation()
        let window = makeWindow(Harness(presentation: presentation, engine: engine)
            .safeAreaPadding(EdgeInsets(top: 30, leading: 62, bottom: 21, trailing: 62)))
        defer { window.isHidden = true; window.rootViewController = nil; engine.stop() }
        try await settle(window)
        let surface = try XCTUnwrap(surfaces(in: window).first)
        let fullWidth = surface.bounds.width
        let fullFrame = surface.convert(surface.bounds, to: window)
        XCTAssertEqual(fullWidth, window.bounds.width, accuracy: 1)

        presentation.fitsSafeArea = true
        try await settle(window) { surface.bounds.width < fullWidth - 1 }
        XCTAssertTrue(surfaces(in: window).first === surface)
        XCTAssertLessThanOrEqual(surface.bounds.width, fullWidth - 124 + 1)
        let fitFrame = surface.convert(surface.bounds, to: window)
        XCTAssertEqual(fitFrame.midX, window.bounds.midX, accuracy: 1)
        XCTAssertGreaterThanOrEqual(fitFrame.minY, fullFrame.minY + 30 - 1)
        // A top-only inset pushed portrait video below the screen's centre.
        XCTAssertEqual(fitFrame.midY, fullFrame.midY, accuracy: 1)

        presentation.fitsSafeArea = false
        try await settle(window) { abs(surface.bounds.width - fullWidth) < 1 }
        XCTAssertEqual(surface.bounds.width, fullWidth, accuracy: 1)
    }

    func testEarlyExpansionAndMissingPreviewGeometryKeepTheSurface() async throws {
        let engine = try AetherEngine()
        let presentation = Presentation()
        let window = makeWindow(Harness(presentation: presentation, engine: engine))
        defer { window.isHidden = true; window.rootViewController = nil; engine.stop() }
        try await settle(window)
        let original = try XCTUnwrap(surfaces(in: window).first)
        presentation.hasPreviewBounds = false
        presentation.preview = true
        try await settle(window)
        XCTAssertTrue(surfaces(in: window).first === original)
        presentation.preview = false
        presentation.preview = true
        presentation.preview = false
        try await settle(window)
        XCTAssertEqual(surfaces(in: window).count, 1)
        XCTAssertTrue(surfaces(in: window).first === original)
    }

    func testPlayingPreviewExpandsWithoutReplacingItemOrLosingItsLayer() async throws {
        let engine = try AetherEngine()
        let presentation = Presentation()
        presentation.preview = true
        let model = try nextUpFixture()
        let window = makeWindow(Harness(presentation: presentation, engine: engine, reduceMotion: false, nextUpModel: model))
        defer { window.isHidden = true; window.rootViewController = nil; engine.stop(); model.cleanup() }
        try await settle(window)
        let surface = try XCTUnwrap(surfaces(in: window).first)
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "v3_h264_aac", withExtension: "mp4"))
        // Hosted CI simulators report no VideoToolbox hardware decoder and
        // the normal probe chooses software. Use the native URL route to
        // exercise AVPlayer/layer retention with the same local MP4 fixture.
        var options = LoadOptions()
        options.nativeRemoteHLS = true
        try await engine.load(url: url, options: options)
        engine.play()
        let player = try XCTUnwrap(engine.currentAVPlayer)
        let item = try XCTUnwrap(player.currentItem)
        let layer = try XCTUnwrap(surface.layer.sublayers?.compactMap { $0 as? AVPlayerLayer }.first)
        let deadline = ContinuousClock.now + .seconds(15)
        while !layer.isReadyForDisplay && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(layer.isReadyForDisplay, "The synthetic video must actually have a picture before expansion")
        func attachFrame(_ name: String) {
            let snapshot = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: snapshot)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        attachFrame("Before expansion - playing synthetic preview")
        let position = player.currentTime().seconds
        var itemChanges = 0
        let observation = player.publisher(for: \.currentItem, options: [.new]).sink { _ in itemChanges += 1 }
        defer { observation.cancel() }
        // Resize the actual playing Next Up screen before expanding it, not
        // just an isolated panel. The preview must remain the same ready layer.
        for size in [CGSize(width: 390, height: 844), CGSize(width: 844, height: 390),
                     CGSize(width: 390, height: 844)] {
            presentation.viewport = size
            try await settle(window)
            XCTAssertTrue(surfaces(in: window).first === surface)
            XCTAssertTrue(engine.currentAVPlayer === player)
            XCTAssertTrue(player.currentItem === item)
            XCTAssertTrue(layer.superlayer === surface.layer)
            XCTAssertTrue(layer.isReadyForDisplay)
            XCTAssertGreaterThan(surface.bounds.height, 30)
            XCTAssertEqual(itemChanges, 0)
        }
        presentation.viewport = nil
        presentation.preview = false
        try await settle(window)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(surfaces(in: window).first === surface)
        XCTAssertTrue(engine.currentAVPlayer === player)
        XCTAssertTrue(player.currentItem === item)
        XCTAssertTrue(layer.superlayer === surface.layer)
        XCTAssertTrue(layer.isReadyForDisplay)
        XCTAssertGreaterThanOrEqual(player.currentTime().seconds, position)
        XCTAssertEqual(itemChanges, 0)
        attachFrame("After expansion - same synthetic video item")

        // Rotation changes scene geometry, not playback. Exercise
        // both resulting viewport shapes on the live native video surface.
        // Actual UIKit rotation/button delivery is checked interactively.
        for size in [CGSize(width: 390, height: 844), CGSize(width: 844, height: 390)] {
            let previousPosition = player.currentTime().seconds
            presentation.viewport = size
            try await settle(window)
            XCTAssertTrue(surfaces(in: window).first === surface)
            XCTAssertTrue(engine.currentAVPlayer === player)
            XCTAssertTrue(player.currentItem === item)
            XCTAssertTrue(layer.superlayer === surface.layer)
            XCTAssertTrue(layer.isReadyForDisplay)
            // The surface deliberately paints through safe-area strips;
            // the simulator adds 14 points in this landscape-sized fixture.
            // Verify the orientation, not equality with the outer safe frame.
            if size.width > size.height {
                XCTAssertGreaterThan(surface.bounds.width, surface.bounds.height)
            } else {
                XCTAssertGreaterThan(surface.bounds.height, surface.bounds.width)
            }
            XCTAssertGreaterThanOrEqual(player.currentTime().seconds, previousPosition)
            XCTAssertEqual(itemChanges, 0)
        }
        presentation.viewport = nil
        try await settle(window)

        engine.pause()
        let pausedPosition = player.currentTime().seconds
        presentation.preview = true
        try await settle(window)
        presentation.preview = false
        try await settle(window)
        XCTAssertEqual(player.rate, 0, "Resizing must not resume a paused preview")
        XCTAssertEqual(player.currentTime().seconds, pausedPosition, accuracy: 0.1)
        XCTAssertEqual(itemChanges, 0)

        // Next pressed before a preview can lay out: one actual successor
        // load, using the same player/view/layer, with its own first-frame latch.
        var nilItems = 0
        let nilObservation = player.publisher(for: \.currentItem, options: [.new]).sink {
            if $0 == nil { nilItems += 1 }
        }
        defer { nilObservation.cancel() }
        presentation.hasPreviewBounds = false
        presentation.preview = true
        engine.prepareForItemReplacement()
        try await engine.load(url: url, options: options)
        presentation.hasPreviewBounds = true
        engine.play()
        let successorDeadline = ContinuousClock.now + .seconds(15)
        while !engine.hasFirstFrameReadyForDisplay && ContinuousClock.now < successorDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(engine.hasFirstFrameReadyForDisplay)
        XCTAssertTrue(layer.isReadyForDisplay)
        presentation.preview = false
        try await settle(window)
        XCTAssertTrue(surfaces(in: window).first === surface)
        XCTAssertTrue(engine.currentAVPlayer === player)
        XCTAssertTrue(layer.superlayer === surface.layer)
        XCTAssertFalse(player.currentItem === item)
        XCTAssertEqual(itemChanges, 1)
        XCTAssertEqual(nilItems, 0)
        print("Synthetic next episode: 1 item swap, 0 nil items, same view/player/layer, successor first frame ready")
    }
}
