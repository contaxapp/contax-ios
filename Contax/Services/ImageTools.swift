import Foundation
#if canImport(UIKit)
import UIKit
public typealias PlatformImage = UIImage
#elseif canImport(AppKit)
import AppKit
public typealias PlatformImage = NSImage
#endif

enum ImageTools {
    static func thumbnail(from data: Data, side: CGFloat = 240) -> Data? {
        guard let image = PlatformImage(data: data) else { return nil }
        return thumbnail(from: image, side: side)
    }

    static func thumbnail(from image: PlatformImage, side: CGFloat = 240) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = side / min(size.width, size.height)
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let rect = CGRect(x: (side - target.width) / 2, y: (side - target.height) / 2, width: target.width, height: target.height)
        return render(size: CGSize(width: side, height: side)) { image.draw(in: rect) }.flatMap { jpeg($0, quality: 0.8) }
    }

    /// Downscales large photos before storing (CloudKit assets are cheaper when small).
    static func normalized(_ image: PlatformImage, maxSide: CGFloat = 1200, quality: CGFloat = 0.82) -> Data? {
        let size = image.size
        let scale = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        return render(size: target) { image.draw(in: CGRect(origin: .zero, size: target)) }.flatMap { jpeg($0, quality: quality) }
    }

    private static func render(size: CGSize, _ draw: () -> Void) -> PlatformImage? {
        #if canImport(UIKit)
        return UIGraphicsImageRenderer(size: size).image { _ in draw() }
        #else
        let img = NSImage(size: size)
        img.lockFocus()
        draw()
        img.unlockFocus()
        return img
        #endif
    }

    static func jpeg(_ image: PlatformImage, quality: CGFloat) -> Data? {
        #if canImport(UIKit)
        return image.jpegData(compressionQuality: quality)
        #else
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: quality])
        #endif
    }
}

#if canImport(UIKit)
import ImageIO

/// Decoded, display-sized avatar images. `AvatarView` used to run `UIImage(data:)` (a full JPEG decode at
/// the stored size, decompressed lazily on the main thread at draw time) in every `body` evaluation of
/// every visible row.
enum AvatarImageCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 600
        c.totalCostLimit = 48 * 1024 * 1024
        return c
    }()

    /// Content key. `Data.hashValue` only hashes the first 80 bytes, and JPEG headers from the same encoder
    /// are nearly identical, so this hashes every byte (≈15 µs for a 20 KB thumbnail).
    static func key(for data: Data, pixelSize: Int) -> NSString {
        var h = Hasher()
        data.withUnsafeBytes { h.combine(bytes: $0) }
        return "\(data.count)-\(h.finalize())-\(pixelSize)" as NSString
    }

    static func cached(_ data: Data, pixelSize: Int) -> UIImage? {
        cache.object(forKey: key(for: data, pixelSize: pixelSize))
    }

    /// Downsampled and fully decoded (safe to call off the main thread).
    static func decode(_ data: Data, pixelSize: Int) -> UIImage? {
        let k = key(for: data, pixelSize: pixelSize)
        if let hit = cache.object(forKey: k) { return hit }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(pixelSize, 1),
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let image = UIImage(cgImage: cg)
        cache.setObject(image, forKey: k, cost: cg.bytesPerRow * cg.height)
        return image
    }
}
#endif
