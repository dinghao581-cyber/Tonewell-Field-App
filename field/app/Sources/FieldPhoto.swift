import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct FieldFace: Equatable, Identifiable, Sendable {
    let id: Int
    /// Vision coordinates in the upright source: origin at bottom left.
    let box: CGRect
}

struct FieldEdits: Equatable, Sendable {
    var neutral = true
    var exposure = 0.0
    var warmth = 0.0
    var tint = 0.0
    /// Upright, straightened photo coordinates, normalized from bottom left.
    var crop = FaceGeometry.frame
    var straighten = 0.0
    var uncovered: Set<Int> = []
    /// Scene covers and hand-added face covers, drawn on top of the detected faces.
    var shapes: [FieldShape] = []
    var nextShapeID = 0

    /// Everything that changes only the covers, not the rendered photo underneath.
    var coverState: FieldCoverState {
        get { FieldCoverState(uncovered: uncovered, shapes: shapes, nextShapeID: nextShapeID) }
        set { uncovered = newValue.uncovered; shapes = newValue.shapes; nextShapeID = newValue.nextShapeID }
    }
}

struct FieldCoverState: Equatable, Sendable {
    var uncovered: Set<Int>
    var shapes: [FieldShape]
    var nextShapeID: Int
}

struct FieldFaceRegion: Identifiable, Sendable {
    let id: Int
    /// Normalized preview coordinates, origin at top left.
    let box: CGRect
}

struct FieldPreview: Sendable {
    let image: CGImage
    let faceRegions: [FieldFaceRegion]
    fileprivate let backing: CGImage
    fileprivate let pixelRegions: [FieldPixelFace]
    fileprivate let layout: FieldCoverMask.Layout
    fileprivate let scale: CGAffineTransform

    /// Normalized upright source (bottom left) → normalized preview (top left), for drawing and hit tests.
    var sourceToView: CGAffineTransform {
        CGAffineTransform(scaleX: layout.sourceSize.width, y: layout.sourceSize.height)
            .concatenating(layout.projection)
            .concatenating(.init(scaleX: 1 / layout.cropSize.width, y: -1 / layout.cropSize.height))
            .concatenating(.init(translationX: 0, y: 1))
    }

    var sourceSize: CGSize { layout.sourceSize }
}

fileprivate struct FieldPixelFace: Sendable {
    let id: Int
    let box: CGRect
}

fileprivate enum FieldPhotoSource {
    case compressed(Data)
    case decoded(CIImage)

    func image() throws -> CIImage {
        switch self {
        case .compressed(let data): return try Engine.shared.decode(data, maxSide: nil)
        case .decoded(let image): return image
        }
    }
}

fileprivate enum FieldPreviewSource {
    case raster(CGImage)
    case graph(CIImage)

    var image: CIImage {
        switch self {
        case .raster(let bitmap): return CIImage(cgImage: bitmap)
        case .graph(let image): return image
        }
    }
}

struct FieldPhoto: @unchecked Sendable {
    // CIImage graphs and their data sources are immutable and live only in this editing session.
    fileprivate let source: FieldPhotoSource
    fileprivate let previewSource: FieldPreviewSource
    let colorSpace: CGColorSpace
    let faces: [FieldFace]
    let detectionFailed: Bool
    let detectionComplete: Bool
    let size: CGSize
}

enum FieldPhotoPipeline {
    struct PreparedImport: @unchecked Sendable {
        fileprivate let source: FieldPhotoSource
        fileprivate let raster: CGImage
        fileprivate let colorSpace: CGColorSpace
        fileprivate let size: CGSize
    }

    enum Failure: Error {
        case unreadable, render, encode, validation, permission, save, detectionInProgress
    }

    static let previewSide: CGFloat = 1600

    static func load(_ url: URL) throws -> FieldPhoto {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // Copy into memory while access is active. No lazy reads through the provider URL.
        guard let data = try? Data(contentsOf: url) else { throw Failure.unreadable }
        return try load(data, typeHint: UTType(filenameExtension: url.pathExtension))
    }

    static func load(_ data: Data, typeHint: UTType? = nil) throws -> FieldPhoto {
        detectFirst(try prepareImport(data, typeHint: typeHint))
    }

    static func prepareImport(_ data: Data, typeHint: UTType?) throws -> PreparedImport {
        #if FIELD_TEST_HOOKS
        var timing = BenchmarkTiming()
        defer { timing.emit("prepare_import") }
        #endif
        let source: FieldPhotoSource
        let size: CGSize
        let inputSpace: CGColorSpace?
        let detectionImage: CGImage
        if let (raster, uprightSize) = standardPreview(data) {
            source = .compressed(data)
            size = uprightSize
            inputSpace = raster.colorSpace
            detectionImage = raster
        } else {
            let engine = Engine.shared
            guard let image = try? engine.decode(data, maxSide: nil, typeHint: typeHint),
                  FaceGeometry.side(in: image.extent) != nil else { throw Failure.unreadable }
            source = .decoded(image)
            size = image.extent.size
            inputSpace = image.colorSpace
            // RAW uses the full decoded extent as its coordinate basis, including odd edge pixels.
            let scaled = resize(image, to: scaledSize(size, maxSide: previewSide))
            guard let raster = engine.context.createCGImage(scaled, from: scaled.extent,
                                                            format: .RGBA8, colorSpace: engine.srgb)
            else { throw Failure.render }
            detectionImage = raster
        }
        #if FIELD_TEST_HOOKS
        timing.mark("decode_ms")
        #endif
        let deviceRGB = CGColorSpaceCreateDeviceRGB()
        let colorSpace = [inputSpace, detectionImage.colorSpace].compactMap { $0 }.first {
            $0.model == .rgb && $0 != deviceRGB
        } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        #if FIELD_TEST_HOOKS
        timing.mark("profile_ms")
        #endif
        return PreparedImport(source: source, raster: detectionImage, colorSpace: colorSpace, size: size)
    }

    static func detectFirst(_ prepared: PreparedImport) -> FieldPhoto {
        #if FIELD_TEST_HOOKS
        var timing = BenchmarkTiming()
        defer { timing.emit("detect_first") }
        #endif
        let small = FieldPreviewSource.raster(prepared.raster)
        do {
            let observations = try VisionLandmarks.boxes(in: prepared.raster)
            #if FIELD_TEST_HOOKS
            timing.mark("vision_ms")
            #endif
            let (boxes, invalid) = FieldFaceDetection.project(observations, from: FaceGeometry.frame)
            var union = FieldFaceDetection.FaceUnion()
            union.add(boxes)
            #if FIELD_TEST_HOOKS
            timing.mark("boxes_ms")
            #endif
            return FieldPhoto(source: prepared.source, previewSource: small, colorSpace: prepared.colorSpace,
                              faces: union.faces, detectionFailed: invalid, detectionComplete: false,
                              size: prepared.size)
        } catch {
            #if FIELD_TEST_HOOKS
            timing.mark("vision_failed_ms")
            #endif
            return FieldPhoto(source: prepared.source, previewSource: small, colorSpace: prepared.colorSpace,
                              faces: [], detectionFailed: true, detectionComplete: false, size: prepared.size)
        }
    }

    static func finishDetection(
        _ photo: FieldPhoto, onProgress: (@Sendable (FieldPhoto) async throws -> Void)? = nil
    ) async throws -> FieldPhoto {
        #if FIELD_TEST_HOOKS
        var timing = BenchmarkTiming()
        defer { timing.emit("detection") }
        #endif
        var union = FieldFaceDetection.FaceUnion(photo.faces)
        var failed = photo.detectionFailed
        func result(complete: Bool) -> FieldPhoto {
            FieldPhoto(source: photo.source, previewSource: photo.previewSource, colorSpace: photo.colorSpace,
                       faces: union.faces, detectionFailed: failed, detectionComplete: complete, size: photo.size)
        }
        do {
            try Task.checkCancellation()
            let raster: CGImage
            let cap = FieldFaceDetection.scanSide
            if case .compressed(let data) = photo.source, max(photo.size.width, photo.size.height) > cap,
               let (sample, _) = standardPreview(data, maxSide: cap) {
                // Decode a fresh, oriented sample from the primary pixels. The large scan
                // can then proceed without occupying the preview's Core Image context.
                raster = try FieldFaceDetection.rasterize(sample)
            } else {
                raster = try FieldFaceDetection.rasterize(photo.source.image())
            }
            #if FIELD_TEST_HOOKS
            timing.mark("raster_ms")
            #endif
            try await FieldFaceDetection.scan(raster) { boxes, tileFailed in
                let previousFaces = union.faces
                let previousFailure = failed
                union.add(boxes)
                failed = failed || tileFailed
                if let onProgress, previousFaces != union.faces || previousFailure != failed {
                    try await onProgress(result(complete: false))
                }
            }
            #if FIELD_TEST_HOOKS
            timing.mark("scan_ms")
            #endif
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A failed render or Vision scan must not clear previously found faces.
            failed = true
        }
        return result(complete: true)
    }

    private static func standardPreview(_ data: Data, maxSide: CGFloat = previewSide) -> (CGImage, CGSize)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source) as String?,
              [UTType.jpeg, .heic, .heif, .png].contains(where: { $0.identifier == identifier }) else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0,
              let raster = CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxSide),
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary) else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let turned = (5...8).contains(orientation)
        let size = CGSize(width: turned ? height : width, height: turned ? width : height)
        let expected = scaledSize(size, maxSide: maxSide)
        // Keep an upright canonical pixel grid. Defer the full decode only if
        // the independently oriented thumbnail agrees with the metadata.
        guard abs(expected.width - CGFloat(raster.width)) <= 1,
              abs(expected.height - CGFloat(raster.height)) <= 1 else { return nil }
        return (raster, size)
    }

    static func predict(_ prepared: PreparedImport) -> Grade? {
        FieldTone.predict(CIImage(cgImage: prepared.raster))
    }

    static func preview(_ photo: FieldPhoto, edits: FieldEdits, prediction: Grade?) throws -> FieldPreview {
        #if FIELD_TEST_HOOKS
        var timing = BenchmarkTiming()
        defer { timing.emit("preview") }
        #endif
        let geometry = Geometry(photo: photo, edits: edits, maxSide: previewSide)
        #if FIELD_TEST_HOOKS
        timing.mark("geometry_ms")
        #endif
        let raster: CGImage
        if case .raster(let original) = photo.previewSource, edits.crop == FaceGeometry.frame, edits.straighten == 0,
           edits.exposure == 0, edits.warmth == 0, edits.tint == 0, (!edits.neutral || prediction == nil),
           original.width == Int(geometry.bounds.width), original.height == Int(geometry.bounds.height),
           original.colorSpace == photo.colorSpace,
           [.none, .noneSkipFirst, .noneSkipLast].contains(original.alphaInfo) {
            raster = original
        } else {
            let image = renderBase(photo.previewSource.image, edits: edits, prediction: prediction, geometry: geometry)
            guard let rendered = Engine.shared.context.createCGImage(image, from: geometry.bounds, format: .RGBA8,
                                                                    colorSpace: photo.colorSpace)
            else { throw Failure.render }
            raster = rendered
        }
        #if FIELD_TEST_HOOKS
        timing.mark("raster_ms")
        #endif
        // Keep a plain bitmap as the backing, so every later cover change is a memory copy, not a re-render.
        let backing = try materialize(raster)
        let covered = try applyCovers(to: backing, boxes: geometry.coverBoxes,
                                      shapes: geometry.shapeBlocks(edits.shapes))
        #if FIELD_TEST_HOOKS
        timing.mark("covers_ms")
        #endif
        return FieldPreview(image: covered, faceRegions: geometry.faceRegions,
                            backing: backing, pixelRegions: geometry.pixelRegions,
                            layout: geometry.layout, scale: geometry.scale)
    }

    static func updateCovers(_ preview: FieldPreview, edits: FieldEdits, photo: FieldPhoto? = nil) throws -> FieldPreview {
        let geometry = photo.map { Geometry(photo: $0, edits: edits, maxSide: previewSide) }
        let regions = geometry?.pixelRegions ?? preview.pixelRegions
        let boxes = regions.filter { !edits.uncovered.contains($0.id) }.map(\.box)
        let layout = geometry?.layout ?? preview.layout
        let scale = geometry?.scale ?? preview.scale
        let blocks = FieldCoverMask.blocks(edits.shapes, layout: layout).map {
            ($0, FieldCoverMask.rect(for: $0, layout: layout, scale: scale))
        }
        let covered = try applyCovers(to: preview.backing, boxes: boxes, shapes: blocks)
        return FieldPreview(image: covered, faceRegions: geometry?.faceRegions ?? preview.faceRegions,
                            backing: preview.backing, pixelRegions: regions, layout: layout, scale: scale)
    }

    /// An 8-bit RGBA bitmap in the image's own colour space, with its pixels in memory.
    private static func materialize(_ image: CGImage) throws -> CGImage {
        guard let colorSpace = image.colorSpace,
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: image.width * 4, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure.render }
        // Opaque black first, then a normal draw: a "copy" draw would carry the unused alpha byte of
        // ImageIO thumbnails (alpha 0) into the bitmap and turn the whole picture black.
        let all = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(colorSpace: colorSpace, components: [0, 0, 0, 1]) ?? CGColor(gray: 0, alpha: 1))
        context.fill(all)
        context.interpolationQuality = .none
        context.draw(image, in: all)
        guard let bitmap = context.makeImage() else { throw Failure.render }
        return bitmap
    }

    private static func applyCovers(to image: CGImage, boxes: [CGRect],
                                    shapes: (CGImage, CGRect)? = nil) throws -> CGImage {
        guard !boxes.isEmpty || shapes != nil else { return image }
        guard let colorSpace = image.colorSpace else { throw Failure.render }
        let raster: CGContext
        if image.bitsPerComponent == 8, image.bitsPerPixel == 32, image.bytesPerRow == image.width * 4,
           image.alphaInfo == .premultipliedLast, image.bitmapInfo.intersection(.byteOrderMask).rawValue == 0,
           let source = image.dataProvider?.data, CFDataGetLength(source) == image.width * 4 * image.height,
           let context = CGContext(data: nil, width: image.width, height: image.height,
                                   bitsPerComponent: 8, bytesPerRow: image.width * 4, space: colorSpace,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
           let target = context.data, context.bytesPerRow == image.width * 4 {
            // A materialized backing: copy its bytes instead of drawing it again.
            memcpy(target, CFDataGetBytePtr(source), CFDataGetLength(source))
            raster = context
            return try paint(boxes, shapes, on: raster, size: CGSize(width: image.width, height: image.height))
        }
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure.render }
        raster = context
        let all = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        raster.setFillColor(CGColor(colorSpace: colorSpace, components: [0, 0, 0, 1]) ?? CGColor(gray: 0, alpha: 1))
        raster.fill(all)
        raster.interpolationQuality = .none
        raster.setShouldAntialias(false)
        raster.draw(image, in: all)
        return try paint(boxes, shapes, on: raster, size: CGSize(width: image.width, height: image.height))
    }

    private static func paint(_ boxes: [CGRect], _ shapes: (CGImage, CGRect)?, on raster: CGContext,
                              size: CGSize) throws -> CGImage {
        guard let colorSpace = raster.colorSpace else { throw Failure.render }
        raster.setBlendMode(.copy)
        raster.interpolationQuality = .none
        raster.setShouldAntialias(false)
        raster.setFillColor(CGColor(colorSpace: colorSpace, components: [0, 0, 0, 1])!)
        raster.fill(boxes)
        if let (blocks, rect) = shapes {
            raster.saveGState()
            raster.clip(to: rect, mask: blocks)
            raster.fill(CGRect(origin: .zero, size: size))
            raster.restoreGState()
        }
        guard let covered = raster.makeImage() else { throw Failure.render }
        return covered
    }

    static func composite(_ photo: FieldPhoto, edits: FieldEdits, prediction: Grade?, maxSide: CGFloat? = nil) throws -> CIImage {
        let geometry = Geometry(photo: photo, edits: edits, maxSide: maxSide)
        let source = try maxSide != nil ? photo.previewSource.image : photo.source.image()
        guard maxSide != nil || source.extent.size == photo.size else { throw Failure.render }
        let base = renderBase(source, edits: edits, prediction: prediction, geometry: geometry)
        // Place blocks after all resampling and tone changes, just as the preview does.
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))
        let faces = geometry.coverBoxes.reduce(base) { image, box in black.cropped(to: box).composited(over: image) }
        guard let blocks = FieldCoverMask.blocks(edits.shapes, layout: geometry.layout) else { return faces }
        let mask = FieldCoverMask.ciMask(blocks, layout: geometry.layout, scale: geometry.scale, bounds: geometry.bounds)
        return black.cropped(to: geometry.bounds)
            .applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: faces, kCIInputMaskImageKey: mask])
            .cropped(to: geometry.bounds)
    }

    /// The upright, uncropped photo for scene finders, at most `maxSide` on its longer side. Memory only.
    static func uprightRaster(_ photo: FieldPhoto, maxSide: CGFloat) throws -> CGImage {
        let source = maxSide <= previewSide ? photo.previewSource.image : try photo.source.image()
        let size = scaledSize(photo.size, maxSide: maxSide)
        let image = resize(source, to: size)
        guard let raster = Engine.shared.context.createCGImage(image, from: CGRect(origin: .zero, size: size),
                                                               format: .RGBA8, colorSpace: Engine.shared.srgb)
        else { throw Failure.render }
        return raster
    }

    /// Output pixels (bottom left) covered by scene shapes, for tests.
    static func shapeBlocks(_ photo: FieldPhoto, edits: FieldEdits, maxSide: CGFloat? = nil) -> (CGImage, CGRect)? {
        Geometry(photo: photo, edits: edits, maxSide: maxSide).shapeBlocks(edits.shapes)
    }

    static func covers(_ photo: FieldPhoto, edits: FieldEdits, maxSide: CGFloat? = nil) -> [CGRect] {
        Geometry(photo: photo, edits: edits, maxSide: maxSide).coverBoxes
    }

    private static func renderBase(_ source: CIImage, edits: FieldEdits, prediction: Grade?, geometry: Geometry) -> CIImage {
        let corrected = FieldTone.apply(source, prediction: edits.neutral ? prediction : nil,
                                        exposure: edits.exposure, warmth: edits.warmth, tint: edits.tint)
        let image = corrected.samplingLinear().transformed(by: geometry.transform(from: source.extent.size))
            .cropped(to: geometry.bounds)
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))
        return image.composited(over: black.cropped(to: geometry.bounds))
    }

    private static func scaledSize(_ size: CGSize, maxSide: CGFloat?) -> CGSize {
        guard let maxSide, maxSide > 0 else { return size }
        let scale = min(1, maxSide / max(size.width, size.height))
        return CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }

    private static func resize(_ source: CIImage, to size: CGSize) -> CIImage {
        source.samplingLinear()
            .transformed(by: CGAffineTransform(scaleX: size.width / source.extent.width,
                                               y: size.height / source.extent.height))
            .cropped(to: CGRect(origin: .zero, size: size))
    }

    private struct Geometry {
        let fullSize: CGSize
        let bounds: CGRect
        let projection: CGAffineTransform
        let layout: FieldCoverMask.Layout
        let scale: CGAffineTransform
        let coverBoxes: [CGRect]
        let faceRegions: [FieldFaceRegion]
        let pixelRegions: [FieldPixelFace]

        init(photo: FieldPhoto, edits: FieldEdits, maxSide: CGFloat?) {
            let size = photo.size
            fullSize = size
            let canvas = CGRect(origin: .zero, size: size)
            let radians = edits.straighten.isFinite ? -max(-15, min(15, edits.straighten)) * .pi / 180 : 0
            let s = abs(sin(radians)), c = abs(cos(radians))
            // Keep the whole output inside the turned source without transparent corners.
            let zoom = c + s * max(size.height / size.width, size.width / size.height)
            let turn = CGAffineTransform(translationX: -canvas.midX, y: -canvas.midY)
                .concatenating(.init(rotationAngle: radians))
                .concatenating(.init(scaleX: zoom, y: zoom))
                .concatenating(.init(translationX: canvas.midX, y: canvas.midY))
            let normalizedCrop = FaceGeometry.box(edits.crop) ?? FaceGeometry.frame
            let crop = normalizedCrop.applying(.init(scaleX: size.width, y: size.height)).integral.intersection(canvas)
            let output = FieldPhotoPipeline.scaledSize(crop.size, maxSide: maxSide)
            let fullProjection = turn.concatenating(.init(translationX: -crop.minX, y: -crop.minY))
            let scale = CGAffineTransform(scaleX: output.width / crop.width, y: output.height / crop.height)
            self.scale = scale
            layout = FieldCoverMask.Layout(projection: fullProjection, sourceSize: size, cropSize: crop.size)
            projection = fullProjection.concatenating(scale)
            let bounds = CGRect(origin: .zero, size: output)
            self.bounds = bounds
            let sourcePixels = CGAffineTransform(scaleX: size.width, y: size.height).concatenating(fullProjection)
            let fullBounds = CGRect(origin: .zero, size: crop.size)
            let regions: [FieldPixelFace] = photo.faces.compactMap { face in
                let faceBox = face.box
                // The 1.3× base cover encloses the jaw. Give the ears and crown more
                // room because Vision's facial rectangle stops short of both.
                let expanded = CGRect(x: faceBox.minX - 0.4 * faceBox.width,
                                      y: faceBox.minY - 0.15 * faceBox.height,
                                      width: 1.8 * faceBox.width, height: 1.95 * faceBox.height)
                    .intersection(FaceGeometry.frame)
                let rect = expanded.applying(sourcePixels).intersection(fullBounds)
                guard !rect.isEmpty else { return nil }
                // JPEG quality 1 uses 4:4:4, 8×8 blocks. Align outwards so the
                // quantizer never mixes a cover block with surrounding photo pixels.
                let block: CGFloat = 8
                let left = floor(rect.minX / block) * block
                let right = ceil(rect.maxX / block) * block
                let bottom = fullBounds.height - ceil((fullBounds.height - rect.minY) / block) * block
                let top = fullBounds.height - floor((fullBounds.height - rect.maxY) / block) * block
                let aligned = CGRect(x: left, y: bottom, width: right - left, height: top - bottom).intersection(fullBounds)
                return FieldPixelFace(id: face.id, box: aligned.applying(scale).integral.intersection(bounds))
            }
            pixelRegions = regions
            coverBoxes = regions.filter { !edits.uncovered.contains($0.id) }.map(\.box)
            faceRegions = regions.map { region in
                FieldFaceRegion(id: region.id, box: CGRect(x: region.box.minX / output.width,
                                                          y: (output.height - region.box.maxY) / output.height,
                                                          width: region.box.width / output.width,
                                                          height: region.box.height / output.height))
            }
        }

        func shapeBlocks(_ shapes: [FieldShape]) -> (CGImage, CGRect)? {
            FieldCoverMask.blocks(shapes, layout: layout).map { ($0, FieldCoverMask.rect(for: $0, layout: layout, scale: scale)) }
        }

        func transform(from size: CGSize) -> CGAffineTransform {
            CGAffineTransform(scaleX: fullSize.width / size.width, y: fullSize.height / size.height)
                .concatenating(projection)
        }
    }

    #if FIELD_TEST_HOOKS
    private struct BenchmarkTiming {
        private var last = CommandLine.arguments.contains("--field-benchmark") ? ContinuousClock.now : nil
        private var values: [String] = []

        mutating func mark(_ stage: String) {
            guard let last else { return }
            let now = ContinuousClock.now
            let elapsed = last.duration(to: now).components
            let milliseconds = 1000 * Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e15
            values.append("\(stage)=\(milliseconds)")
            self.last = now
        }

        func emit(_ section: String) {
            guard !values.isEmpty else { return }
            let line = "FIELD_PHOTO_STAGES section=\(section) \(values.joined(separator: " "))\n"
            FileHandle.standardOutput.write(Data(line.utf8))
        }
    }

    static func testing(_ image: CIImage, faces: [FieldFace], colorSpace: CGColorSpace = Engine.shared.srgb) -> FieldPhoto {
        let origin = image.extent.origin
        let source = image.transformed(by: .init(translationX: -origin.x, y: -origin.y))
        return FieldPhoto(source: .decoded(source), previewSource: .graph(source),
                          colorSpace: colorSpace, faces: faces, detectionFailed: false, detectionComplete: true, size: source.extent.size)
    }
    #endif
}
