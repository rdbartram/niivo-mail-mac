import Foundation
import ImageIO
import UniformTypeIdentifiers

// COMPOSE02: image size on send (attachments and inline images): Small / Medium / Actual size. Pure ImageIO, no
// AppKit, so it runs off the main thread and CoreSelfTest pins it.
//  * Small / Medium: the longest edge is reduced to the preset (never enlarged). The EXIF orientation is applied to
//    the pixels (`kCGImageSourceCreateThumbnailWithTransform`) and the written orientation is 1, so the picture is
//    upright in every client without being rotated twice. Other metadata is kept; GPS is removed.
//  * Actual size: the pixels are not re-encoded. A JPEG / PNG / HEIC / TIFF with GPS data is copied losslessly
//    without it (`CGImageDestinationCopyImageSource` + `kCGImageMetadataShouldExcludeGPS`); the orientation tag stays.
//  * GIF (possibly animated) and unknown types pass through untouched. A result that isn't smaller is discarded.

public enum ImageSendSize: String, Codable, Sendable, Hashable, CaseIterable, Identifiable {
    case small, medium, actual
    public var id: String { rawValue }
    /// Longest edge in pixels; nil = actual size.
    public var maxPixel: Int? { switch self { case .small: 800; case .medium: 1600; case .actual: nil } }
    public var title: String { switch self { case .small: "Small"; case .medium: "Medium"; case .actual: "Actual Size" } }
}

public enum ComposerImageResize {
    /// Types we re-encode / strip. GIF stays out (animation).
    static let handled: Set<String> = ["image/jpeg", "image/png", "image/heic", "image/heif", "image/tiff"]
    public static let jpegQuality = 0.82

    public static func handles(_ a: OutgoingAttachment) -> Bool { handled.contains(a.contentType.lowercased()) }

    /// The attachment as it should go out at `size`, or nil when it goes out unchanged. A changed attachment gets a
    /// NEW id (the draft uploader skips ids it already uploaded, so the server copy is replaced) and keeps its
    /// `contentId` (inline images stay referenced from the body).
    public static func apply(_ size: ImageSendSize, to a: OutgoingAttachment) -> OutgoingAttachment? {
        guard handles(a), let src = CGImageSourceCreateWithData(a.data as CFData, nil), CGImageSourceGetCount(src) >= 1,
              let type = CGImageSourceGetType(src) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0, h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let hasGPS = props[kCGImagePropertyGPSDictionary] != nil
        let target = size.maxPixel.flatMap { m in max(w, h) > m ? m : nil }
        let out: (Data, String, String)?
        if let target { out = downscale(src, props: props, maxPixel: target, sourceType: type, mime: a.contentType, name: a.name) }
        else if hasGPS { out = stripGPS(src, type: type).map { ($0, a.contentType, a.name) } }
        else { return nil }
        guard let (data, mime, name) = out, !data.isEmpty else { return nil }
        // Downscaled but not smaller (rare) → keep the original, unless only GPS stripping was asked for.
        if target != nil, data.count >= a.data.count, !hasGPS { return nil }
        return OutgoingAttachment(name: name, contentType: mime, data: data, isInline: a.isInline, contentId: a.contentId)
    }

    static func stripGPS(_ src: CGImageSource, type: CFString) -> Data? {
        let d = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(d, type, 1, nil) else { return nil }
        // Without the source metadata passed back in, the copy loses the orientation tag (checked empirically).
        var opts: [CFString: Any] = [kCGImageMetadataShouldExcludeGPS: true, kCGImageDestinationMergeMetadata: true]
        if let m = CGImageSourceCopyMetadataAtIndex(src, 0, nil) { opts[kCGImageDestinationMetadata] = m }
        var err: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(dst, src, opts as CFDictionary, &err) else { return nil }
        return d as Data
    }

    static func downscale(_ src: CGImageSource, props: [CFString: Any], maxPixel: Int, sourceType: CFString,
                          mime: String, name: String) -> (Data, String, String)? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,   // orientation applied to the pixels
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        // HEIC / TIFF go out as JPEG (what every recipient can open); PNG stays PNG (transparency, screenshots).
        let png = mime.lowercased() == "image/png"
        let outType = (png ? UTType.png : UTType.jpeg).identifier as CFString
        let outMime = png ? "image/png" : "image/jpeg"
        var outName = name
        if !png, !["jpg", "jpeg"].contains((name as NSString).pathExtension.lowercased()) {
            outName = (name as NSString).deletingPathExtension + ".jpg"
        }
        var meta = props
        meta.removeValue(forKey: kCGImagePropertyGPSDictionary)
        for k in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight, kCGImagePropertyDepth, kCGImagePropertyHasAlpha,
                  kCGImagePropertyColorModel, kCGImagePropertyProfileName] { meta.removeValue(forKey: k) }
        meta[kCGImagePropertyOrientation] = 1
        if var tiff = meta[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1; meta[kCGImagePropertyTIFFDictionary] = tiff
        }
        if var exif = meta[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif.removeValue(forKey: kCGImagePropertyExifPixelXDimension); exif.removeValue(forKey: kCGImagePropertyExifPixelYDimension)
            meta[kCGImagePropertyExifDictionary] = exif
        }
        if !png { meta[kCGImageDestinationLossyCompressionQuality] = jpegQuality }
        let d = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(d, outType, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, img, meta as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { return nil }
        return (d as Data, outMime, outName)
    }
}
