#if FIELD_TEST_HOOKS
import CoreImage
import CoreText
import Foundation
import ImageIO

/// F3 scene-cover checks, run inside `--field-self-test`.
enum FieldSceneSelfTest {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let context = CIContext(options: [.cacheIntermediates: false])

    private static func require(_ ok: @autoclosure () -> Bool, _ reason: String) throws {
        guard ok() else { throw Failure(description: reason) }
    }

    // MARK: Shapes

    /// One shape of every kind, in normalized upright source coordinates.
    static func sampleShapes() -> [FieldShape] {
        let rotated = CGAffineTransform(rotationAngle: 0.35)
        let text = [CGPoint(x: -0.08, y: -0.015), CGPoint(x: 0.08, y: -0.015),
                    CGPoint(x: 0.08, y: 0.015), CGPoint(x: -0.08, y: 0.015)]
            .map { $0.applying(rotated).applying(.init(translationX: 0.72, y: 0.18)) }
        return [
            FieldShape(id: 0, role: .rectangle, kind: .polygon([CGPoint(x: 0.05, y: 0.05), CGPoint(x: 0.2, y: 0.05),
                                                                 CGPoint(x: 0.2, y: 0.17), CGPoint(x: 0.05, y: 0.17)])),
            FieldShape(id: 1, role: .ellipse, kind: .ellipse(CGAffineTransform(scaleX: 0.07, y: 0.05)
                .concatenating(.init(rotationAngle: 0.4)).concatenating(.init(translationX: 0.4, y: 0.75)))),
            FieldShape(id: 2, role: .polygon, kind: .polygon([CGPoint(x: 0.55, y: 0.55), CGPoint(x: 0.7, y: 0.6),
                                                               CGPoint(x: 0.66, y: 0.8), CGPoint(x: 0.58, y: 0.7)])),
            FieldShape(id: 3, role: .brush, kind: .stroke([CGPoint(x: 0.1, y: 0.4), CGPoint(x: 0.2, y: 0.45),
                                                            CGPoint(x: 0.3, y: 0.38)], width: 0.012)),
            FieldShape(id: 4, role: .text, kind: .polygon(text)),
            FieldShape(id: 5, role: .person, kind: .mask(syntheticMask(), transform: .identity)),
        ]
    }

    /// A ring-shaped mask, so that a mask with a hole is exercised.
    private static func syntheticMask() -> FieldMask {
        let w = 400, h = 300
        let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.setFillColor(gray: 1, alpha: 1)
        context.fillEllipse(in: CGRect(x: 250, y: 30, width: 110, height: 110))
        context.setFillColor(gray: 0, alpha: 1)
        context.fillEllipse(in: CGRect(x: 285, y: 65, width: 40, height: 40))
        return FieldMask(context.makeImage()!)
    }

    /// Output-pixel coverage (rows from the top) of the scene blocks.
    private static func coverage(_ photo: FieldPhoto, edits: FieldEdits, size: CGSize) throws -> [Bool] {
        guard let (blocks, rect) = FieldPhotoPipeline.shapeBlocks(photo, edits: edits) else {
            throw Failure(description: "no scene blocks")
        }
        let grid = FieldCoverMask.covered(blocks)
        let w = Int(size.width), h = Int(size.height)
        let blockSide = rect.width / CGFloat(blocks.width)
        // rect.maxY is the top edge in bottom-left coordinates; convert to rows from the top.
        let topOffset = size.height - rect.maxY
        var result = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            let row = Int((CGFloat(y) - topOffset) / blockSide)
            guard grid.indices.contains(row) else { continue }
            for x in 0..<w {
                let column = Int(CGFloat(x) / blockSide)
                if grid[row].indices.contains(column), grid[row][column] { result[y * w + x] = true }
            }
        }
        return result
    }

    private static func pixels(_ image: CIImage) -> [UInt8] {
        let rect = image.extent.integral
        let rowBytes = Int(rect.width) * 4
        var data = [UInt8](repeating: 0, count: rowBytes * Int(rect.height))
        data.withUnsafeMutableBytes {
            context.render(image, toBitmap: $0.baseAddress!, rowBytes: rowBytes, bounds: rect, format: .RGBA8, colorSpace: sRGB)
        }
        return data
    }

    private static func decode(_ data: Data) throws -> CIImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure(description: "decode failed") }
        return CIImage(cgImage: image)
    }

    /// Every shape kind with crop and straighten: covered pixels black, everything else untouched.
    static func checkShapes(_ photo: FieldPhoto, label: String) throws {
        var plain = FieldEdits()
        plain.neutral = false
        plain.crop = CGRect(x: 0.03, y: 0.05, width: 0.94, height: 0.9)
        plain.straighten = 4
        var covered = plain
        covered.shapes = sampleShapes()
        covered.nextShapeID = covered.shapes.count

        let before = try FieldPhotoPipeline.composite(photo, edits: plain, prediction: nil)
        let after = try FieldPhotoPipeline.composite(photo, edits: covered, prediction: nil)
        let size = after.extent.size
        let mask = try coverage(photo, edits: covered, size: size)
        let a = pixels(before), b = pixels(after)
        try require(a.count == b.count && a.count == mask.count * 4, "\(label): render sizes differ")
        var leaked = 0, changed = 0, coveredCount = 0
        for i in mask.indices {
            let p = i * 4
            if mask[i] {
                coveredCount += 1
                if b[p] != 0 || b[p + 1] != 0 || b[p + 2] != 0 || b[p + 3] != 255 { leaked += 1 }
            } else if a[p] != b[p] || a[p + 1] != b[p + 1] || a[p + 2] != b[p + 2] {
                changed += 1
            }
        }
        try require(coveredCount > 0, "\(label): nothing covered")
        try require(leaked == 0, "\(label): \(leaked) covered pixels not black before encoding")
        try require(changed == 0, "\(label): \(changed) pixels outside covers changed")
        // Every shape's own centre must be covered (the ring's hole stays open, its rim must be covered).
        for shape in covered.shapes {
            let probe: CGPoint
            switch shape.kind {
            case .polygon(let points): probe = CGPoint(x: points.map(\.x).reduce(0, +) / CGFloat(points.count),
                                                       y: points.map(\.y).reduce(0, +) / CGFloat(points.count))
            case .ellipse(let t): probe = CGPoint.zero.applying(t)
            case .stroke(let points, _): probe = points[1]
            case .mask: probe = CGPoint(x: (250 + 8) / 400.0, y: (30 + 55) / 300.0)
            }
            let view = probe.applying(try previewTransform(photo, edits: covered))
            let x = Int(view.x * size.width), y = Int(view.y * size.height)
            try require(x >= 0 && y >= 0 && x < Int(size.width) && y < Int(size.height) && mask[y * Int(size.width) + x],
                        "\(label): \(shape.role.rawValue) centre is not covered")
        }

        // Album and encrypted exports use the same encoder bytes; check them decoded.
        let jpegPlain = try pixels(decode(FieldPhotoPipeline.encode(photo, edits: plain, prediction: nil, format: .jpeg)))
        for format in [FieldExportFormat.jpeg, .heic] {
            let encrypted = try FieldPhotoPipeline.encryptedPhoto(photo, edits: covered, prediction: nil,
                                                                  format: format, date: .now)
            let decoded = try pixels(decode(encrypted.image))
            try require(decoded.count == b.count, "\(label) \(format): size differs")
            var bad = 0, outside = 0
            for i in mask.indices {
                let p = i * 4
                if mask[i] {
                    if decoded[p] != 0 || decoded[p + 1] != 0 || decoded[p + 2] != 0 { bad += 1 }
                } else if format == .jpeg, decoded[p] != jpegPlain[p] || decoded[p + 1] != jpegPlain[p + 1]
                            || decoded[p + 2] != jpegPlain[p + 2] {
                    outside += 1
                }
            }
            try require(bad == 0, "\(label) \(format): \(bad) covered pixels not black after encoding")
            try require(outside == 0, "\(label) \(format): \(outside) JPEG pixels outside covers changed")
        }

        // Preview: the fast cover update equals a fresh preview, and shapes are black there too.
        let preview = try FieldPhotoPipeline.preview(photo, edits: plain, prediction: nil)
        let fast = try FieldPhotoPipeline.updateCovers(preview, edits: covered)
        let fresh = try FieldPhotoPipeline.preview(photo, edits: covered, prediction: nil)
        try require(pixels(CIImage(cgImage: fast.image)) == pixels(CIImage(cgImage: fresh.image)),
                    "\(label): fast cover update differs from a fresh preview")

        // Moving a shape and moving it back is exact enough to land on the same blocks.
        let move = CGAffineTransform(translationX: 0.013, y: -0.021)
        var moved = covered
        moved.shapes = covered.shapes.map { $0.applying(move).applying(move.inverted()) }
        let movedMask = try coverage(photo, edits: moved, size: size)
        try require(movedMask == mask, "\(label): move and move back changed covers")
    }

    private static func previewTransform(_ photo: FieldPhoto, edits: FieldEdits) throws -> CGAffineTransform {
        try FieldPhotoPipeline.preview(photo, edits: edits, prediction: nil).sourceToView
    }

    // MARK: Timing

    /// 48 MP photo: redraw after adding a shape (fast cover path) and export with 20 mixed covers.
    static func benchmark(_ photo: FieldPhoto) throws -> String {
        var plain = FieldEdits()
        plain.neutral = false
        var twenty = plain
        let base = sampleShapes()
        for i in 0..<20 {
            let shift = CGAffineTransform(translationX: CGFloat(i % 5) * 0.012, y: CGFloat(i / 5) * 0.011)
            twenty.shapes.append(FieldShape(id: i, role: base[i % base.count].role, kind: base[i % base.count].applying(shift).kind))
        }
        twenty.nextShapeID = 20
        let preview = try FieldPhotoPipeline.preview(photo, edits: plain, prediction: nil)
        var redraws: [String] = []
        var blockTimes: [String] = []
        for _ in 0..<3 {
            var started = ContinuousClock.now
            _ = FieldPhotoPipeline.shapeBlocks(photo, edits: twenty, maxSide: FieldPhotoPipeline.previewSide)
            blockTimes.append(ms(started.duration(to: .now)))
            started = ContinuousClock.now
            _ = try FieldPhotoPipeline.updateCovers(preview, edits: twenty)
            redraws.append(ms(started.duration(to: .now)))
        }
        var a = ContinuousClock.now
        _ = try FieldPhotoPipeline.encode(photo, edits: plain, prediction: nil, format: .heic)
        let none = ms(a.duration(to: .now))
        a = ContinuousClock.now
        _ = try FieldPhotoPipeline.encode(photo, edits: twenty, prediction: nil, format: .heic)
        let covered = ms(a.duration(to: .now))
        var facesOnly: [String] = []
        for _ in 0..<3 {
            let started = ContinuousClock.now
            _ = try FieldPhotoPipeline.updateCovers(preview, edits: plain)
            facesOnly.append(ms(started.duration(to: .now)))
        }
        let backing = preview.image
        let info = "preview=\(backing.width)x\(backing.height) bpc=\(backing.bitsPerComponent) space=\(backing.colorSpace?.name.map { String($0) } ?? "?") faces_only_ms=\(facesOnly.joined(separator: ","))"
        return info + " redraw_20_shapes_ms=\(redraws.joined(separator: ",")) blocks_only_ms=\(blockTimes.joined(separator: ",")) heic_export_ms none=\(none) twenty=\(covered)"
    }

    // MARK: People

    /// People masks on a group photo; a tap on one face's centre covers that person and no other face centre.
    static func checkPeople(_ photo: FieldPhoto, label: String) throws -> String {
        let started = ContinuousClock.now
        let raster = try FieldPhotoPipeline.uprightRaster(photo, maxSide: FieldPhotoPipeline.previewSide)
        let found: FieldSceneDetection.Instances
        do {
            found = try FieldSceneDetection.instances(in: raster)
        } catch {
            return "\(label) unavailable"
        }
        let elapsed = ms(started.duration(to: .now))
        var isolated = 0, tapped = 0
        for face in photo.faces {
            let centre = CGPoint(x: face.box.midX, y: face.box.midY)
            guard let mask = FieldSceneDetection.mask(at: centre, in: found.people)
                    ?? found.everyone.flatMap({ FieldSceneDetection.component(at: centre, in: $0) }) else { continue }
            tapped += 1
            let others = photo.faces.filter { $0.id != face.id }.filter {
                FieldSceneDetection.mask(at: CGPoint(x: $0.box.midX, y: $0.box.midY), in: [mask]) != nil
            }
            if others.isEmpty { isolated += 1 }
        }
        return "\(label) people=\(found.people.count) objects=\(found.objects.count) everyone=\(found.everyone != nil ? 1 : 0) faces_tap_covered=\(tapped)/\(photo.faces.count) faces_with_own_mask=\(isolated)/\(photo.faces.count) ms=\(elapsed)"
    }

    // MARK: Text

    /// Draw a sign with the same text at three sizes into the photo and require each line to be proposed.
    static func checkText(_ base: CGImage) async throws -> String {
        let w = base.width, h = base.height
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.draw(base, in: CGRect(x: 0, y: 0, width: w, height: h))
        var expected: [CGRect] = []
        for (index, size) in [12.0, 24.0, 48.0].enumerated() {
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
            let attributed = NSAttributedString(string: "123 TEST STREET", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
            ])
            let line = CTLineCreateWithAttributedString(attributed)
            ctx.textPosition = .zero
            let bounds = CTLineGetImageBounds(line, ctx)
            let origin = CGPoint(x: 60 + CGFloat(index) * 40, y: CGFloat(h) * (0.15 + 0.28 * CGFloat(index)))
            let sign = CGRect(x: origin.x - 10, y: origin.y - 10 + bounds.minY,
                              width: bounds.width + 20, height: bounds.height + 20)
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(sign)
            ctx.textPosition = origin
            CTLineDraw(line, ctx)
            expected.append(CGRect(x: (origin.x + bounds.minX) / CGFloat(w), y: (origin.y + bounds.minY) / CGFloat(h),
                                   width: bounds.width / CGFloat(w), height: bounds.height / CGFloat(h)))
        }
        let image = ctx.makeImage()!
        var proposals: [[CGPoint]] = []
        let started = ContinuousClock.now
        try await FieldSceneDetection.text(in: image) { lines in proposals = FieldSceneDetection.merge(proposals, lines) }
        let elapsed = started.duration(to: .now)
        var found = 0
        for line in expected {
            let hit = proposals.contains { polygon in
                let box = FieldSceneDetection.bounds(polygon)
                let shared = box.intersection(line)
                return !shared.isNull && shared.width * shared.height >= 0.6 * line.width * line.height
            }
            if hit { found += 1 }
        }
        try require(found == expected.count, "text finder found \(found) of \(expected.count) sign lines")
        return "lines=\(found)/\(expected.count) proposals=\(proposals.count) ms=\(ms(elapsed))"
    }

    static func ms(_ d: Duration) -> String {
        let c = d.components
        return String(format: "%.0f", Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15)
    }
}
#endif
