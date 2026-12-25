#if os(iOS)
import UIKit

/// CarPlay draws every cover in a square. A book's cover is upright, so it is
/// drawn whole in a square of its own, over a dim blur of itself, rather than
/// left to the car to crop or stretch.
enum CarPlayCover {
    static func squared(_ image: UIImage) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0, abs(size.width / size.height - 1) > 0.05 else { return image }
        let side = max(size.width, size.height)
        let square = CGRect(x: 0, y: 0, width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = true
        // A few pixels stretched to the square: a blur without a filter.
        let small = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8), format: format).image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        return UIGraphicsImageRenderer(size: square.size, format: format).image { context in
            context.cgContext.interpolationQuality = .high
            small.draw(in: square)
            UIColor.black.withAlphaComponent(0.45).setFill()
            context.fill(square, blendMode: .normal)
            image.draw(in: CGRect(
                x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height
            ))
        }
    }
}
#endif
