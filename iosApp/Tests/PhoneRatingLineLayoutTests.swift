#if os(iOS)
import SwiftUI
import XCTest
@testable import Silo

/// Draws the title page's closed rating line and measures what appears. A
/// score that has room must be drawn, whatever width its digits and the text
/// size give it.
@MainActor
final class PhoneRatingLineLayoutTests: XCTestCase {
    /// The line's width on a 402pt iPhone.
    private let lineWidth: CGFloat = 362

    func testScoresThatFitAreDrawnAndCentredWithTheChip() throws {
        for personal in [0, 9] {
            let chipWidth = try XCTUnwrap(drawnSpan([], size: 15, personal: personal)).width
            for size in stride(from: CGFloat(13), through: 24, by: 1) {
                for score in [6.0, 7.2, 7.4, 10.0] {
                    let all = [
                        DisplayRating(source: "imdb", name: "IMDb", display: DisplayRating.oneDecimal(score)),
                        DisplayRating(source: "tmdb", name: "TMDB", display: DisplayRating.oneDecimal(score)),
                        DisplayRating(source: "rt_critic", name: "RT", display: "\(Int(score * 10))%")
                    ]
                    for count in 1...all.count {
                        let ratings = Array(all.prefix(count))
                        let rows = DisplayRating.rowCandidates(ratings).map { rowWidth($0, size: size) + chipWidth }
                        // The chip's drawn width leaves out its blank edges, so
                        // whether a row this near the limit fits is unclear.
                        if rows.contains(where: { abs($0 - lineWidth) < 8 }) { continue }
                        // The longest row that has room, or the chip alone.
                        let expected = rows.first { $0 < lineWidth } ?? chipWidth
                        let span = try XCTUnwrap(drawnSpan(ratings, size: size, personal: personal))
                        let context = "\(count) score(s) of \(score) at \(size)pt, personal rating \(personal)"
                        XCTAssertEqual(span.width, expected, accuracy: 3, context)
                        XCTAssertEqual(span.mid, lineWidth / 2, accuracy: 2, context)
                    }
                }
            }
        }
    }

    /// The scores 16pt apart, with the 14pt before the chip.
    private func rowWidth(_ ratings: [DisplayRating], size: CGFloat) -> CGFloat {
        ratings.map { width(of: RatingEntryView(rating: $0, size: size)) }.reduce(0, +)
            + CGFloat(ratings.count - 1) * 16 + 14
    }

    private func width(of view: some View) -> CGFloat {
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 1000, height: 1000)).width
    }

    /// The first and last drawn columns of the line, in points.
    private func drawnSpan(_ ratings: [DisplayRating], size: CGFloat, personal: Int) throws -> (width: CGFloat, mid: CGFloat)? {
        let line = PhoneRatingLine(
            ratings: ratings,
            ratingSize: size,
            ratingLimit: DisplayRating.phoneLimit,
            alignment: .center,
            slot: PhoneRatingSlot(score: RatingScore(personal), isWatched: false, controller: PhoneRatingController())
        )
        .frame(width: lineWidth)
        let renderer = ImageRenderer(content: line)
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.cgImage)
        var alpha = [UInt8](repeating: 0, count: image.width * image.height)
        try alpha.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        let drawn = (0..<image.width).filter { x in
            (0..<image.height).contains { alpha[$0 * image.width + x] > 40 }
        }
        guard let first = drawn.first, let last = drawn.last else { return nil }
        return (CGFloat(last - first + 1) / 3, CGFloat(first + last + 1) / 6)
    }
}
#endif
