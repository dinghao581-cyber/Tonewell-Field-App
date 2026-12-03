import CoreImage
import Foundation
import Accelerate
import ImageIO

enum ExportValidation {
    enum Failure: Error { case render, blank, blankSource, invalidFile, memory }
    // The completed bitmap's 64-pixel grid is independent of the export context's tile cache.
    static let probe = CIContext(options: [.cacheIntermediates: false])

    // Keep the original bitmap API, including its color space and band bounds. Check known alpha locations.
    static func render(_ image: CIImage, rect: CGRect, into bytes: UnsafeMutableRawPointer, rowBytes: Int,
                       format: CIFormat, space: CGColorSpace?, context: CIContext, inject: Bool = false) throws {
        let width = Int(rect.width), height = Int(rect.height)
        if format == .RGBA8 {
            context.render(image, toBitmap: bytes, rowBytes: rowBytes, bounds: rect, format: format, colorSpace: space)
            return
        }
        // Half-float NaN is distinct from transparent zero. JPEG XL gets opaque RGBA16 tiles.
        let sentinel: UInt16 = format == .RGBAh ? 0x7e6b : 0x1234
        func alpha(_ x: Int, _ y: Int) -> UnsafeMutablePointer<UInt16> {
            (bytes + y * rowBytes + x * 8 + 6).assumingMemoryBound(to: UInt16.self)
        }
        let columns = Set([0, width / 4, width / 2, width * 3 / 4, width - 1])
        let rows = Set([0, height / 4, height / 2, height * 3 / 4, height - 1])
        for y in rows { for x in columns { alpha(x, y).pointee = sentinel } }
        if !inject {
            context.render(image, toBitmap: bytes, rowBytes: rowBytes, bounds: rect, format: format, colorSpace: space)
        }
        for y in rows { for x in columns {
            if alpha(x, y).pointee == sentinel { throw Failure.render }
        } }
    }

    // Color is already final. Preserve opaque RGB bit patterns and unassociate partial pixels before dropping alpha.
    static func makeOpaque(_ bytes: UnsafeMutableRawPointer, pixels: Int) {
        let values = bytes.assumingMemoryBound(to: UInt16.self)
        #if arch(arm64)
        for i in stride(from: 0, to: pixels * 4, by: 4) {
            let a = Float16(bitPattern: values[i + 3])
            if a == 1 { continue }
            if a > 0 && a.isFinite {
                for c in i..<(i + 3) { values[c] = (Float16(bitPattern: values[c]) / a).bitPattern }
            } else {
                for c in i..<(i + 3) { values[c] = 0 }
            }
            values[i + 3] = Float16(1).bitPattern
        }
        #else
        // Intel Macs (the Mac App Store build is universal) have no Float16: the same steps through vImage's IEEE conversions.
        // Half / half divided in Float32 and rounded once to half equals the Float16 quotient (24 >= 2 x 11 + 2 bits).
        func float(_ b: UInt16) -> Float {
            var h = b, f: Float = 0
            var src = vImage_Buffer(data: &h, height: 1, width: 1, rowBytes: 2), dst = vImage_Buffer(data: &f, height: 1, width: 1, rowBytes: 4)
            _ = vImageConvert_Planar16FtoPlanarF(&src, &dst, 0); return f
        }
        func half(_ f: Float) -> UInt16 {
            var x = f, h: UInt16 = 0
            var src = vImage_Buffer(data: &x, height: 1, width: 1, rowBytes: 4), dst = vImage_Buffer(data: &h, height: 1, width: 1, rowBytes: 2)
            _ = vImageConvert_PlanarFtoPlanar16F(&src, &dst, 0); return h
        }
        for i in stride(from: 0, to: pixels * 4, by: 4) {
            if values[i + 3] == 0x3C00 { continue }         // 1.0
            let a = float(values[i + 3])
            if a == 1 { continue }
            if a > 0 && a.isFinite {
                for c in i..<(i + 3) { values[c] = half(float(values[c]) / a) }
            } else {
                for c in i..<(i + 3) { values[c] = 0 }
            }
            values[i + 3] = 0x3C00
        }
        #endif
    }

    struct Sample {
        let coverage: Double, mean: Double, variance: Double
        var deviation: Double { sqrt(variance) }
        var isBlankSource: Bool { coverage <= 0.01 || deviation <= 0.5 }
        init(_ rgba: [UInt8]) {
            var n = 0, sum = 0.0, squares = 0.0
            for i in stride(from: 0, to: rgba.count, by: 4) where rgba[i + 3] > 2 {
                let y = (0.2126 * Double(rgba[i]) + 0.7152 * Double(rgba[i+1]) + 0.0722 * Double(rgba[i+2])) * 255 / Double(rgba[i+3])
                n += 1; sum += y; squares += y*y
            }
            let count = Double(max(n, 1))
            mean = sum / count
            coverage = Double(n) / Double(rgba.count / 4)
            variance = max(0, squares / count - mean*mean)
        }
        func check(against source: Sample) throws {
            guard coverage > 0.01, deviation > 0.5 || source.deviation <= 2 else { throw Failure.blank }
        }
    }

    static func sample(_ image: CIImage, context: CIContext) throws -> Sample {
        let e = image.extent
        guard e.width > 0, e.height > 0, !e.isInfinite else { throw Failure.render }
        let scale = min(1, 64 / max(e.width, e.height))
        let w = max(1, Int((e.width * scale).rounded())), h = max(1, Int((e.height * scale).rounded()))
        let small = image.transformed(by: .init(translationX: -e.minX, y: -e.minY)).clampedToExtent()
            .transformed(by: .init(scaleX: CGFloat(w) / e.width, y: CGFloat(h) / e.height))
        var rgba = [UInt8](repeating: 0, count: w*h*4)
        try rgba.withUnsafeMutableBytes {
            try render(small, rect: CGRect(x: 0, y: 0, width: w, height: h), into: $0.baseAddress!, rowBytes: w*4,
                       format: .RGBA8, space: CGColorSpace(name: CGColorSpace.sRGB), context: context)
        }
        return Sample(rgba)
    }

    // Take the grid from the completed half-float bitmap. Downsampling a lazy 60 MP graph directly can require a whole-frame GPU tile.
    static func sampleBitmap(_ mem: UnsafeRawPointer, width: Int, height: Int, context: CIContext) throws -> Sample {
        let w = min(64, width), h = min(64, height)
        var data = Data(count: w*h*8)
        data.withUnsafeMutableBytes { grid in
            for y in 0..<h {
                let sy = (2*y+1)*height/(2*h)
                for x in 0..<w {
                    let sx = (2*x+1)*width/(2*w)
                    (grid.baseAddress!+(y*w+x)*8).copyMemory(from: mem+(sy*width+sx)*8, byteCount: 8)
                }
            }
        }
        let image = CIImage(bitmapData: data, bytesPerRow: w*8, size: CGSize(width:w,height:h), format:.RGBAh, colorSpace:nil)
        return try sample(image, context: context)
    }

    static func checkFile(_ url: URL, size: CGSize, context: CIContext) throws -> Sample {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(src) == .statusComplete,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              props[kCGImagePropertyPixelWidth] as? Int == Int(size.width),
              props[kCGImagePropertyPixelHeight] as? Int == Int(size.height),
              props[kCGImagePropertyHasAlpha] as? Bool != true,
              let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 64,
                  kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { throw Failure.invalidFile }
        return try sample(CIImage(cgImage: thumb), context: context)
    }
}
