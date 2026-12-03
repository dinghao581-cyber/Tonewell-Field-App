import CoreImage
import CoreImage.CIFilterBuiltins
import Vision

/// On-device finders that propose scene covers. Nothing is trained or downloaded; results stay in memory.
enum FieldSceneDetection {
    // MARK: Text

    /// Text lines as closed polygons in normalized source coordinates (bottom left), grown by a margin.
    /// Tiles are upscaled so that small text still reaches Vision at a readable size (as for faces).
    static func text(in raster: CGImage, onTile: ([[CGPoint]]) async throws -> Void) async throws {
        let width = CGFloat(raster.width), height = CGFloat(raster.height)
        let tileSide = min(1024, max(width, height))
        let upscale: CGFloat = max(1, min(2, 1400 / tileSide))
        let starts = { (length: CGFloat) -> [CGFloat] in
            let last = max(0, length - tileSide)
            let count = Int(ceil(last / (tileSide * 0.75)))
            return count == 0 ? [0] : (0...count).map { (CGFloat($0) * last / CGFloat(count)).rounded() }
        }
        let ys = starts(height), xs = starts(width)
        // Centre-out: the middle of a photo usually holds what matters.
        let centre = CGPoint(x: width / 2 - tileSide / 2, y: height / 2 - tileSide / 2)
        func distance(_ p: CGPoint) -> CGFloat { hypot(p.x - centre.x, p.y - centre.y) }
        var tiles: [CGPoint] = []
        for y in ys { for x in xs { tiles.append(CGPoint(x: x, y: y)) } }
        tiles.sort { distance($0) < distance($1) }
        for origin in tiles {
            try Task.checkCancellation()
            let tile = CGRect(x: origin.x, y: origin.y, width: min(tileSide, width), height: min(tileSide, height))
            guard let crop = raster.cropping(to: tile), let image = scaled(crop, by: upscale) else { continue }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .fast
            request.usesLanguageCorrection = false
            request.minimumTextHeight = 0
            Sim.cpu([request])
            let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
            do { try handler.perform([request]) } catch { continue }
            // CGImage crops from the top left; Vision reports from the bottom left.
            let region = CGRect(x: tile.minX / width, y: (height - tile.maxY) / height,
                                width: tile.width / width, height: tile.height / height)
            let toSource = CGAffineTransform(scaleX: region.width, y: region.height)
                .concatenating(.init(translationX: region.minX, y: region.minY))
            let lines = (request.results ?? []).map { line -> [CGPoint] in
                grow([line.bottomLeft, line.bottomRight, line.topRight, line.topLeft], by: 0.2)
                    .map { $0.applying(toSource) }
            }
            try await onTile(lines)
        }
    }

    /// Merge proposals that cover the same text (overlapping bounding boxes), keeping the larger one.
    static func merge(_ existing: [[CGPoint]], _ added: [[CGPoint]]) -> [[CGPoint]] {
        var result = existing
        for polygon in added {
            let box = bounds(polygon)
            if let index = result.firstIndex(where: { overlaps(bounds($0), box) }) {
                if area(box) > area(bounds(result[index])) { result[index] = polygon }
            } else {
                result.append(polygon)
            }
        }
        return result
    }

    static func bounds(_ polygon: [CGPoint]) -> CGRect {
        guard let first = polygon.first else { return .null }
        return polygon.dropFirst().reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    private static func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }

    private static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        let shared = a.intersection(b)
        guard !shared.isNull, area(shared) > 0 else { return false }
        return area(shared) / max(1e-12, min(area(a), area(b))) >= 0.5
    }

    /// Grow a quadrilateral around its centre: `fraction` of its height on every side.
    private static func grow(_ quad: [CGPoint], by fraction: CGFloat) -> [CGPoint] {
        let center = CGPoint(x: quad.map(\.x).reduce(0, +) / 4, y: quad.map(\.y).reduce(0, +) / 4)
        let heightVector = CGPoint(x: quad[3].x - quad[0].x, y: quad[3].y - quad[0].y)
        let widthVector = CGPoint(x: quad[1].x - quad[0].x, y: quad[1].y - quad[0].y)
        let h = hypot(heightVector.x, heightVector.y), w = hypot(widthVector.x, widthVector.y)
        guard h > 0, w > 0 else { return quad }
        let sx = (w + 2 * fraction * h) / w, sy = 1 + 2 * fraction
        return quad.map { p in
            let d = CGPoint(x: p.x - center.x, y: p.y - center.y)
            // Decompose along the line's own axes so rotated text grows evenly.
            let u = (d.x * widthVector.x + d.y * widthVector.y) / (w * w)
            let v = (d.x * heightVector.x + d.y * heightVector.y) / (h * h)
            return CGPoint(x: center.x + u * sx * widthVector.x + v * sy * heightVector.x,
                           y: center.y + u * sx * widthVector.y + v * sy * heightVector.y)
        }
    }

    private static func scaled(_ image: CGImage, by factor: CGFloat) -> CGImage? {
        guard factor > 1 else { return image }
        let w = Int((CGFloat(image.width) * factor).rounded()), h = Int((CGFloat(image.height) * factor).rounded())
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage()
    }

    // MARK: People and objects

    struct Instances: @unchecked Sendable {
        /// One mask per person, then one per other foreground object, upright source orientation.
        let people: [FieldMask]
        let objects: [FieldMask]
        /// Everyone in one mask. Person instances stop at four people; this covers crowds.
        let everyone: FieldMask?
    }

    /// Person instances first; other foreground subjects (objects, animals) as a fallback for taps.
    static func instances(in raster: CGImage) throws -> Instances {
        let handler = VNImageRequestHandler(cgImage: raster, orientation: .up)
        let people = VNGeneratePersonInstanceMaskRequest()
        let objects = VNGenerateForegroundInstanceMaskRequest()
        let segmentation = VNGeneratePersonSegmentationRequest()
        segmentation.qualityLevel = .accurate
        segmentation.outputPixelFormat = kCVPixelFormatType_OneComponent8
        Sim.cpu([people, objects, segmentation])
        var everyone: FieldMask?
        do {
            try handler.perform([segmentation])
            if let buffer = segmentation.results?.first?.pixelBuffer {
                everyone = mask(buffer, size: CGSize(width: raster.width, height: raster.height))
            }
        } catch {
            #if FIELD_TEST_HOOKS
            print("FIELD_SCENE_ERROR segmentation \(error)")
            #endif
        }
        var personMasks: [FieldMask] = []
        var objectMasks: [FieldMask] = []
        var failures = 0
        do {
            try handler.perform([people])
            if let result = people.results?.first {
                for index in result.allInstances {
                    let buffer = try result.generateScaledMaskForImage(forInstances: [index], from: handler)
                    if let mask = mask(buffer, size: CGSize(width: raster.width, height: raster.height)) {
                        personMasks.append(mask)
                    }
                }
            }
        } catch {
            failures += 1
            #if FIELD_TEST_HOOKS
            print("FIELD_SCENE_ERROR people \(error)")
            #endif
        }
        do {
            try handler.perform([objects])
            if let result = objects.results?.first {
                for index in result.allInstances {
                    let buffer = try result.generateScaledMaskForImage(forInstances: [index], from: handler)
                    if let mask = mask(buffer, size: CGSize(width: raster.width, height: raster.height)) {
                        objectMasks.append(mask)
                    }
                }
            }
        } catch {
            failures += 1
            #if FIELD_TEST_HOOKS
            print("FIELD_SCENE_ERROR objects \(error)")
            #endif
        }
        if failures == 2, everyone == nil { throw FieldPhotoPipeline.Failure.render }
        return Instances(people: personMasks, objects: objectMasks, everyone: everyone)
    }

    /// The normalized (bottom-left) bounding box of a mask's covered pixels.
    static func coveredBounds(_ mask: FieldMask) -> CGRect {
        let image = mask.image
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data), image.bitsPerPixel == 8 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        var minX = image.width, minY = image.height, maxX = -1, maxY = -1
        for y in 0..<image.height {
            let row = bytes + y * image.bytesPerRow
            for x in 0..<image.width where row[x] > 127 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX else { return .zero }
        let w = CGFloat(image.width), h = CGFloat(image.height)
        return CGRect(x: CGFloat(minX) / w, y: 1 - CGFloat(maxY + 1) / h,
                      width: CGFloat(maxX - minX + 1) / w, height: CGFloat(maxY - minY + 1) / h)
    }

    /// The first mask covering a normalized source point (bottom left).
    static func mask(at point: CGPoint, in masks: [FieldMask]) -> FieldMask? {
        masks.first { value($0.image, at: point) > 127 }
    }

    /// The connected region of `mask` that contains a normalized source point (bottom left), or nil.
    static func component(at point: CGPoint, in mask: FieldMask) -> FieldMask? {
        let image = mask.image
        let w = image.width, h = image.height
        let x0 = Int(point.x * CGFloat(w)), y0 = Int((1 - point.y) * CGFloat(h))
        guard (0..<w).contains(x0), (0..<h).contains(y0), image.bitsPerPixel == 8,
              let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return nil }
        let row = image.bytesPerRow
        guard bytes[y0 * row + x0] > 127 else { return nil }
        var out = [UInt8](repeating: 0, count: w * h)
        var stack = [y0 * w + x0]
        out[y0 * w + x0] = 255
        while let i = stack.popLast() {
            let x = i % w, y = i / w
            for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
            where nx >= 0 && ny >= 0 && nx < w && ny < h {
                let j = ny * w + nx
                if out[j] == 0, bytes[ny * row + nx] > 127 { out[j] = 255; stack.append(j) }
            }
        }
        let gray = CGColorSpaceCreateDeviceGray()
        guard let provider = CGDataProvider(data: Data(out) as CFData),
              let result = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w, space: gray,
                                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                                   decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        return FieldMask(result)
    }

    /// Everything except the given masks.
    static func inverse(of masks: [FieldMask], size: CGSize) -> FieldMask? {
        let w = Int(size.width), h = Int(size.height)
        let gray = CGColorSpaceCreateDeviceGray()
        guard w > 0, h > 0, let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                                    space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.setFillColor(gray: 0, alpha: 1)
        for mask in masks {
            context.saveGState()
            context.clip(to: CGRect(x: 0, y: 0, width: w, height: h), mask: mask.image)
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
            context.restoreGState()
        }
        return context.makeImage().map(FieldMask.init)
    }

    private static func value(_ image: CGImage, at point: CGPoint) -> UInt8 {
        let x = Int(point.x * CGFloat(image.width)), y = Int((1 - point.y) * CGFloat(image.height))
        guard (0..<image.width).contains(x), (0..<image.height).contains(y),
              let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
        return bytes[y * image.bytesPerRow + x * (image.bitsPerPixel / 8)]
    }

    /// Soft Vision mask → hard 8-bit gray mask, grown outwards by about 0.6 % of the longer side.
    private static func mask(_ buffer: CVPixelBuffer, size: CGSize) -> FieldMask? {
        let image = CIImage(cvPixelBuffer: buffer)
        let sx = size.width / image.extent.width, sy = size.height / image.extent.height
        let grow = CIFilter.morphologyMaximum()
        grow.inputImage = image.transformed(by: .init(scaleX: sx, y: sy)).clampedToExtent()
        grow.radius = Float(max(2, 0.006 * max(size.width, size.height)))
        guard let grown = grow.outputImage?.cropped(to: CGRect(origin: .zero, size: size)) else { return nil }
        let w = Int(size.width), h = Int(size.height)
        var bytes = [UInt8](repeating: 0, count: w * h)
        let gray = CGColorSpaceCreateDeviceGray()
        bytes.withUnsafeMutableBytes {
            Engine.shared.context.render(grown, toBitmap: $0.baseAddress!, rowBytes: w, bounds: CGRect(origin: .zero, size: size),
                                         format: .L8, colorSpace: gray)
        }
        for i in bytes.indices { bytes[i] = bytes[i] > 25 ? 255 : 0 }
        guard bytes.contains(255), let provider = CGDataProvider(data: Data(bytes) as CFData),
              let result = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w, space: gray,
                                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                                   decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        return FieldMask(result)
    }
}
