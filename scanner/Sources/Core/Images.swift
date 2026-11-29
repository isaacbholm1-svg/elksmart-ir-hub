import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import simd

/// Small decoded RGB image used for colouring points and solving exposure.
struct RGBImage {
    let width: Int
    let height: Int
    let pixels: [UInt8] // RGB, 3 bytes per pixel

    static func load(_ url: URL, maxSize: Int) -> RGBImage? {
        guard let image = loadCGImage(url, maxSize: maxSize) else { return nil }
        return RGBImage(image)
    }

    init?(_ image: CGImage) {
        let w = image.width, h = image.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let ok = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            rgb[i * 3] = rgba[i * 4]
            rgb[i * 3 + 1] = rgba[i * 4 + 1]
            rgb[i * 3 + 2] = rgba[i * 4 + 2]
        }
        width = w
        height = h
        pixels = rgb
    }

    /// uv in 0...1, origin top-left. Bilinear.
    @inline(__always)
    func sample(_ uv: SIMD2<Float>) -> SIMD3<Float> {
        let fx = min(max(uv.x * Float(width) - 0.5, 0), Float(width - 1))
        let fy = min(max(uv.y * Float(height) - 0.5, 0), Float(height - 1))
        let x0 = Int(fx), y0 = Int(fy)
        let x1 = min(x0 + 1, width - 1), y1 = min(y0 + 1, height - 1)
        let tx = fx - Float(x0), ty = fy - Float(y0)
        let a = pixel(x0, y0), b = pixel(x1, y0), c = pixel(x0, y1), d = pixel(x1, y1)
        let top = a + (b - a) * tx
        let bottom = c + (d - c) * tx
        return (top + (bottom - top) * ty) / 255
    }

    @inline(__always)
    private func pixel(_ x: Int, _ y: Int) -> SIMD3<Float> {
        let i = (y * width + x) * 3
        return SIMD3(Float(pixels[i]), Float(pixels[i + 1]), Float(pixels[i + 2]))
    }
}

func loadCGImage(_ url: URL, maxSize: Int? = nil) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    if let maxSize {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSize,
            kCGImageSourceCreateThumbnailWithTransform: false,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
    return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
}

func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return data as Data
}

/// Reads colours straight from ARKit's YCbCr camera image.
struct YCbCrImage {
    let luma: UnsafePointer<UInt8>
    let lumaStride: Int
    let chroma: UnsafePointer<UInt8>
    let chromaStride: Int
    let width: Int
    let height: Int

    static func with<R>(_ buffer: CVPixelBuffer, _ body: (YCbCrImage) -> R) -> R? {
        guard CVPixelBufferGetPlaneCount(buffer) >= 2 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let image = YCbCrImage(
            luma: UnsafePointer(y.assumingMemoryBound(to: UInt8.self)),
            lumaStride: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
            chroma: UnsafePointer(c.assumingMemoryBound(to: UInt8.self)),
            chromaStride: CVPixelBufferGetBytesPerRowOfPlane(buffer, 1),
            width: CVPixelBufferGetWidthOfPlane(buffer, 0),
            height: CVPixelBufferGetHeightOfPlane(buffer, 0))
        return body(image)
    }

    @inline(__always)
    func rgb(x: Int, y: Int) -> SIMD3<Float> {
        let xx = min(width - 1, max(0, x)), yy = min(height - 1, max(0, y))
        let lum = Float(luma[yy * lumaStride + xx])
        let ci = (yy / 2) * chromaStride + (xx / 2) * 2
        let cb = Float(chroma[ci]) - 128, cr = Float(chroma[ci + 1]) - 128
        let rgb = SIMD3<Float>(lum + 1.402 * cr, lum - 0.344136 * cb - 0.714136 * cr, lum + 1.772 * cb) / 255
        return rgb.clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1))
    }

    /// Focus measure: variance of a coarse Laplacian over the middle of the
    /// luma plane. Higher = sharper. Cheap enough to run every frame.
    func sharpness() -> Float {
        let step = 4
        let x0 = width / 6, x1 = width - width / 6
        let y0 = height / 6, y1 = height - height / 6
        var sum: Float = 0, sumSq: Float = 0, n: Float = 0
        var y = y0
        while y < y1 {
            let row = luma + y * lumaStride
            let up = luma + (y - 2) * lumaStride
            let down = luma + (y + 2) * lumaStride
            var x = x0
            while x < x1 {
                let c = Float(row[x]) * 4
                let lap = c - Float(row[x - 2]) - Float(row[x + 2]) - Float(up[x]) - Float(down[x])
                sum += lap
                sumSq += lap * lap
                n += 1
                x += step
            }
            y += step
        }
        guard n > 0 else { return 0 }
        let mean = sum / n
        return sumSq / n - mean * mean
    }
}

/// Writes camera frames to JPEG on a background queue.
final class JPEGWriter {
    private let queue = DispatchQueue(label: "scanner.jpeg", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    func write(_ buffer: CVPixelBuffer, to url: URL, quality: Double = 0.9) {
        queue.async { [context, colorSpace] in
            let image = CIImage(cvPixelBuffer: buffer)
            let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            try? context.writeJPEGRepresentation(of: image, to: url, colorSpace: colorSpace, options: [key: quality])
        }
    }

    /// Waits until every queued image is on disk.
    func drain() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async { c.resume() }
        }
    }
}
