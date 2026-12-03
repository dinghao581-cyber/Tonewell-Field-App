#if FIELD_TEST_HOOKS
import CoreImage
import Darwin
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

enum FieldSelfTest {
    private struct Failure: Error { let reason: String }
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func run() async {
        var failures = [String]()
        guard let flag = CommandLine.arguments.firstIndex(of: "--field-self-test"),
              CommandLine.arguments.indices.contains(flag + 1) else {
            print("FIELD_FAIL missing fixture directory")
            exit(1)
        }

        let argument = CommandLine.arguments[flag + 1]
        let fixtures = argument.hasPrefix("/") ? URL(fileURLWithPath: argument, isDirectory: true)
            : URL.homeDirectory.appendingPathComponent(argument, isDirectory: true)
        func file(_ name: String) -> URL { fixtures.appendingPathComponent(name) }
        for (name, width, minimum) in [("group6", 1800, 26), ("group6-full", 3840, 26), ("family4", 1800, 6)] {
            var baseline: [FieldFace]?
            for orientation in [1, 3, 6, 8] {
                do {
                    let faces = try await checkOrientation(file("\(name)-\(orientation).jpg"), name: name,
                                                     orientation: orientation, width: width, minimum: minimum, baseline: baseline)
                    if orientation == 1 { baseline = faces }
                } catch {
                    failures.append("\(name) orientation \(orientation) \(reason(error))")
                }
            }
        }
        do {
            try await checkCrowd(file("crowd-48mp.heic"), single: file("crowd-single.heic"))
        } catch {
            failures.append(reason(error))
        }
        do {
            try checkCoverEdits(file("group6-1.jpg"))
            print("FIELD_PASS solid coverage, uncovered pixels, preview and export geometry")
        } catch {
            failures.append(reason(error))
        }
        do {
            for orientation in [1, 3, 6, 8] {
                let photo = try await FieldPhotoPipeline.finishDetection(
                    FieldPhotoPipeline.load(Data(contentsOf: file("group6-\(orientation).jpg"))))
                try FieldSceneSelfTest.checkShapes(photo, label: "group6 orientation \(orientation)")
            }
            print("FIELD_PASS scene covers: every shape kind black in render, preview, JPEG, HEIC and encrypted exports; nothing else changed")
            for name in ["family4-1.jpg", "group6-1.jpg"] {
                let photo = try await FieldPhotoPipeline.finishDetection(FieldPhotoPipeline.load(Data(contentsOf: file(name))))
                print("FIELD_SCENE \(try FieldSceneSelfTest.checkPeople(photo, label: name))")
            }
            let family = try FieldPhotoPipeline.load(Data(contentsOf: file("family4-1.jpg")))
            print("FIELD_SCENE text family4 \(try await FieldSceneSelfTest.checkText(FieldPhotoPipeline.uprightRaster(family, maxSide: 4096)))")
            let big = try FieldPhotoPipeline.load(Data(contentsOf: file("benchmark-48mp.heic")))
            let checked = try await FieldPhotoPipeline.finishDetection(big)
            print("FIELD_SCENE timing 48mp \(try FieldSceneSelfTest.benchmark(checked))")
            let started = ContinuousClock.now
            let raster = try FieldPhotoPipeline.uprightRaster(big, maxSide: 4096)
            print("FIELD_SCENE text 48mp \(try await FieldSceneSelfTest.checkText(raster)) total_ms=\(FieldSceneSelfTest.ms(started.duration(to: .now)))")
            print("FIELD_PASS text finder proposes 12, 24 and 48 px sign lines")
        } catch {
            failures.append("scene: \(reason(error))")
        }
        do {
            try checkImport(file("input.png"), file("input.ARW"), file("benchmark-48mp.heic"))
            print("FIELD_PASS PNG, RAW and 48 MP HEIC import")
        } catch {
            failures.append(reason(error))
        }
        do {
            // A custom input profile (as from a calibrated display or a scanner) is never copied into exports.
            guard let p3 = CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData() as Data? else { throw Failure(reason: "no P3") }
            var custom = p3
            custom[24] ^= 0x01  // header creation date: a different, custom profile
            guard let customSpace = CGColorSpace(iccData: custom as CFData) else { throw Failure(reason: "custom profile") }
            let chosen = FieldPhotoPipeline.exportColorSpace(for: customSpace).copyICCData() as Data?
            try require(chosen == p3 && chosen != custom, "custom input profile reached the export")
            print("FIELD_PASS export profile is always a system standard profile")
        } catch {
            failures.append(reason(error))
        }
        do {
            try checkNeutralFallback()
            print("FIELD_PASS neutral prediction rejects malformed, nonfinite and out-of-range parameters")
        } catch {
            failures.append(reason(error))
        }
        do {
            try await checkAlbum(file("group6-1.jpg"))
            print("FIELD_PASS JPEG and HEIC added with Photos add-only access")
        } catch {
            failures.append(reason(error))
        }
        for failure in failures { print("FIELD_FAIL \(failure)") }
        if failures.isEmpty { print("FIELD_SELF_TEST_PASS") }
        fflush(stdout)
        exit(failures.isEmpty ? 0 : 1)
    }

    private static func reason(_ error: Error) -> String {
        (error as? Failure)?.reason ?? String(describing: error)
    }

    private static func require(_ predicate: @autoclosure () -> Bool, _ reason: String) throws {
        guard predicate() else { throw Failure(reason: reason) }
    }

    private static func checkOrientation(_ file: URL, name: String, orientation: Int,
                                         width expectedWidth: Int, minimum: Int, baseline: [FieldFace]?) async throws -> [FieldFace] {
        let input = try Data(contentsOf: file)
        let source = try imageSource(input)
        let inputProperties = properties(source)
        try require((inputProperties[kCGImagePropertyOrientation] as? Int) == orientation, "fixture orientation missing")
        try require(inputProperties[kCGImagePropertyGPSDictionary] != nil, "fixture GPS missing")
        try require(inputProperties[kCGImagePropertyIPTCDictionary] != nil, "fixture IPTC missing")
        try require(inputProperties[kCGImagePropertyExifAuxDictionary] != nil, "fixture owner/serials missing")
        try require(CGImageSourceCreateThumbnailAtIndex(source, 0, nil) != nil, "fixture thumbnail missing")
        if name == "group6", orientation == 1 {
            try require(input.range(of: Data("xmpMM:History".utf8)) != nil, "fixture XMP history missing")
        }

        let first = try FieldPhotoPipeline.load(input)
        let photo = try await FieldPhotoPipeline.finishDetection(first)
        print("FIELD_COUNTS fixture=\(name) orientation=\(orientation) first=\(first.faces.count) final=\(photo.faces.count)")
        try require(!first.detectionFailed && photo.detectionComplete && !photo.detectionFailed,
                    "live Vision did not finish both passes")
        try require(photo.faces.count >= minimum, "final face count below \(minimum)")
        if name == "family4" {
            try require(photo.faces.count == 6, "family4 count differs from 6")
        }
        let turned = [6, 8].contains(orientation)
        let width = inputProperties[turned ? kCGImagePropertyPixelHeight : kCGImagePropertyPixelWidth] as? Int
        let height = inputProperties[turned ? kCGImagePropertyPixelWidth : kCGImagePropertyPixelHeight] as? Int
        try require(width == expectedWidth && height.map { CGSize(width: expectedWidth, height: $0) } == photo.size,
                    "orientation was not baked in")
        if orientation != 1 {
            guard let baseline else { throw Failure(reason: "orientation 1 face baseline unavailable") }
            try require(photo.faces.count == baseline.count, "face count differs from orientation 1")
            let matches = baseline.filter { expected in
                photo.faces.contains { found in
                    let intersection = expected.box.intersection(found.box)
                    return !intersection.isNull &&
                        intersection.width * intersection.height / (expected.box.width * expected.box.height) >= 0.65
                }
            }
            try require(matches.count == baseline.count, "face coordinates moved after orienting")
        }
        try checkDetectionCovers(first, final: photo)
        var edits = FieldEdits()
        edits.neutral = false
        let boxes = FieldPhotoPipeline.covers(photo, edits: edits)
        let rendered = try FieldPhotoPipeline.composite(photo, edits: edits, prediction: nil)
        try require(!boxes.isEmpty, "no cover boxes")
        for box in boxes { try assertBlack(rendered, in: box, label: "pre-encode") }
        for face in photo.faces {
            let point = CGPoint(x: face.box.midX * photo.size.width, y: face.box.midY * photo.size.height)
            try require(boxes.contains { $0.contains(point) }, "detected face center is uncovered")
        }
        for format in [FieldExportFormat.jpeg, .heic] {
            let output = try FieldPhotoPipeline.encode(photo, edits: edits, prediction: nil, format: format)
            if orientation == 1, format == .jpeg {
                let inspection = file.deletingLastPathComponent().appendingPathComponent("audit-\(name)")
                try output.write(to: inspection.appendingPathExtension("jpg"))
                let boxes = photo.faces.map { face in
                    ["id": Double(face.id), "x": face.box.minX, "y": face.box.minY,
                     "width": face.box.width, "height": face.box.height]
                }
                try JSONSerialization.data(withJSONObject: boxes).write(to: inspection.appendingPathExtension("json"))
            }
            let image = try checkExport(output, size: photo.size, format: format,
                                        profile: inputProperties[kCGImagePropertyProfileName] as? String)
            let embedded = try FieldPhotoPipeline.embeddedICC(in: output, format: format)
            try require(embedded == FieldPhotoPipeline.exportColorSpace(for: photo.colorSpace).copyICCData() as Data?,
                        "encoded ICC bytes are not the system's standard profile")
            for box in boxes { try assertBlack(image, in: box, label: "decoded \(format)") }
        }
        return photo.faces
    }

    private static func checkCrowd(_ file: URL, single: URL) async throws {
        let reference = try await FieldPhotoPipeline.finishDetection(FieldPhotoPipeline.load(single))
        try require(reference.size == CGSize(width: 1365, height: 1024) && !reference.detectionFailed &&
                    reference.detectionComplete && reference.faces.count > 0, "invalid same-scale crowd reference")
        let started = ContinuousClock.now
        let first = try FieldPhotoPipeline.load(file)
        let final = try await FieldPhotoPipeline.finishDetection(first)
        let time = started.duration(to: .now).components
        let milliseconds = Double(time.seconds) * 1000 + Double(time.attoseconds) / 1e15
        var cells = Array(repeating: 0, count: 9)
        for face in final.faces {
            let column = min(2, Int(face.box.midX * 3))
            let row = min(2, Int((1 - face.box.midY) * 3))
            cells[row * 3 + column] += 1
        }
        let grid = cells.map(String.init).joined(separator: ",")
        print("FIELD_COUNTS fixture=crowd first=\(first.faces.count) final=\(final.faces.count) single=\(reference.faces.count) cells=\(grid) detection_ms=\(milliseconds)")
        try require(final.size == CGSize(width: 8000, height: 6000), "crowd fixture is not 48 MP")
        try require(!first.detectionFailed && !final.detectionFailed, "crowd detection reported a failure")
        try require(final.detectionComplete && final.faces.count >= 8 * reference.faces.count,
                    "crowd count below 8 times the same-scale single image")
        try require(cells.allSatisfy { $0 > 0 }, "one or more crowd cells had no faces")
        try checkDetectionCovers(first, final: final)
    }

    private static func checkDetectionCovers(_ first: FieldPhoto, final: FieldPhoto) throws {
        var edits = FieldEdits()
        edits.neutral = false
        do {
            _ = try FieldPhotoPipeline.encode(first, edits: edits, prediction: nil, format: .jpeg)
            throw Failure(reason: "export was allowed before the second pass finished")
        } catch FieldPhotoPipeline.Failure.detectionInProgress {}
        let initial = try FieldPhotoPipeline.preview(first, edits: edits, prediction: nil)
        let updated = try FieldPhotoPipeline.updateCovers(initial, edits: edits, photo: final)
        let initialImage = CIImage(cgImage: initial.image)
        let updatedImage = CIImage(cgImage: updated.image)
        for box in FieldPhotoPipeline.covers(first, edits: edits, maxSide: FieldPhotoPipeline.previewSide) {
            try assertBlack(initialImage, in: box, label: "first-pass preview")
        }
        for box in FieldPhotoPipeline.covers(final, edits: edits, maxSide: FieldPhotoPipeline.previewSide) {
            try assertBlack(updatedImage, in: box, label: "second-pass preview")
        }
        for face in first.faces {
            try require(final.faces.contains { $0.id == face.id && $0.box.contains(face.box) },
                        "a first-pass face moved or lost coverage")
        }
    }

    private static func checkCoverEdits(_ url: URL) throws {
        guard let bitmap = CGImageSourceCreateImageAtIndex(try imageSource(Data(contentsOf: url)), 0, nil) else {
            throw Failure(reason: "cover-edit fixture failed to decode")
        }
        let source = CIImage(cgImage: bitmap)
        let faces = [
            FieldFace(id: 0, box: CGRect(x: 0.16, y: 0.32, width: 0.12, height: 0.12)),
            FieldFace(id: 1, box: CGRect(x: 0.62, y: 0.44, width: 0.12, height: 0.14))
        ]
        let photo = FieldPhotoPipeline.testing(source, faces: faces)
        var edits = FieldEdits()
        edits.neutral = false
        edits.crop = CGRect(x: 0.04, y: 0.14, width: 0.92, height: 0.7)
        edits.straighten = 7
        let covered = try FieldPhotoPipeline.composite(photo, edits: edits, prediction: nil)
        let boxes = FieldPhotoPipeline.covers(photo, edits: edits)
        try require(boxes.count == 2 && !boxes[0].intersects(boxes[1]), "crop/straighten boxes missing or intersecting")
        for box in boxes { try assertBlack(covered, in: box, label: "cropped and straightened") }
        let preview = try FieldPhotoPipeline.preview(photo, edits: edits, prediction: nil)
        let previewBoxes = FieldPhotoPipeline.covers(photo, edits: edits, maxSide: FieldPhotoPipeline.previewSide)
        var allOpen = edits
        allOpen.uncovered = Set(faces.map(\.id))
        edits.uncovered = [0]
        let uncovered = try FieldPhotoPipeline.composite(photo, edits: edits, prediction: nil)
        let clear = try FieldPhotoPipeline.composite(photo, edits: allOpen, prediction: nil)
        let revealed = rgba(uncovered, in: boxes[0])
        try require(revealed == rgba(clear, in: boxes[0]), "uncovered pixels changed")
        try require(revealed != rgba(covered, in: boxes[0]), "cover toggle did not reveal face")
        try assertBlack(uncovered, in: boxes[1], label: "other face after toggle")

        let previewImage = CIImage(cgImage: preview.image)
        let fast = CIImage(cgImage: try FieldPhotoPipeline.updateCovers(preview, edits: edits).image)
        let rebuilt = CIImage(cgImage: try FieldPhotoPipeline.preview(photo, edits: edits, prediction: nil).image)
        try require(rgba(fast, in: fast.extent) == rgba(rebuilt, in: rebuilt.extent), "fast tap differs from a fresh preview")
        try require(previewBoxes.count == boxes.count, "preview did not preserve cover count")
        for box in previewBoxes {
            try assertBlack(previewImage, in: box.intersection(previewImage.extent), label: "preview")
        }
    }

    private static func checkImport(_ png: URL, _ raw: URL, _ heic: URL) throws {
        guard let pngPhoto = try? FieldPhotoPipeline.load(png) else { throw Failure(reason: "PNG import failed") }
        try require(pngPhoto.size.width > 0 && pngPhoto.size.height > 0, "PNG did not decode")
        guard let rawPhoto = try? FieldPhotoPipeline.load(raw) else { throw Failure(reason: "RAW import failed") }
        try require(rawPhoto.size == CGSize(width: 4000, height: 6000), "RAW did not decode at full oriented size")
        let heicSource = try imageSource(Data(contentsOf: heic))
        let props = properties(heicSource)
        try require(props[kCGImagePropertyPixelWidth] as? Int == 8000 &&
                    props[kCGImagePropertyPixelHeight] as? Int == 6000, "benchmark input is not 48 MP")
        guard let heicPhoto = try? FieldPhotoPipeline.load(heic) else { throw Failure(reason: "HEIC import failed") }
        try require(heicPhoto.size == CGSize(width: 8000, height: 6000), "HEIC did not decode at full size")
    }

    private static func checkNeutralFallback() throws {
        let size = 3 * Engine.D * Engine.D * Engine.D
        let valid = [Float](repeating: 0.5, count: size)
        try require(FieldTone.validatedGrade(lut: valid, tone: [0, 0]) != nil, "neutral grade rejected valid input")
        try require(FieldTone.validatedGrade(lut: [], tone: [0, 0]) == nil, "neutral grade accepted malformed LUT")
        try require(FieldTone.validatedGrade(lut: valid, tone: [0, .infinity]) == nil, "neutral grade accepted nonfinite tone")
        var invalid = valid
        invalid[0] = 1.5
        try require(FieldTone.validatedGrade(lut: invalid, tone: [0, 0]) == nil, "neutral grade accepted out-of-range LUT")
    }

    private static func checkAlbum(_ file: URL) async throws {
        try require(PHPhotoLibrary.authorizationStatus(for: .addOnly) == .authorized, "add-only permission not ready")
        try require(PHPhotoLibrary.authorizationStatus(for: .readWrite) != .authorized, "library read permission was granted")
        let photo = try await FieldPhotoPipeline.finishDetection(FieldPhotoPipeline.load(file))
        var edits = FieldEdits()
        edits.neutral = false
        for format in FieldExportFormat.allCases {
            let bytes = try FieldPhotoPipeline.encode(photo, edits: edits, prediction: nil, format: format)
            try await FieldPhotoPipeline.save(bytes, format: format)
        }
        try require(PHPhotoLibrary.authorizationStatus(for: .readWrite) != .authorized, "export requested library read permission")
    }

    private static func checkExport(_ data: Data, size: CGSize, format: FieldExportFormat, profile: String?) throws -> CIImage {
        let source = try imageSource(data)
        let props = properties(source)
        try require(CGImageSourceGetStatus(source) == .statusComplete && CGImageSourceGetCount(source) == 1,
                    "export decode was incomplete")
        try require(props[kCGImagePropertyPixelWidth] as? Int == Int(size.width) &&
                    props[kCGImagePropertyPixelHeight] as? Int == Int(size.height), "wrong export size")
        try require((props[kCGImagePropertyOrientation] as? Int ?? 1) == 1, "export has unbaked orientation")
        for key in [kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary,
                    kCGImagePropertyExifAuxDictionary, kCGImagePropertyMakerAppleDictionary,
                    kCGImagePropertyMakerCanonDictionary, kCGImagePropertyMakerNikonDictionary] {
            try require(props[key] == nil, "export contains \(key)")
        }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        for key in [kCGImagePropertyExifMakerNote, kCGImagePropertyExifCameraOwnerName,
                    kCGImagePropertyExifBodySerialNumber, kCGImagePropertyExifLensSerialNumber,
                    kCGImagePropertyExifUserComment] {
            try require(exif[key] == nil, "export contains \(key)")
        }
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        try require(tiff[kCGImagePropertyTIFFArtist] == nil, "export contains artist")
        try require(data.range(of: Data("xmpMM:History".utf8)) == nil, "export contains XMP edit history")
        if format == .heic {
            try require(CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: false,
                kCGImageSourceCreateThumbnailFromImageIfAbsent: false
            ] as CFDictionary) == nil, "export contains an embedded thumbnail")
        }
        // JPEG thumbnail requests through ImageIO can generate a thumbnail. The JPEG marker
        // check in validate reads storage instead, including the zero-size JFIF thumbnail header.
        _ = try FieldPhotoPipeline.validate(data, size: size, format: format)
        try require(profile != nil && (props[kCGImagePropertyProfileName] as? String) == profile, "ICC profile changed")
        guard let bitmap = CGImageSourceCreateImageAtIndex(source, 0, nil),
              bitmap.colorSpace?.copyICCData() != nil else { throw Failure(reason: "export ICC profile missing") }
        return CIImage(cgImage: bitmap)
    }

    private static func imageSource(_ data: Data) throws -> CGImageSource {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw Failure(reason: "ImageIO could not open fixture or export")
        }
        return source
    }

    private static func properties(_ source: CGImageSource) -> [CFString: Any] {
        CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
    }

    private static func rgba(_ image: CIImage, in rect: CGRect) -> [UInt8] {
        let rect = rect.integral
        let rowBytes = Int(rect.width) * 4
        var pixels = [UInt8](repeating: 0, count: rowBytes * Int(rect.height))
        pixels.withUnsafeMutableBytes {
            context.render(image, toBitmap: $0.baseAddress!, rowBytes: rowBytes, bounds: rect,
                           format: .RGBA8, colorSpace: sRGB)
        }
        return pixels
    }

    private static func assertBlack(_ image: CIImage, in rect: CGRect, label: String) throws {
        try require(!rect.isNull && !rect.isEmpty && image.extent.contains(rect), "\(label) box outside pixels")
        let pixels = rgba(image, in: rect)
        let mismatches = stride(from: 0, to: pixels.count, by: 4).reduce(into: 0) { count, i in
            if pixels[i] != 0 || pixels[i + 1] != 0 || pixels[i + 2] != 0 || pixels[i + 3] != 255 { count += 1 }
        }
        try require(mismatches == 0, "\(label) \(mismatches)/\(pixels.count / 4) cover pixels were not opaque black")
    }
}
#endif
