import AVFoundation
import AetherEngine
import SwiftUI
import UIKit
import XCTest
@testable import Silo

/// Where a text subtitle is drawn. Fill crops the picture to the surface, and
/// a subtitle has to stay on the part of the picture that is still on screen.
/// One with an authored position goes to that place there.
///
/// The software route is the one under test: there the overlay works the
/// picture's rectangle out itself, where the native route reads it from the
/// player layer, which reports its own bounds in Fill.
@MainActor
final class AetherSubtitleOverlayFillLayoutTests: XCTestCase {
    private static let longLine = "The quick brown fox jumps over the lazy dog near the river bank"
    /// The fixture's own shape, so the picture covers the whole surface.
    private static let wide = CGSize(width: 600, height: 337)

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

    /// A cue that names its own place is drawn there.
    func testAnAuthoredLineIsDrawnAtItsPlace() async throws {
        let drawn = try await drawnSubtitle("SIGN", cueSettings: "line:10%", surface: Self.wide, gravity: .resizeAspect)
        XCTAssertLessThan(drawn.text.maxY, Self.wide.height / 3, "the line sits near the top")
        XCTAssertEqual(drawn.text.midX, Self.wide.width / 2, accuracy: 10, "the line is centred")
    }

    /// The side a cue is aligned to is the side it starts from.
    func testAnAuthoredLineStartsAtTheSideItIsAlignedTo() async throws {
        let left = try await drawnSubtitle("LEFT", cueSettings: "line:10% position:10% align:start",
                                           surface: Self.wide, gravity: .resizeAspect)
        XCTAssertEqual(left.text.minX, Self.wide.width * 0.1, accuracy: 10)
        let right = try await drawnSubtitle("RIGHT", cueSettings: "line:10% position:90% align:end",
                                            surface: Self.wide, gravity: .resizeAspect)
        XCTAssertEqual(right.text.maxX, Self.wide.width * 0.9, accuracy: 10)
    }

    /// In Fill, its place is measured on the part of the picture on screen.
    func testFillKeepsAnAuthoredLineOnTheScreen() async throws {
        let surface = CGSize(width: 300, height: 600)
        let drawn = try await drawnSubtitle("SIGN", cueSettings: "line:10% position:10% align:start",
                                            surface: surface, gravity: .resizeAspectFill)
        XCTAssertEqual(drawn.text.minX, surface.width * 0.1, accuracy: 20, "the line starts inside the surface")
        XCTAssertLessThan(drawn.text.maxY, surface.height / 3, "the line sits near the top")
    }

    /// A long line wraps at the picture's side instead of running over it.
    func testALongAuthoredLineWrapsInsideThePicture() async throws {
        let one = try await drawnSubtitle("SIGN", cueSettings: "line:10%", surface: Self.wide, gravity: .resizeAspect)
        let long = try await drawnSubtitle(Self.longLine, cueSettings: "line:10% position:50% align:start",
                                           surface: Self.wide, gravity: .resizeAspect)
        XCTAssertGreaterThan(long.text.height, one.text.height * 1.8, "the line takes more than one row")
        XCTAssertGreaterThanOrEqual(long.text.minX, Self.wide.width / 2 - 10)
        XCTAssertLessThan(long.text.maxX, Self.wide.width - 1, "no letter is cut at the picture's side")
    }

    /// A line that starts close to a side wraps in the room left there.
    func testAnAuthoredLineNearTheSideStaysOnThePicture() async throws {
        let words = "WIDE WORD SIGN"
        let one = try await drawnSubtitle(words, cueSettings: "line:10%", surface: Self.wide, gravity: .resizeAspect)
        XCTAssertGreaterThan(one.text.width, Self.wide.width * 0.12, "one row is wider than the room at the side")
        let drawn = try await drawnSubtitle(words, cueSettings: "line:10% position:88% align:start",
                                            surface: Self.wide, gravity: .resizeAspect)
        XCTAssertEqual(drawn.text.minX, Self.wide.width * 0.88, accuracy: 10)
        XCTAssertGreaterThan(drawn.text.height, one.text.height * 1.8, "the line takes more than one row")
        XCTAssertLessThan(drawn.text.maxX, Self.wide.width - 1, "no letter is cut at the picture's side")
    }

    /// Two tracks would cover each other if one kept its authored position.
    func testAnAuthoredLineKeepsClearOfASecondTrack() async throws {
        let one = try await drawnSubtitle("FIRST", surface: Self.wide, gravity: .resizeAspect)
        let two = try await drawnSubtitle("FIRST", cueSettings: "line:84%", secondary: "SECOND",
                                          surface: Self.wide, gravity: .resizeAspect)
        XCTAssertEqual(two.text.maxY, one.text.maxY, accuracy: 2, "the first line is in its usual place")
        XCTAssertGreaterThan(two.text.height, one.text.height * 1.8, "the second line is above it")
    }

    /// There, lines of one track that name different places are not drawn over
    /// each other, also when the viewer moved subtitles to the top. The second
    /// track's own line is blank.
    func testLinesOfOneTrackStackNextToASecondTrack() async throws {
        let one = try await drawnSubtitle("DIALOGUE", surface: Self.wide, gravity: .resizeAspect)
        for (settings, position) in [("line:10%", SubtitlePositionPreset.bottom), ("line:0", .top)] {
            let two = try await drawnSubtitle("STREET SIGN", cueSettings: settings, bottomLine: "DIALOGUE", secondary: " ",
                                              position: position, surface: Self.wide, gravity: .resizeAspect)
            XCTAssertGreaterThan(two.text.height, one.text.height * 1.8, "one line is above the other, \(position)")
            XCTAssertLessThan(two.text.height, one.text.height * 4, "both are in the track's place, \(position)")
        }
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
    /// live cues. `cueSettings` are WebVTT cue settings for sidecar cues,
    /// `bottomLine` a further cue that asks for the bottom, `secondary` a line
    /// of a second track, and `position` the viewer's setting.
    private func drawnSubtitle(
        _ lines: String...,
        live: Bool = false,
        cueSettings: String = "",
        bottomLine: String? = nil,
        secondary: String? = nil,
        position: SubtitlePositionPreset = SubtitleAppearance.default.position,
        surface: CGSize,
        gravity: AVLayerVideoGravity
    ) async throws -> (pictureSize: CGSize, text: CGRect) {
        let controller = try AetherPlaybackController()
        defer { controller.stop() }
        let engine = controller.engine
        let liveCues = LiveCues()
        var appearance = SubtitleAppearance.default
        appearance.position = position

        let window = try makeTestWindow(frame: CGRect(origin: .zero, size: surface))
        window.rootViewController = UIHostingController(
            rootView: SurfaceWithSubtitles(controller: controller, liveCues: liveCues, appearance: appearance).ignoresSafeArea()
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
            let cues = (lines.map { ($0, cueSettings) } + (bottomLine.map { [($0, "line:-1")] } ?? []))
                .map { "00:00:00.000 --> 00:00:10.000 \($0.1)\n\($0.0)\n\n" }.joined()
            try "WEBVTT\n\n\(cues)".write(to: sidecar, atomically: true, encoding: .utf8)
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
        return (pictureSize, try XCTUnwrap(text, "the subtitle is drawn on screen"))
    }

    /// The smallest rectangle around the window's near-white pixels, in
    /// points, or nil when it has none.
    private func lightPixelBounds(in window: UIWindow) -> CGRect? {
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
        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                guard pixels[index] > 200, pixels[index + 1] > 200, pixels[index + 2] > 200 else { continue }
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= 0 else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }
}

/// Live cues the test publishes once the picture's size is known.
@MainActor
@Observable
private final class LiveCues {
    var cues: [LiveSubtitleCue] = []
    var secondary: [LiveSubtitleCue] = []
}

/// The player's surface under its subtitle overlay.
private struct SurfaceWithSubtitles: View {
    let controller: AetherPlaybackController
    let liveCues: LiveCues
    let appearance: SubtitleAppearance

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
                appearance: appearance,
                subtitleSyncMs: 0
            )
        }
    }
}
