import UIKit
import Vision

/// A photo made ready to become an item: the picture that will cover the solid, the
/// outline to cut it to, and a preview for the Add screen.
struct PreparedPhoto {
    /// JPEG that covers the solid's front.
    var texture: Data
    var shape: PhotoShape
    /// The object on a transparent background, for showing what was cut out.
    var preview: UIImage
    /// Width divided by height of the object as cut, so the typed size can keep its proportions.
    var aspect: Float
    /// False when the object could not be separated and the whole photo is used instead.
    var isCutOut: Bool
}

enum PhotoItemBuilder {
    /// Photos are worked on at this size (longer side, pixels): plenty for an item in a room
    /// view, and small enough to prepare in well under a second.
    static let workingSide = 768

    /// Runs on whatever thread calls it; call from a background task.
    static func prepare(_ photo: UIImage, cutOut: Bool) -> PreparedPhoto? {
        guard let image = rgba(from: photo, maxSide: workingSide) else { return nil }
        if cutOut, let mask = objectMask(for: image), let extent = mask.extent {
            var cropped = image.cropped(x: extent.x, y: extent.y, width: extent.width, height: extent.height)
            let croppedMask = mask.cropped(x: extent.x, y: extent.y, width: extent.width, height: extent.height)
            let preview = makeImage(cropped, mask: croppedMask)
            // Colour comes from just inside the outline, so no fringe of the old background
            // shows along the cut edge or on the sides of the solid.
            Cutout.bleed(&cropped, mask: croppedMask.eroded().eroded(), passes: 8)
            if let texture = makeImage(cropped, mask: nil)?.jpegData(compressionQuality: 0.85), let preview {
                return PreparedPhoto(texture: texture, shape: croppedMask.shape(), preview: preview,
                                     aspect: Float(extent.width) / Float(extent.height), isCutOut: true)
            }
        }
        guard let whole = makeImage(image, mask: nil), let texture = whole.jpegData(compressionQuality: 0.85) else { return nil }
        return PreparedPhoto(texture: texture, shape: .whole, preview: whole,
                             aspect: Float(image.width) / Float(image.height), isCutOut: false)
    }

    /// Finds the object: the picture's own transparency first, then Apple's subject
    /// detection, then plain-background removal.
    static func objectMask(for image: RGBAImage) -> PixelMask? {
        let candidates: [() -> PixelMask?] = [
            { Cutout.alphaMask(image) }, { subjectMask(for: image) }, { Cutout.plainBackgroundMask(image) },
        ]
        for candidate in candidates {
            if let mask = candidate()?.removingSpecks(), mask.isUsable { return mask }
        }
        return nil
    }

    /// Apple's on-device subject detection (the same that lifts subjects in Photos).
    static func subjectMask(for image: RGBAImage) -> PixelMask? {
        guard let cgImage = makeImage(image, mask: nil)?.cgImage else { return nil }
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage)
        guard (try? handler.perform([request])) != nil, let result = request.results?.first, !result.allInstances.isEmpty,
              let buffer = try? result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler),
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent32Float else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard width == image.width, height == image.height, let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var filled = [Bool](repeating: false, count: width * height)
        for y in 0..<height {
            let row = (base + y * stride).assumingMemoryBound(to: Float32.self)
            for x in 0..<width { filled[y * width + x] = row[x] > 0.5 }
        }
        return PixelMask(width: width, height: height, filled: filled)
    }

    // MARK: Pixels

    /// Draws the photo upright (phone photos carry their rotation as a tag) and no larger than `maxSide`.
    static func rgba(from photo: UIImage, maxSide: Int) -> RGBAImage? {
        let longest = max(photo.size.width, photo.size.height)
        guard longest >= 1 else { return nil }
        let scale = min(1, CGFloat(maxSide) / longest)
        let width = max(1, Int((photo.size.width * scale).rounded())), height = max(1, Int((photo.size.height * scale).rounded()))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            // UIKit drawing honours the photo's orientation; flip so row 0 ends up at the top.
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(context)
            photo.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
            UIGraphicsPopContext()
            return true
        }
        guard drawn else { return nil }
        // Undo premultiplication so colours at soft edges are not darkened.
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Int(pixels[i + 3])
            guard alpha > 0, alpha < 255 else { continue }
            for k in 0..<3 { pixels[i + k] = UInt8(min(255, Int(pixels[i + k]) * 255 / alpha)) }
        }
        return RGBAImage(width: width, height: height, pixels: pixels)
    }

    /// Makes a UIImage from pixels. With a mask, everything outside it is transparent;
    /// without one the image is opaque (transparent areas become white).
    static func makeImage(_ image: RGBAImage, mask: PixelMask?) -> UIImage? {
        var pixels = image.pixels
        for i in 0..<image.width * image.height {
            if let mask {
                if mask.filled[i] { pixels[i * 4 + 3] = 255 } else { pixels[i * 4] = 0; pixels[i * 4 + 1] = 0; pixels[i * 4 + 2] = 0; pixels[i * 4 + 3] = 0 }
            } else {
                let alpha = Int(pixels[i * 4 + 3])
                if alpha < 255 { for k in 0..<3 { pixels[i * 4 + k] = UInt8((Int(pixels[i * 4 + k]) * alpha + 255 * (255 - alpha)) / 255) } }
                pixels[i * 4 + 3] = 255
            }
        }
        let alphaInfo: CGImageAlphaInfo = mask == nil ? .noneSkipLast : .premultipliedLast
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                    bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGBitmapInfo(rawValue: alphaInfo.rawValue), provider: provider,
                                    decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
