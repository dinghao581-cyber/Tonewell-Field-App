import CoreImage
import Vision

enum FieldFaceDetection {
    static let scanSide: CGFloat = 4096

    static func rasterize(_ source: CIImage) throws -> CGImage {
        guard let longest = FaceGeometry.side(in: source.extent) else { throw FieldPhotoPipeline.Failure.render }
        let scale = min(1, scanSide / longest)
        let sampled = source.transformed(by: .init(scaleX: scale, y: scale))
        let bounds = sampled.extent.integral
        let engine = Engine.shared
        guard let raster = engine.context.createCGImage(sampled.clampedToExtent(), from: bounds,
                                                        format: .RGBA8, colorSpace: engine.srgb) else {
            throw FieldPhotoPipeline.Failure.render
        }
        return raster
    }

    static func rasterize(_ sample: CGImage) throws -> CGImage {
        // A scaled ImageIO thumbnail can still use its source's pixel layout for
        // subimage reads on iOS. Materialize the upright sample before cropping tiles.
        guard let raster = draw(sample, scale: 1, colorSpace: Engine.shared.srgb, quality: .none)
        else { throw FieldPhotoPipeline.Failure.render }
        return raster
    }

    static func scan(_ raster: CGImage, onTile: ([CGRect], Bool) async throws -> Void) async throws {
        let width = CGFloat(raster.width)
        let height = CGFloat(raster.height)
        let tiles = tiles(width: width, height: height)
        let colorSpace = raster.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? Engine.shared.srgb

        typealias TileResult = (index: Int, boxes: [CGRect], failed: Bool)
        try await withThrowingTaskGroup(of: TileResult.self) { group in
            func submit(_ index: Int) {
                let tile = tiles[index]
                group.addTask {
                    let (boxes, failed) = try await scanTile(tile, in: raster, colorSpace: colorSpace)
                    return (index, boxes, failed)
                }
            }

            // Keep at most three workers busy. Publish in centre-out order even
            // if a later tile finishes first, so the merge uses a stable order.
            var nextTile = min(3, tiles.count)
            for index in 0..<nextTile { submit(index) }
            var nextResult = 0
            var ready: [Int: TileResult] = [:]
            while let result = try await group.next() {
                try Task.checkCancellation()
                if nextTile < tiles.count {
                    submit(nextTile)
                    nextTile += 1
                }
                ready[result.index] = result
                while let result = ready.removeValue(forKey: nextResult) {
                    try await onTile(result.boxes, result.failed)
                    nextResult += 1
                }
            }
        }
        try Task.checkCancellation()
    }

    private static func tiles(width: CGFloat, height: CGFloat) -> [CGRect] {
        // A 560-pixel tile keeps small faces large relative to Vision's field of view
        // and requires at most 70 tiles on a 4096×3072 scan.
        let side: CGFloat = 560
        let center = CGPoint(x: width / 2, y: height / 2)
        let tiles = starts(height, side: side).flatMap { y in
            starts(width, side: side).map { x in
                CGRect(x: x, y: y, width: min(side, width), height: min(side, height))
            }
        }
        return tiles.sorted { a, b in
            (hypot(a.midX - center.x, a.midY - center.y), a.minY, a.minX) <
            (hypot(b.midX - center.x, b.midY - center.y), b.minY, b.minX)
        }
    }

    private static func starts(_ length: CGFloat, side: CGFloat) -> [CGFloat] {
        let last = max(0, length - side)
        let intervals = Int(ceil(last / floor(side * 0.75)))
        if intervals == 0 { return [0] }
        return (0...intervals).map { (CGFloat($0) * last / CGFloat(intervals)).rounded() }
    }

    private static func scanTile(
        _ tile: CGRect, in raster: CGImage, colorSpace: CGColorSpace
    ) async throws -> ([CGRect], Bool) {
        try Task.checkCancellation()
        return autoreleasepool {
            // Each sampled pixel spans 3 pixels at Vision's input, so even
            // a 16-pixel face reaches 48 pixels before Vision's own scaling.
            guard let cropped = raster.cropping(to: tile),
                  let image = draw(cropped, scale: 3, colorSpace: colorSpace, quality: .medium)
            else { return ([], true) }

            // CGImage crops from top left; Vision reports from bottom left.
            let region = CGRect(x: tile.minX / CGFloat(raster.width),
                                y: (CGFloat(raster.height) - tile.maxY) / CGFloat(raster.height),
                                width: tile.width / CGFloat(raster.width), height: tile.height / CGFloat(raster.height))
            let standard = VNDetectFaceRectanglesRequest()
            standard.revision = VNDetectFaceRectanglesRequestRevision2
            let latest = VNDetectFaceRectanglesRequest()
            latest.revision = VNDetectFaceRectanglesRequest.supportedRevisions.last ?? latest.revision
            let requests = standard.revision == latest.revision ? [standard] : [standard, latest]
            Sim.cpu(requests)
            let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
            var boxes: [CGRect] = []
            var failed = false
            for request in requests {
                do {
                    try handler.perform([request])
                    let observations = withExtendedLifetime(handler) { (request.results ?? []).map(\.boundingBox) }
                    let (projected, invalid) = project(observations, from: region)
                    boxes.append(contentsOf: projected)
                    failed = failed || invalid
                } catch {
                    failed = true
                }
            }
            return (boxes, failed)
        }
    }

    private static func draw(
        _ image: CGImage, scale: Int, colorSpace: CGColorSpace, quality: CGInterpolationQuality
    ) -> CGImage? {
        let width = image.width * scale
        let height = image.height * scale
        guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: colorSpace,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        canvas.interpolationQuality = quality
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return canvas.makeImage()
    }

    static func project(_ observations: [CGRect], from region: CGRect) -> ([CGRect], Bool) {
        let transform = CGAffineTransform(scaleX: region.width, y: region.height)
            .concatenating(.init(translationX: region.minX, y: region.minY))
        var invalid = false
        let boxes = observations.map { raw -> CGRect in
            // Keep every usable intersection, with no size, aspect, or landmark filter.
            // When coordinates cannot be projected, cover the entire observed region.
            guard let box = FaceGeometry.box(raw.applying(transform)) else {
                invalid = true
                return region
            }
            return box
        }
        return (boxes, invalid)
    }

    struct FaceUnion {
        private(set) var faces: [FieldFace]
        private var references: [CGRect]

        init(_ faces: [FieldFace] = []) {
            self.faces = faces
            references = faces.map(\.box)
        }

        mutating func add(_ observations: [CGRect]) {
            for box in observations.sorted(by: { area($0) > area($1) }) {
                var match: Int?
                var best: CGFloat = 0
                for index in references.indices {
                    let score = overlap(box, references[index])
                    if score > best {
                        best = score
                        match = index
                    }
                }
                if let index = match {
                    let face = faces[index]
                    faces[index] = FieldFace(id: face.id, box: face.box.union(box))
                } else {
                    references.append(box)
                    faces.append(FieldFace(id: faces.count, box: box))
                }
            }
        }
    }

    private static func area(_ box: CGRect) -> CGFloat { box.width * box.height }

    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let shared = a.intersection(b)
        guard !shared.isEmpty else { return 0 }
        let common = area(shared)
        let iou = common / (area(a) + area(b) - common)
        let containment = common / min(area(a), area(b))
        return iou >= 0.35 || containment >= 0.75 ? max(iou, containment) : 0
    }
}
