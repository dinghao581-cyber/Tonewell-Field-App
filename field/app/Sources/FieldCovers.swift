import CoreGraphics
import CoreImage
import Foundation

/// A grayscale mask that covers the whole upright source (white = cover). Shared by reference; never written to disk.
final class FieldMask: @unchecked Sendable, Equatable {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
    static func == (a: FieldMask, b: FieldMask) -> Bool { a === b }
}

/// A scene cover drawn by the user. All geometry is in normalized upright source coordinates,
/// origin at the bottom left (the same space as `FieldFace.box`), so covers follow crop,
/// straighten and zoom exactly and are independent of the interface layout direction.
struct FieldShape: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        /// Closed polygon (rectangles, text lines, polygons, hand-added face boxes).
        case polygon([CGPoint])
        /// The unit circle mapped by this transform.
        case ellipse(CGAffineTransform)
        /// Brush stroke; `width` is a fraction of the source's longer side.
        case stroke([CGPoint], width: CGFloat)
        /// Mask drawn into the unit square mapped by `transform` (identity = whole source).
        case mask(FieldMask, transform: CGAffineTransform)
    }

    enum Role: String, Sendable { case face, rectangle, ellipse, polygon, brush, text, person, background }

    let id: Int
    var role: Role
    var kind: Kind

    func applying(_ t: CGAffineTransform) -> FieldShape {
        var copy = self
        switch kind {
        case .polygon(let points): copy.kind = .polygon(points.map { $0.applying(t) })
        case .ellipse(let e): copy.kind = .ellipse(e.concatenating(t))
        case .stroke(let points, let width):
            // Keep the brush width on uniform scales; use the mean scale otherwise.
            let s = sqrt(abs(t.a * t.d - t.b * t.c))
            copy.kind = .stroke(points.map { $0.applying(t) }, width: width * s)
        case .mask(let m, let e): copy.kind = .mask(m, transform: e.concatenating(t))
        }
        return copy
    }

    /// The path in source pixels (bottom-left origin) for a source of `size`.
    func path(sourceSize size: CGSize) -> CGPath? {
        let toPixels = CGAffineTransform(scaleX: size.width, y: size.height)
        switch kind {
        case .polygon(let points):
            guard points.count >= 3 else { return nil }
            let path = CGMutablePath()
            path.addLines(between: points.map { $0.applying(toPixels) })
            path.closeSubpath()
            return path
        case .ellipse(let e):
            var t = e.concatenating(toPixels)
            return CGPath(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2), transform: &t)
        case .stroke(let points, let width):
            guard let first = points.first else { return nil }
            let line = CGMutablePath()
            line.move(to: first.applying(toPixels))
            if points.count == 1 {
                line.addLine(to: first.applying(toPixels))
            } else {
                line.addLines(between: points.map { $0.applying(toPixels) })
            }
            let w = max(1, width * max(size.width, size.height))
            return line.copy(strokingWithWidth: w, lineCap: .round, lineJoin: .round, miterLimit: 4)
        case .mask:
            return nil
        }
    }

    /// Bounding box in normalized source coordinates (for selection and hit tests).
    func bounds(sourceSize size: CGSize) -> CGRect {
        switch kind {
        case .mask(_, let t): return CGRect(x: 0, y: 0, width: 1, height: 1).applying(t)
        default:
            guard let path = path(sourceSize: size) else { return .null }
            return path.boundingBoxOfPath.applying(.init(scaleX: 1 / size.width, y: 1 / size.height))
        }
    }
}

/// Covers are burnt in on the 8×8 JPEG block grid of the full-resolution output, anchored at the top-left pixel,
/// so no encoder block ever mixes cover and photo pixels. A block touched by any shape becomes fully opaque.
enum FieldCoverMask {
    static let block = 8

    struct Layout: Sendable {
        /// Source pixels (bottom left) → full-resolution crop pixels (bottom left).
        let projection: CGAffineTransform
        let sourceSize: CGSize
        let cropSize: CGSize
    }

    /// One byte per block (0 or 255) as a grayscale image, rows from the top of the output.
    /// Returns nil when there is nothing to draw.
    static func blocks(_ shapes: [FieldShape], layout: Layout) -> CGImage? {
        guard !shapes.isEmpty, layout.cropSize.width >= 1, layout.cropSize.height >= 1 else { return nil }
        let bw = Int(ceil(layout.cropSize.width / CGFloat(block)))
        let bh = Int(ceil(layout.cropSize.height / CGFloat(block)))
        let gray = CGColorSpaceCreateDeviceGray()
        guard
              let context = CGContext(data: nil, width: bw, height: bh, bitsPerComponent: 8, bytesPerRow: bw,
                                      space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        // Crop pixel (x, y) → block context, anchored at the top row of the output.
        let offset = CGFloat(bh * block) - layout.cropSize.height
        let toBlocks = CGAffineTransform(translationX: 0, y: offset)
            .concatenating(.init(scaleX: 1 / CGFloat(block), y: 1 / CGFloat(block)))
        let sourceToBlocks = layout.projection.concatenating(toBlocks)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: bw, height: bh))
        context.setShouldAntialias(true)
        context.setAllowsAntialiasing(true)
        context.interpolationQuality = .high
        context.setFillColor(gray: 1, alpha: 1)
        var masks: [[UInt8]] = []
        for shape in shapes {
            if case .mask(let mask, let t) = shape.kind {
                let unitToBlocks = t.concatenating(.init(scaleX: layout.sourceSize.width, y: layout.sourceSize.height))
                    .concatenating(sourceToBlocks)
                masks.append(maskBlocks(mask, unitToBlocks: unitToBlocks, width: bw, height: bh))
            } else if let path = shape.path(sourceSize: layout.sourceSize) {
                var t = sourceToBlocks
                if let mapped = path.copy(using: &t) {
                    context.addPath(mapped)
                    context.fillPath()
                }
            }
        }
        guard let data = context.data else { return nil }
        // Any partial coverage claims the whole block: covers only ever grow outwards.
        let bytes = data.bindMemory(to: UInt8.self, capacity: bw * bh)
        for mask in masks {
            mask.withUnsafeBufferPointer { m in
                for i in 0..<(bw * bh) { bytes[i] |= m[i] }
            }
        }
        var any = false
        for i in 0..<(bw * bh) where bytes[i] != 0 {
            bytes[i] = 255
            any = true
        }
        return any ? context.makeImage() : nil
    }

    /// Masks are the costly part of a redraw, so each one's block coverage is kept for the editing session.
    /// The entry holds the mask itself, so its identity cannot be reused by another mask while cached.
    private final class MaskEntry {
        let mask: FieldMask
        let bytes: [UInt8]
        init(_ mask: FieldMask, _ bytes: [UInt8]) { self.mask = mask; self.bytes = bytes }
    }
    nonisolated(unsafe) private static let maskCache: NSCache<NSString, MaskEntry> = {
        let cache = NSCache<NSString, MaskEntry>()
        cache.countLimit = 32
        return cache
    }()

    private static func maskBlocks(_ mask: FieldMask, unitToBlocks t: CGAffineTransform, width: Int, height: Int) -> [UInt8] {
        let key = "\(ObjectIdentifier(mask).hashValue)|\(t.a)|\(t.b)|\(t.c)|\(t.d)|\(t.tx)|\(t.ty)|\(width)x\(height)" as NSString
        if let entry = maskCache.object(forKey: key), entry.mask === mask { return entry.bytes }
        var bytes = [UInt8](repeating: 0, count: width * height)
        bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.setAllowsAntialiasing(true)
            context.setShouldAntialias(true)
            context.interpolationQuality = .high
            context.concatenate(t)
            context.clip(to: CGRect(x: 0, y: 0, width: 1, height: 1), mask: mask.image)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        maskCache.setObject(MaskEntry(mask, bytes), forKey: key)
        return bytes
    }

    /// Where the block image lies in output pixels (bottom left) after `scale` (crop pixels → output pixels).
    static func rect(for blocks: CGImage, layout: Layout, scale: CGAffineTransform) -> CGRect {
        let height = CGFloat(blocks.height * block)
        return CGRect(x: 0, y: layout.cropSize.height - height,
                      width: CGFloat(blocks.width * block), height: height).applying(scale)
    }

    /// Mask image in output pixels: exactly 0 or 1, nearest-neighbour scaled.
    static func ciMask(_ blocks: CGImage, layout: Layout, scale: CGAffineTransform, bounds: CGRect) -> CIImage {
        let target = rect(for: blocks, layout: layout, scale: scale)
        return CIImage(cgImage: blocks).samplingNearest()
            .transformed(by: .init(scaleX: target.width / CGFloat(blocks.width),
                                   y: target.height / CGFloat(blocks.height)))
            .transformed(by: .init(translationX: target.minX, y: target.minY))
            .cropped(to: bounds)
    }

    /// Block coverage as a Boolean grid, for tests (row 0 = top of the output).
    static func covered(_ blocks: CGImage) -> [[Bool]] {
        guard let data = blocks.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return [] }
        return (0..<blocks.height).map { row in
            (0..<blocks.width).map { bytes[row * blocks.bytesPerRow + $0] != 0 }
        }
    }
}
