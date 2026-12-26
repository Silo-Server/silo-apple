#if os(tvOS)
import ImageIO
import Nuke
import UIKit

/// Decodes a hero backdrop together with the small thumbnail its tint is
/// sampled from.
///
/// Decoding the file is nearly all of the work, whatever the size asked for,
/// and one image source does it once for both. Reducing the finished backdrop
/// instead leaves a second full-size copy in memory.
struct BackdropDecoder: ImageDecoding {
    /// The pixel size to fill. The pipeline doesn't tell a decoder.
    let pixelSize: CGSize
    let scale: CGFloat

    /// Nil for requests that aren't for a backdrop.
    init?(context: ImageDecodingContext) {
        guard let pixelSize = context.request.userInfo[.backdropPixelSize] as? CGSize else { return nil }
        self.pixelSize = pixelSize
        scale = CGFloat(context.request.scale)
    }

    func decode(_ data: Data) throws -> ImageContainer {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let size = Self.size(of: source) else { throw ImageDecodingError.unknown }
        let fill = max(pixelSize.width / size.width, pixelSize.height / size.height)
        guard let image = Self.thumbnail(of: source, longestEdge: max(size.width, size.height) * fill) else {
            throw ImageDecodingError.unknown
        }
        var container = ImageContainer(image: UIImage(cgImage: image, scale: scale, orientation: .up))
        container.type = AssetType(data)
        container.userInfo[.paletteSample] = Self.thumbnail(
            of: source, longestEdge: CGFloat(PosterImageCache.paletteSampleMaxPixelSize)
        ).map { UIImage(cgImage: $0) }
        return container
    }

    /// The size the picture is shown at, which a rotated file stores on its side.
    private static func size(of source: CGImageSource) -> CGSize? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
              width > 0, height > 0 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? UInt32 ?? 1
        return orientation > 4 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    private static func thumbnail(of source: CGImageSource, longestEdge: CGFloat) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            // Keeps the decoded file for the second thumbnail.
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longestEdge.rounded(),
        ] as CFDictionary)
    }
}

extension ImageRequest.UserInfoKey {
    /// Set on requests for artwork the size of a hero backdrop.
    static let backdropPixelSize: Self = "org.siloserver.silo.backdropPixelSize"
}

extension ImageContainer.UserInfoKey {
    /// The palette thumbnail decoded along with a hero backdrop.
    static let paletteSample: Self = "org.siloserver.silo.paletteSample"
}
#endif
