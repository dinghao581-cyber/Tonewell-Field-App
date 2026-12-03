import CoreGraphics
import Foundation
import Vision
#if TESTHOOKS
import CoreImage
import CryptoKit
#endif

/// Snapshot Vision's own normalized points while the landmark objects still own them.
/// A replay supplies this same input to the mesh builder, before projection or validation.
enum VisionLandmarks {
    private static func request(boxes: [CGRect]? = nil) -> VNDetectFaceLandmarksRequest {
        let request = VNDetectFaceLandmarksRequest()
        if let boxes { request.inputFaceObservations = boxes.map { VNFaceObservation(boundingBox: $0) } }
        Sim.cpu([request])
        return request
    }

    #if TONEWELL_FIELD
    static func boxes(in image: CGImage) throws -> [CGRect] {
        let request = request()
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
        try handler.perform([request])
        return withExtendedLifetime(handler) { (request.results ?? []).map(\.boundingBox) }
    }
    #else
    struct Observation: Codable {
        var box: CGRect
        var confidence: Float
        var landmarkConfidence: Float?
        var faceContour, leftEye, rightEye, leftEyebrow, rightEyebrow, nose: [CGPoint]?
        var outerLips, innerLips, allPoints, noseCrest, medianLine, leftPupil, rightPupil: [CGPoint]?

        init(_ observation: VNFaceObservation, includeAllRegions: Bool) {
            box = observation.boundingBox
            confidence = observation.confidence
            let lm = observation.landmarks
            landmarkConfidence = lm?.confidence
            func snapshot(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint]? {
                guard let region else { return nil }
                return withExtendedLifetime(region) { region.normalizedPoints }
            }
            faceContour = snapshot(lm?.faceContour)
            leftEye = snapshot(lm?.leftEye)
            rightEye = snapshot(lm?.rightEye)
            leftEyebrow = snapshot(lm?.leftEyebrow)
            rightEyebrow = snapshot(lm?.rightEyebrow)
            nose = snapshot(lm?.nose)
            outerLips = snapshot(lm?.outerLips)
            innerLips = snapshot(lm?.innerLips)
            if includeAllRegions {
                allPoints = snapshot(lm?.allPoints)
                noseCrest = snapshot(lm?.noseCrest)
                medianLine = snapshot(lm?.medianLine)
                leftPupil = snapshot(lm?.leftPupil)
                rightPupil = snapshot(lm?.rightPupil)
            }
        }

        #if TESTHOOKS
        var regions: [[CGPoint]?] {
            [faceContour, leftEye, rightEye, leftEyebrow, rightEyebrow, nose, outerLips,
             innerLips, allPoints, noseCrest, medianLine, leftPupil, rightPupil]
        }
        #endif
    }

    static func capture(_ image: CGImage, boxes: [CGRect]? = nil, includeAllRegions: Bool = false) -> [Observation] {
        let request = request(boxes: boxes)
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
        do { try handler.perform([request]) } catch { return [] }
        #if TESTHOOKS && os(macOS)
        let allRegions = includeAllRegions || recordDirectory != nil
        #else
        let allRegions = includeAllRegions
        #endif
        return withExtendedLifetime(handler) {
            (request.results ?? []).map { Observation($0, includeAllRegions: allRegions) }
        }
    }

    #if TESTHOOKS
    struct Recording: Codable {
        let faces: [Observation]
        let supplementary: [Observation]
    }

    private static let recordDirectory = directory("LRCDF_FACES_RECORD")
    private static func directory(_ key: String) -> URL? {
        guard let path = ProcessInfo.processInfo.environment[key], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
    private static func fileKey(_ source: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: source)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hex(hash.finalize())
    }
    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    static func record(_ observations: Recording, for source: URL?) {
        #if os(macOS)
        guard let folder = recordDirectory else { return }
        guard let source else { print("FAIL landmark record missing source"); return }
        do {
            let key = try fileKey(source)
            let destination = folder.appendingPathComponent(key + ".json")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: destination.path) {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try encoder.encode(observations).write(to: destination, options: .atomic)
            }
            print("ok landmark record sha256=\(key) faces=\(observations.faces.count) supplemental=\(observations.supplementary.count)")
        } catch {
            print("FAIL landmark record unavailable")
        }
        #endif
    }

    static func replay(for source: URL?) -> Recording? {
        #if targetEnvironment(simulator)
        guard let folder = directory("LRCDF_FACES_REPLAY") else { return nil }
        let empty = Recording(faces: [], supplementary: [])
        guard let source, let key = try? fileKey(source) else {
            print("FAIL landmark replay missing source")
            return empty
        }
        do {
            let data = try Data(contentsOf: folder.appendingPathComponent(key + ".json"))
            let observations = try JSONDecoder().decode(Recording.self, from: data)
            print("ok landmark replay sha256=\(key) faces=\(observations.faces.count) supplemental=\(observations.supplementary.count)")
            return observations
        } catch {
            print("FAIL landmark replay missing or invalid sha256=\(key)")
            return empty
        }
        #else
        return nil
        #endif
    }

    static func reportMesh(_ count: Int, for source: URL?) {
        #if targetEnvironment(simulator)
        guard let source, let key = try? fileKey(source) else {
            print("FAIL landmark mesh missing source")
            return
        }
        print("ok landmark mesh sha256=\(key) faces=\(count)")
        #endif
    }

    static func probe(_ sources: [URL]) -> Bool {
        guard !sources.isEmpty else { print("FAIL visionprobe missing sources"); return false }
        let engine = Engine.shared
        var images: [(CGImage, CGRect)] = []
        for source in sources {
            guard let decoded = try? engine.decode(source, maxSide: 2400),
                  let image = engine.context.createCGImage(decoded, from: decoded.extent, format: .RGBA8, colorSpace: engine.srgb)
            else { print("FAIL visionprobe preview decode"); return false }
            images.append((image, decoded.extent))
        }
        for call in 1...8 {
            let order = call.isMultiple(of: 2) ? Array(images.indices.reversed()) : Array(images.indices)
            for index in order {
                let (image, extent) = images[index]
                let faces = capture(image, includeAllRegions: true)
                let checked = faces.compactMap { observation -> Bool? in
                    guard let face = Beauty.visionFace(observation, in: extent) else { return nil }
                    return face.contour.count == (observation.faceContour?.count ?? 0)
                }
                let width = faces.map { contourWidth($0, in: extent) }.max() ?? 0
                let result = !faces.isEmpty && checked.count == faces.count && checked.allSatisfy({ $0 }) ? "PASS" : "FAIL"
                print("visionprobe sample=\(index + 1) call=\(call) points_sha256=\(pointsHash(faces)) contour_px=\(width) geometry=\(result) faces=\(faces.count) accepted=\(checked.count)")
            }
        }
        print("ok visionprobe calls=\(8 * images.count)")
        return true
    }

    /// A raw diagnostic, independent of the checked width that can reach a filter.
    private static func contourWidth(_ observation: Observation, in extent: CGRect) -> CGFloat {
        guard let xs = observation.faceContour?.map(\.x), !xs.isEmpty else { return 0 }
        guard xs.allSatisfy(\.isFinite), observation.box.width.isFinite else { return .infinity }
        return (xs.max()! - xs.min()!) * observation.box.width * extent.width
    }

    // Ignore observation order while preserving each region's point order and IEEE bit patterns.
    // Vision can reorder tied observations without changing their geometry.
    private static func pointsHash(_ faces: [Observation]) -> String {
        var hash = SHA256()
        func append(_ value: UInt64) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { hash.update(bufferPointer: $0) }
        }
        func boxKey(_ observation: Observation) -> [UInt64] {
            let b = observation.box
            return [b.origin.x, b.origin.y, b.size.width, b.size.height].map { Double($0).bitPattern }
        }
        append(UInt64(faces.count))
        for face in faces.sorted(by: { boxKey($0).lexicographicallyPrecedes(boxKey($1)) }) {
            for region in face.regions {
                guard let region else { append(UInt64.max); continue }
                append(UInt64(region.count))
                for point in region {
                    append(Double(point.x).bitPattern)
                    append(Double(point.y).bitPattern)
                }
            }
        }
        return hex(hash.finalize())
    }
    #endif
    #endif
}
