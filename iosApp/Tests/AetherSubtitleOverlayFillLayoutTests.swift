import AVFoundation
import AetherEngine
import SwiftUI
import UIKit
import XCTest
@testable import Silo

/// Fill crops the picture to the surface. A subtitle with no authored
/// position has to stay on the part of the picture that is still on screen.
///
/// The software route is the one under test: there the overlay works the
/// picture's rectangle out itself, where the native route reads it from the
/// player layer, which reports its own bounds in Fill.
@MainActor
final class AetherSubtitleOverlayFillLayoutTests: XCTestCase {
    private static let longLine = "The quick brown fox jumps over the lazy dog near the river bank"

    /// The fixture filling a tall surface loses its left and right.
    func testFillKeepsALongLineInsideASurfaceNarrowerThanThePicture() async throws {
        let surface = CGSize(width: 300, height: 600)
        let drawn = try await drawnSubtitle(Self.longLine, surface: surface, gravity: .resizeAspectFill)
        XCTAssertGreaterThan(surface.height * drawn.pictureSize.width / drawn.pictureSize.height, surface.width,
                             "Fill crops the picture's sides here")
        XCTAssertGreaterThanOrEqual(drawn.text.minX, 10, "the line starts inside the surface")
        XCTAssertLessThanOrEqual(drawn.text.maxX, surface.width - 10, "the line ends inside the surface")
    }

    /// The same picture filling a wide surface loses its top and bottom.
    func testFillKeepsTheLineAboveTheBottomOfASurfaceWiderThanThePicture() async throws {
        try await assertFillKeepsTheLineAboveTheBottom(live: false)
    }

    /// Live cues take their own path through the overlay.
    func testFillKeepsALiveLineAboveTheBottomOfASurfaceWiderThanThePicture() async throws {
        try await assertFillKeepsTheLineAboveTheBottom(live: true)
    }

    /// Fit shows the whole picture, and the subtitle stays on it. A square
    /// surface letterboxes the fixture to a band across its middle.
    func testFitKeepsTheLineOnTheLetterboxedPicture() async throws {
        let surface = CGSize(width: 600, height: 600)
        let drawn = try await drawnSubtitle("SUBTITLE LINE", surface: surface, gravity: .resizeAspect)
        let pictureHeight = surface.width * drawn.pictureSize.height / drawn.pictureSize.width
        XCTAssertLessThan(pictureHeight, surface.height, "Fit letterboxes the picture here")
        XCTAssertGreaterThan(drawn.text.minY, surface.height / 2, "the line sits in the picture's lower half")
        XCTAssertLessThan(drawn.text.maxY, (surface.height + pictureHeight) / 2,
                          "the line stays above the picture's bottom edge")
    }

    /// Two cues on screen at the same time are drawn one above the other,
    /// where both can be read, instead of on top of each other.
    func testCuesShownTogetherStackInsteadOfOverlapping() async throws {
        let surface = CGSize(width: 600, height: 600)
        let one = try await drawnSubtitle("NAME CARD", surface: surface, gravity: .resizeAspect)
        let two = try await drawnSubtitle("NAME CARD", "DIALOGUE LINE", surface: surface, gravity: .resizeAspect)
        XCTAssertGreaterThan(two.text.height, one.text.height * 1.8, "the second cue adds a line above the first")
    }

    /// The second language would land on a line its author placed, which
    /// nothing moves out of the way.
    func testASecondLanguageStaysAtItsUsualPlaceBesideAnAuthoredLine() async throws {
        let drawn = try await drawnSubtitle(
            "AUTHORED", cueSettings: "line:50%", secondary: "SECOND", place: SubtitlePlace(y: 100),
            surface: CGSize(width: 600, height: 337), gravity: .resizeAspect
        )
        XCTAssertGreaterThan(drawn.text.minY, 100, "nothing is drawn at the top, where the viewer put other text")
    }

    /// Two lines are taller than the distance the languages keep. The second
    /// one is clear of them before the text is moved, not only meanwhile.
    func testTheSecondLanguageDoesNotJumpWhenMovingStarts() async throws {
        let surface = CGSize(width: 600, height: 337)
        let playing = try await drawnSubtitle(
            "FIRST LINE", "SECOND LINE", secondary: "OTHER", surface: surface, gravity: .resizeAspect
        )
        let opened = try await drawnSubtitle(
            "FIRST LINE", "SECOND LINE", secondary: "OTHER", isMeasured: true, surface: surface, gravity: .resizeAspect
        )
        XCTAssertEqual(playing.text.minY, opened.text.minY, accuracy: 1)
        XCTAssertEqual(playing.text.maxY, opened.text.maxY, accuracy: 1)
    }

    /// The height is that of the screen, whatever the film's shape and zoom.
    func testASavedPlaceReachesTheEdgesInFitAndFill() async throws {
        let surface = CGSize(width: 390, height: 700)
        for (height, edge) in [(0, \CGRect.maxY), (100, \CGRect.minY)] {
            for gravity in [AVLayerVideoGravity.resizeAspect, .resizeAspectFill] {
                let drawn = try await drawnSubtitle(
                    "LINE", place: SubtitlePlace(y: height), surface: surface, gravity: gravity
                )
                // The box around the letters is a little larger than they are.
                XCTAssertEqual(drawn.text[keyPath: edge], height == 0 ? 700 : 0, accuracy: 15, "\(height) \(gravity.rawValue)")
            }
        }
    }

    #if os(iOS)
    /// Fit keeps the picture clear of the housing. Moved text goes past it and
    /// is not cut off there.
    func testMovedTextIsDrawnBeyondThePictureOfAnUprightPhone() async throws {
        let shape = CGSize(width: 390, height: 844)
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        let liveCues = LiveCues()
        liveCues.cues = [LiveSubtitleCue(text: "LINE", startMs: 0, endMs: 10_000)]
        for (height, edge) in [(0, \CGRect.maxY), (100, \CGRect.minY)] {
            let host = UIHostingController(rootView: PlayerSurfaceLayout(isPreview: false, fitsSafeArea: true) {
                SurfaceWithSubtitles(controller: controller, liveCues: liveCues, place: SubtitlePlace(y: height))
            } content: { Color.black })
            host.additionalSafeAreaInsets = UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0)
            let window = try makeTestWindow(frame: CGRect(origin: .zero, size: shape))
            window.rootViewController = host
            window.isHidden = false
            defer { window.isHidden = true; window.rootViewController = nil }
            var text: CGRect?
            try await wait { text = lightPixelBounds(in: window)?.bounds; return text != nil }
            XCTAssertEqual(try XCTUnwrap(text)[keyPath: edge], height == 0 ? 844 : 0, accuracy: 15, "\(height)")
        }
    }
    #endif

    /// Settings has no picture, so it works out where the player would draw a
    /// preset on this device held sideways, however it is held now.
    func testSettingsKnowsWhereThePlayerDrawsAPresetSideways() async throws {
        let screen = try makeTestWindow(frame: .zero).screen.bounds.size
        let sideways = CGSize(width: max(screen.width, screen.height), height: min(screen.width, screen.height))
        #if os(tvOS)
        let shapes = [sideways]
        #else
        let shapes = [sideways, CGSize(width: sideways.height, height: sideways.width)]
        #endif
        for preset in SubtitlePositionPreset.allCases {
            let placement = SubtitlePlacement(preset: preset)
            let playing = try await measuredInThePlayer(placement, on: sideways)
            for shape in shapes {
                let settings = SubtitleStackMeasurement()
                let name = "\(preset) on \(shape)"
                let untouched = try await previewText(placement, settings, on: shape)
                let shown = settings.height(of: placement)
                XCTAssertEqual(shown, playing.height, name)
                XCTAssertEqual(settings.height(steppingTo: shown + 1, from: placement), playing.stepped(up: true), name)
                XCTAssertEqual(settings.height(steppingTo: shown - 1, from: placement), playing.stepped(up: false), name)

                // The preview is a small widescreen picture with its own
                // presets, and goes on from there.
                let own = try await previewText(placement, nil, on: shape)
                XCTAssertEqual(untouched, own, name)
                for steps in [3, -3] {
                    let stepped = SubtitlePlacement(preset: preset, place: SubtitlePlace(y: shown + steps))
                    let moved = try await previewText(stepped, SubtitleStackMeasurement(), on: shape)
                    XCTAssertTrue((1...8).contains((untouched.minY - moved.minY) * CGFloat(steps.signum())), "\(steps), \(name)")
                }
            }
        }
    }

    /// Where the settings preview draws its sample, once the player's height
    /// for it is known.
    private func previewText(
        _ placement: SubtitlePlacement, _ measurement: SubtitleStackMeasurement?, on shape: CGSize
    ) async throws -> CGRect {
        var appearance = SubtitleAppearance.default
        appearance.position = placement.preset
        let window = try host(
            Color.black.ignoresSafeArea().overlay {
                SubtitleAppearancePreview(
                    appearance: appearance, showsBackdrop: false, placement: placement, measurement: measurement
                ).frame(width: 350)
            }, on: shape
        )
        defer { window.isHidden = true; window.rootViewController = nil }
        try await wait { (measurement == nil || measurement?.settled != nil) && lightPixelBounds(in: window) != nil }
        return try XCTUnwrap(lightPixelBounds(in: window)).bounds
    }

    /// The player's own surface with the bundled widescreen film.
    private func measuredInThePlayer(
        _ placement: SubtitlePlacement, on shape: CGSize
    ) async throws -> SubtitleStackMeasurement.Value {
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        let measurement = SubtitleStackMeasurement()
        let liveCues = LiveCues()
        let window = try host(
            PlayerSurfaceLayout(isPreview: false, fitsSafeArea: true) {
                SurfaceWithSubtitles(
                    controller: controller, liveCues: liveCues, preset: placement.preset, measurement: measurement
                )
            } content: { Color.black }, on: shape, safeArea: Self.sidewaysSafeArea
        )
        defer { window.isHidden = true; window.rootViewController = nil }
        let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "v3_h264_aac", withExtension: "mp4"))
        var options = LoadOptions()
        options.preferredDecodePath = .software
        try await controller.engine.load(url: video, options: options)
        try await wait { controller.engine.softwareDisplaySize != nil }
        // Measured only now, with the film's size in hand.
        liveCues.isMeasured = true
        try await wait { measurement.settled != nil }
        return try XCTUnwrap(measurement.settled)
    }

    /// What a phone's housing covers when it is held sideways. The test's
    /// window has the safe area of the way the simulator is held.
    private static var sidewaysSafeArea: EdgeInsets? {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
            ? EdgeInsets(top: 0, leading: 59, bottom: 21, trailing: 59) : EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0)
        #else
        nil
        #endif
    }

    private func host<Content: View>(_ content: Content, on shape: CGSize, safeArea: EdgeInsets? = nil) throws -> UIWindow {
        let window = try makeTestWindow(frame: CGRect(origin: .zero, size: shape))
        let host = UIHostingController(rootView: content.safeAreaPadding(safeArea ?? EdgeInsets()))
        if safeArea != nil { host.safeAreaRegions = [] }
        window.rootViewController = host
        window.isHidden = false
        return window
    }

    private func wait(for condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition(), .now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition())
    }

    /// Two places for the text at once would say nothing about either.
    func testNoSampleShowsWhileAnAuthoredLineIsOnScreen() async throws {
        let drawn = try await drawnSubtitle(
            "AUTHORED", cueSettings: "line:10%", place: SubtitlePlace(y: 0), isMoving: true,
            surface: CGSize(width: 600, height: 337), gravity: .resizeAspect
        )
        // The outline crosses a column twice, two points thick; letters fill more.
        XCTAssertLessThanOrEqual(drawn.lowerHalfColumn, 8)
    }

    private func assertFillKeepsTheLineAboveTheBottom(live: Bool) async throws {
        let surface = CGSize(width: 600, height: 200)
        let drawn = try await drawnSubtitle("SUBTITLE LINE", live: live, surface: surface, gravity: .resizeAspectFill)
        XCTAssertGreaterThan(surface.width * drawn.pictureSize.height / drawn.pictureSize.width, surface.height,
                             "Fill crops the picture's top and bottom here")
        XCTAssertLessThanOrEqual(drawn.text.maxY, surface.height - 10,
                                 "the line sits above the surface's bottom edge")
    }

    /// Plays the bundled video on a surface of the given size, shows the
    /// lines over it as cues on screen at the same time, and returns the
    /// picture's size with where their text was drawn, in the surface's
    /// points. The cues come from a sidecar, or are handed to the overlay as
    /// live cues.
    private func drawnSubtitle(
        _ lines: String...,
        live: Bool = false,
        cueSettings: String = "",
        secondary: String? = nil,
        place: SubtitlePlace = SubtitlePlace(),
        isMeasured: Bool = false,
        isMoving: Bool = false,
        surface: CGSize,
        gravity: AVLayerVideoGravity
    ) async throws -> (pictureSize: CGSize, text: CGRect, lowerHalfColumn: Int) {
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        let engine = controller.engine
        let liveCues = LiveCues()

        let window = try makeTestWindow(frame: CGRect(origin: .zero, size: surface))
        window.rootViewController = UIHostingController(
            rootView: SurfaceWithSubtitles(
                controller: controller, liveCues: liveCues, place: place, isMoving: isMoving,
                isMeasured: isMoving || isMeasured
            ).ignoresSafeArea()
        )
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "v3_h264_aac", withExtension: "mp4"))
        var options = LoadOptions()
        options.preferredDecodePath = .software
        engine.videoGravity = gravity
        try await engine.load(url: video, options: options)
        XCTAssertEqual(engine.videoGravity, gravity, "loading keeps the chosen gravity")
        let pictureDeadline = ContinuousClock.now + .seconds(15)
        while engine.softwareDisplaySize == nil, ContinuousClock.now < pictureDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let pictureSize = try XCTUnwrap(engine.softwareDisplaySize, "the software route reports the picture's size")

        // The cue arrives after the picture's size is known, so the overlay
        // lays it out with that size in hand.
        let sidecar = FileManager.default.temporaryDirectory.appendingPathComponent("fill-\(UUID().uuidString).vtt")
        defer { try? FileManager.default.removeItem(at: sidecar) }
        if live {
            liveCues.cues = lines.map { LiveSubtitleCue(text: $0, startMs: 0, endMs: 10_000) }
        } else {
            liveCues.secondary = secondary.map { [LiveSubtitleCue(text: $0, startMs: 0, endMs: 10_000)] } ?? []
            let vtt = "WEBVTT\n\n" + lines.map { "00:00:00.000 --> 00:00:10.000 \(cueSettings)\n\($0)\n\n" }.joined()
            try vtt.write(to: sidecar, atomically: true, encoding: .utf8)
            let appID = SubtitleTrackIdSpace.makeSidecarTrackId(urlIndex: 3)
            controller.addExternalSubtitleTrack(ExternalSubtitleTrack(url: sidecar), appTrackID: appID)
            controller.selectSubtitleTrack(id: appID)
            let decodeDeadline = ContinuousClock.now + .seconds(5)
            while engine.subtitleCues.isEmpty, ContinuousClock.now < decodeDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(engine.subtitleCues.isEmpty, "Aether decodes the sidecar")
        }

        let drawDeadline = ContinuousClock.now + .seconds(2)
        var text = lightPixelBounds(in: window)
        while text == nil, ContinuousClock.now < drawDeadline {
            try await Task.sleep(for: .milliseconds(50))
            text = lightPixelBounds(in: window)
        }
        return (pictureSize, try XCTUnwrap(text?.bounds, "the subtitle is drawn on screen"), text?.lowerHalfColumn ?? 0)
    }

    /// The smallest rectangle around the window's near-white pixels, in
    /// points, and the most of them in one column of the lower half, or nil
    /// when it has none.
    private func lightPixelBounds(in window: UIWindow) -> (bounds: CGRect, lowerHalfColumn: Int)? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width, height = cgImage.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var minX = width, maxX = -1, minY = height, maxY = -1
        var columns = [Int](repeating: 0, count: width)
        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                guard pixels[index] > 200, pixels[index + 1] > 200, pixels[index + 2] > 200 else { continue }
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
                if y > height / 2 { columns[x] += 1 }
            }
        }
        guard maxX >= 0 else { return nil }
        // Not the outline's own sides, which are as tall as the text.
        return (CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1),
                columns[(width / 2 - 40)...(width / 2 + 40)].max() ?? 0)
    }
}

/// Live cues the test publishes once the picture's size is known.
@MainActor
@Observable
private final class LiveCues {
    var cues: [LiveSubtitleCue] = []
    var isMeasured = false
    var secondary: [LiveSubtitleCue] = []
}

/// The player's surface under its subtitle overlay.
private struct SurfaceWithSubtitles: View {
    let controller: AetherPlaybackController
    let liveCues: LiveCues
    var preset = SubtitlePositionPreset.bottom
    var place = SubtitlePlace()
    var isMoving = false
    var isMeasured = false
    var measurement = SubtitleStackMeasurement()

    var body: some View {
        ZStack {
            AetherPlayerSurface(engine: controller.engine)
            // Covers the picture, so the only light pixels are the cue's text.
            Color.black
            AetherSubtitleOverlay(
                engine: controller.engine,
                assSubtitles: controller.assSubtitles,
                cueHold: controller.cueHold,
                sourceTime: 2,
                primaryUsesMovieTimeline: true,
                secondaryUsesMovieTimeline: true,
                livePrimaryCues: liveCues.cues,
                liveSecondaryCues: liveCues.secondary,
                appearance: .default,
                subtitleSyncMs: 0,
                placement: SubtitlePlacement(preset: preset, place: place),
                isMoving: isMoving,
                measurement: isMeasured || liveCues.isMeasured ? measurement : nil
            )
        }
    }
}
