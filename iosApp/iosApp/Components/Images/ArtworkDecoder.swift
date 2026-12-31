#if os(tvOS)
import ImageIO
import Nuke
import UIKit

/// Decodes artwork for the size it is drawn at.
///
/// Reducing a file costs more than decoding it. One that is hardly larger than
/// asked for keeps its size, and the screen reduces it as it does any artwork.
/// A hero backdrop also brings the small thumbnail its tint is sampled from,
/// which would otherwise take a decode of its own.
struct ArtworkDecoder: ImageDecoding {
    /// How many times the pixels asked for a file may keep.
    private static let keptExcess: CGFloat = 1.5

    /// The pixel size to fill. The pipeline doesn't tell a decoder.
    private let pixelSize: CGSize
    private let scale: CGFloat

    /// Nil for requests that don't say how large the artwork is drawn.
    init?(context: ImageDecodingContext) {
        guard let pixelSize = context.request.userInfo[.artworkPixelSize] as? CGSize else { return nil }
        self.pixelSize = pixelSize
        scale = CGFloat(context.request.scale)
    }

    func decode(_ data: Data) throws -> ImageContainer {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let size = Self.size(of: source) else { throw ImageDecodingError.unknown }
        let isHero = LargeDecodes.isLarge(pixelSize)
        let fill = max(pixelSize.width / size.width, pixelSize.height / size.height)
        let ratio = fill * fill * Self.keptExcess < 1 ? fill : 1
        let longestEdge = max(size.width, size.height) * ratio
        guard let image = Self.thumbnail(of: source, longestEdge: longestEdge, keepsFile: isHero) else {
            throw ImageDecodingError.unknown
        }
        var container = ImageContainer(image: UIImage(cgImage: image, scale: scale, orientation: .up))
        container.type = AssetType(data)
        if isHero {
            container.userInfo[.paletteSample] = Self.thumbnail(
                of: source, longestEdge: CGFloat(PosterImageCache.paletteSampleMaxPixelSize), keepsFile: true
            ).map { UIImage(cgImage: $0) }
        }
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

    /// `keepsFile` holds on to the decoded file for another thumbnail.
    private static func thumbnail(of source: CGImageSource, longestEdge: CGFloat, keepsFile: Bool) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: keepsFile,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longestEdge.rounded(),
        ] as CFDictionary)
    }
}

extension ImageRequest.UserInfoKey {
    /// The size artwork is drawn at.
    static let artworkPixelSize: Self = "org.siloserver.silo.artworkPixelSize"
}

extension ImageContainer.UserInfoKey {
    /// The palette thumbnail decoded along with a hero backdrop.
    static let paletteSample: Self = "org.siloserver.silo.paletteSample"
}
#endif
