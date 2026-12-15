import Nuke
import SwiftUI

/// Color palette sampled from an audiobook cover, used to build the ambient
/// backdrop behind the player. Four quadrant averages drive the mesh gradient
/// corners, the full-frame average anchors its center, and the most vivid
/// quadrant becomes the accent that tints the transport controls.
struct AudioCoverPalette: Equatable {
    /// Quadrant averages in [topLeading, topTrailing, bottomLeading,
    /// bottomTrailing] order, normalized toward the OLED-dark theme.
    let corners: [Color]
    let center: Color
    let accent: Color

    /// Neutral near-black palette shown before sampling resolves (or
    /// when the book has no cover): reads as the plain app background
    /// with a faint cool cast rather than a sudden color flash.
    static let fallback = AudioCoverPalette(
        corners: [
            Color(red: 0.10, green: 0.11, blue: 0.15),
            Color(red: 0.07, green: 0.08, blue: 0.12),
            Color(red: 0.06, green: 0.06, blue: 0.10),
            Color(red: 0.09, green: 0.09, blue: 0.13),
        ],
        center: Color(red: 0.07, green: 0.08, blue: 0.11),
        accent: .siloPrimary
    )
}

/// Samples `AudioCoverPalette` values off the main actor using
/// `HeroBackdropPalette`'s shared single-pass 24×24 `CGContext` bitmap sampler
/// and a session URL cache.
enum AudioCoverPaletteSampler {
    private static let sampleEdge = 24
    @MainActor private static var cache: [String: AudioCoverPalette] = [:]

    @concurrent
    static func palette(for urlString: String?) async -> AudioCoverPalette? {
        guard let urlString, let url = URL(string: urlString) else { return nil }
        if let cached = await MainActor.run(body: { cache[url.absoluteString] }) {
            return cached
        }
        let request = PosterImageCache.paletteSampleRequest(for: url)
        guard let image = try? await ImagePipeline.shared.image(for: request) else {
            return nil
        }
        guard !Task.isCancelled, let sampled = samplePalette(from: image), !Task.isCancelled else { return nil }
        await MainActor.run { cache[url.absoluteString] = sampled }
        return sampled
    }

    private static func samplePalette(from image: PlatformImage) -> AudioCoverPalette? {
        let edge = sampleEdge
        guard let pixels = HeroBackdropPalette.samplePixels(from: image, edge: edge),
              pixels.count == edge * edge else { return nil }

        let half = edge / 2
        // Top-leading, top-trailing, bottom-leading, bottom-trailing sums.
        var rSum = [0.0, 0.0, 0.0, 0.0]
        var gSum = [0.0, 0.0, 0.0, 0.0]
        var bSum = [0.0, 0.0, 0.0, 0.0]
        var counts = [0.0, 0.0, 0.0, 0.0]

        for y in 0..<edge {
            let rowBit = y < half ? 0 : 2
            for x in 0..<edge {
                let quadrant = rowBit + (x < half ? 0 : 1)
                let pixel = pixels[y * edge + x]
                rSum[quadrant] += pixel.r
                gSum[quadrant] += pixel.g
                bSum[quadrant] += pixel.b
                counts[quadrant] += 1
            }
        }

        let rawCorners = (0..<4).map { q in
            let n = max(counts[q], 1)
            return HeroBackdropPalette.RGB(r: rSum[q] / n, g: gSum[q] / n, b: bSum[q] / n)
        }
        let total = max(counts.reduce(0, +), 1)
        let rawCenter = HeroBackdropPalette.RGB(
            r: rSum.reduce(0, +) / total,
            g: gSum.reduce(0, +) / total,
            b: bSum.reduce(0, +) / total
        )

        let accentSource = rawCorners.max(by: { $0.audioVividness < $1.audioVividness }) ?? rawCenter
        return AudioCoverPalette(
            corners: rawCorners.map { $0.dimmedForAudioBackdrop().color },
            center: rawCenter.dimmedForAudioBackdrop().color,
            accent: accentSource.boostedForAudioAccent().color
        )
    }
}

extension HeroBackdropPalette.RGB {
    /// Saturation weighted by brightness — favors colors that read as
    /// "the" cover color over both dark mud and washed-out highlights.
    var audioVividness: Double {
        let (_, saturation, value) = hsv
        return saturation * (0.35 + 0.65 * value)
    }

    /// Pull the sample down toward the OLED background so the mesh sits
    /// behind controls without fighting them, keeping a floor so very
    /// dark covers still read as tinted.
    func dimmedForAudioBackdrop() -> HeroBackdropPalette.RGB {
        let target = 0.16
        let lum = luminance
        let scale: Double
        if lum <= 0.001 {
            return HeroBackdropPalette.RGB(r: 0.05, g: 0.05, b: 0.07)
        } else if lum > target {
            scale = target / lum
        } else {
            scale = min(1.6, target / max(lum, 0.04))
        }
        return HeroBackdropPalette.RGB(r: min(1, r * scale), g: min(1, g * scale), b: min(1, b * scale))
    }

    /// Lift the sample into a control tint: bright enough to pass on
    /// dark glass, without turning monochrome covers neon.
    func boostedForAudioAccent() -> HeroBackdropPalette.RGB {
        guard hsv.saturation >= 0.15 else {
            return HeroBackdropPalette.RGB(r: 0.93, g: 0.93, b: 0.93)
        }
        let target = 0.62
        guard luminance < target else { return self }
        // Scaling alone clips saturated channels before dark blues reach
        // the target. Mix in just enough white to keep black controls legible.
        let scale = min(target / max(luminance, 0.001), 1 / max(r, g, b))
        let lifted = HeroBackdropPalette.RGB(r: r * scale, g: g * scale, b: b * scale)
        let white = max(0, (target - lifted.luminance) / (1 - lifted.luminance))
        return HeroBackdropPalette.RGB(
            r: lifted.r + (1 - lifted.r) * white,
            g: lifted.g + (1 - lifted.g) * white,
            b: lifted.b + (1 - lifted.b) * white
        )
    }
}
