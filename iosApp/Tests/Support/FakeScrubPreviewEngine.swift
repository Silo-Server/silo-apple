import AetherEngine
import CoreGraphics
import Foundation
@testable import Silo

/// Answers scrubs in the engine's place. `keyframe` is what the engine read
/// ahead of time from beyond the buffer.
@MainActor
final class FakeScrubPreviewEngine: ScrubPreviewEngine {
    var supportsCacheBackedStills = true
    var cached: CGImage?
    var keyframe: @MainActor (Double) async -> CGImage? = { _ in nil }
    /// Where in the film the keyframe for a target is from.
    var keyframeTime: @MainActor (Double) -> Double = { $0 }
    private(set) var keyframesAsked: [Double] = []
    private(set) var latestIsCancelled: (@Sendable () -> Bool)?

    func scrubThumbnail(atSeconds seconds: Double, maxWidth: Int) async -> CGImage? { cached }

    func scrubPreviewFrame(
        atSeconds seconds: Double, refined: Bool, maxWidth: Int,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> ScrubFrame? {
        keyframesAsked.append(seconds)
        latestIsCancelled = isCancelled
        return await keyframe(seconds).map { ScrubFrame(image: $0, actualSeconds: keyframeTime(seconds), refined: refined) }
    }

    func makeFrameExtractor(url: URL, httpHeaders: [String: String]) -> FrameExtractor {
        FrameExtractor(url: url, httpHeaders: httpHeaders)
    }

    static func image(width: Int) -> CGImage {
        CGContext(data: nil, width: width, height: 10, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    }

    static func film(_ name: String = "film") throws -> AetherLoadSpec {
        try AetherLoadSpec(offlineURL: URL(fileURLWithPath: "/nonexistent/\(name).mkv"), startPosition: 0, audioOnly: false)
    }
}
