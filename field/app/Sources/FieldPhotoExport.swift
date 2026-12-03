import CoreImage
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

enum FieldExportFormat: String, CaseIterable, Codable, Sendable {
    case jpeg, heic

    var type: UTType { self == .jpeg ? .jpeg : .heic }
}

extension FieldPhotoPipeline {
    static func encode(_ photo: FieldPhoto, edits: FieldEdits, prediction: Grade?, format: FieldExportFormat) throws -> Data {
        guard photo.detectionComplete else { throw Failure.detectionInProgress }
        let image = try composite(photo, edits: edits, prediction: prediction)
        let engine = Engine.shared
        // Never embed the input's own profile bytes: a custom profile (a calibrated display, a scanner) can
        // name the equipment and its calibration time. Use the system's copy of a standard space, or convert.
        let colorSpace = exportColorSpace(for: photo.colorSpace)
        guard let profile = colorSpace.copyICCData() else { throw Failure.encode }
        guard let rendered = engine.context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: colorSpace),
              let raster = withoutAlpha(rendered) else { throw Failure.render }
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, format.type.identifier as CFString, 1, nil)
        else { throw Failure.encode }
        // A newly rendered CGImage carries pixels and their colour profile, with no input metadata or auxiliary images.
        CGImageDestinationAddImage(destination, raster, [
            kCGImageDestinationLossyCompressionQuality: 1.0,
            kCGImageDestinationEmbedThumbnail: false,
            kCGImageDestinationOptimizeColorForSharing: false
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure.encode }
        // ImageIO substitutes implicit sRGB in JPEG and nclx in HEIC. Embed the actual ICC profile.
        let data: Data
        if format == .jpeg {
            data = try JPEGColorProfile.embed(profile as Data, in: bytes as Data)
        } else {
            data = try HEICColorProfile.embed(profile as Data, in: bytes as Data)
        }
        let encoded = try validate(data, size: image.extent.size, format: format)
        let probe = ExportValidation.probe
        let originalSample = try ExportValidation.sample(CIImage(cgImage: raster), context: probe)
        try ExportValidation.sample(CIImage(cgImage: encoded), context: probe).check(against: originalSample)
        return data
    }

    /// The system's own copy of the input's standard colour space; anything else is converted to Display P3.
    static func exportColorSpace(for input: CGColorSpace) -> CGColorSpace {
        let standard: [CFString] = [CGColorSpace.sRGB, CGColorSpace.displayP3, CGColorSpace.adobeRGB1998,
                                    CGColorSpace.genericRGBLinear, CGColorSpace.extendedSRGB, CGColorSpace.itur_2020,
                                    CGColorSpace.dcip3, CGColorSpace.rommrgb]
        let inputICC = input.copyICCData() as Data?
        for name in standard {
            guard let system = CGColorSpace(name: name) else { continue }
            if input.name == name || (inputICC != nil && system.copyICCData() as Data? == inputICC) { return system }
        }
        return CGColorSpace(name: CGColorSpace.displayP3)!
    }

    static func encryptedPhoto(_ photo: FieldPhoto, edits: FieldEdits, prediction: Grade?,
                               format: FieldExportFormat, date: Date) throws -> FieldEncryptedFormat.PlainPhoto {
        let bytes = try encode(photo, edits: edits, prediction: prediction, format: format)
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(bytes as CFData, options),
              let size = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = size[kCGImagePropertyPixelWidth] as? Int,
              let height = size[kCGImagePropertyPixelHeight] as? Int
        else { throw Failure.validation }
        let metadata = FieldEncryptedFormat.Metadata(date: date, width: width, height: height,
                                                     type: format, imageBytes: bytes.count)
        return FieldEncryptedFormat.PlainPhoto(metadata: metadata, image: bytes)
    }

    private static func withoutAlpha(_ image: CGImage) -> CGImage? {
        let alpha: CGImageAlphaInfo
        switch image.alphaInfo {
        case .premultipliedFirst, .first: alpha = .noneSkipFirst
        case .premultipliedLast, .last: alpha = .noneSkipLast
        case .none, .noneSkipFirst, .noneSkipLast: return image
        default: return nil
        }
        guard let space = image.colorSpace, let provider = image.dataProvider else { return nil }
        // The render was composited over opaque black. Share its immutable RGB bytes with the encoder.
        let info = CGBitmapInfo(rawValue: (image.bitmapInfo.rawValue & ~CGBitmapInfo.alphaInfoMask.rawValue) | alpha.rawValue)
        return CGImage(width: image.width, height: image.height, bitsPerComponent: image.bitsPerComponent,
                       bitsPerPixel: image.bitsPerPixel, bytesPerRow: image.bytesPerRow, space: space, bitmapInfo: info,
                       provider: provider, decode: nil, shouldInterpolate: false, intent: image.renderingIntent)
    }

    /// Validate the file independently of the input and return a tiny, freshly decoded sample.
    static func validate(_ data: Data, size: CGSize, format: FieldExportFormat) throws -> CGImage {
        guard try embeddedICC(in: data, format: format) != nil else { throw Failure.validation }
        let noCache = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, noCache),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetType(source) as String? == format.type.identifier,
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              properties[kCGImagePropertyPixelWidth as String] as? Int == Int(size.width),
              properties[kCGImagePropertyPixelHeight as String] as? Int == Int(size.height),
              (properties[kCGImagePropertyOrientation as String] as? Int ?? 1) == 1,
              properties[kCGImagePropertyHasAlpha as String] as? Bool != true,
              let profile = properties[kCGImagePropertyProfileName as String] as? String, !profile.isEmpty,
              !containsPrivateProperties(properties),
              format == .jpeg || CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: false,
                  kCGImageSourceCreateThumbnailFromImageIfAbsent: false
              ] as CFDictionary) == nil,
              let sample = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 64,
                  kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary), sample.colorSpace?.copyICCData() != nil
        else { throw Failure.validation }
        if let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) {
            var privateTag = false
            CGImageMetadataEnumerateTagsUsingBlock(metadata, nil, [kCGImageMetadataEnumerateRecursively: true] as CFDictionary) {
                path, tag in
                let name = path as String
                let prefix = CGImageMetadataTagCopyPrefix(tag) as String? ?? ""
                let permitted = ["tiff", "exif", "jfif"].contains(prefix.lowercased())
                privateTag = !permitted || forbidden(name)
                return !privateTag
            }
            guard !privateTag else { throw Failure.validation }
        }
        return sample
    }

    static func embeddedICC(in data: Data, format: FieldExportFormat) throws -> Data? {
        if format == .jpeg { return try JPEGColorProfile.validateHeader(data) }
        return try HEICColorProfile.profile(in: data)
    }

    private static func forbidden(_ key: String) -> Bool {
        let name = key.lowercased()
        return ["gps", "maker", "serial", "ownername", "artist", "thumbnail", "iptc", "xmp"].contains {
            name.contains($0)
        }
    }

    private static func containsPrivateProperties(_ properties: [String: Any]) -> Bool {
        properties.contains { key, value in
            forbidden(key) || (value as? [String: Any]).map(containsPrivateProperties) == true
        }
    }

    static func save(_ data: Data, format: FieldExportFormat) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw Failure.permission }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = format.type.identifier
                request.addResource(with: .photo, data: data, options: options)
            }
        } catch {
            throw Failure.save
        }
    }
}

private enum JPEGColorProfile {
    private static let signature = Data("ICC_PROFILE\0".utf8)

    private struct Segment {
        let marker: UInt8
        let range: Range<Int>
        var payload: Range<Int> { (range.lowerBound + 4)..<range.upperBound }
        var isApp: Bool { (0xe0...0xef).contains(marker) }
    }

    /// Inspect ImageIO's freshly encoded header up to the first scan, leaving entropy data untouched.
    private static func header(_ data: Data) throws -> [Segment] {
        guard data.starts(with: [0xff, 0xd8]) else { throw FieldPhotoPipeline.Failure.validation }
        var segments: [Segment] = []
        var offset = 2
        while offset <= data.count - 4 {
            guard data[offset] == 0xff else { break }
            let marker = data[offset + 1]
            let length = Int(data[offset + 2]) * 256 + Int(data[offset + 3])
            guard length >= 2, length <= data.count - offset - 2 else { break }
            segments.append(Segment(marker: marker, range: offset..<(offset + length + 2)))
            offset += length + 2
            if marker == 0xda { return segments }
        }
        throw FieldPhotoPipeline.Failure.validation
    }

    static func embed(_ profile: Data, in data: Data) throws -> Data {
        let segments = try header(data)
        let chunkLength = 65535 - 2 - signature.count - 2
        let count = (profile.count + chunkLength - 1) / chunkLength
        guard count > 0, count <= 255, let scan = segments.last else { throw FieldPhotoPipeline.Failure.encode }
        var result = Data([0xff, 0xd8])
        result.reserveCapacity(data.count + profile.count)
        if let first = segments.first, first.marker == 0xe0, isJFIF(data[first.payload]) {
            result.append(contentsOf: data[first.range])
        }
        for index in 0..<count {
            let offset = index * chunkLength
            let chunk = profile[offset..<min(offset + chunkLength, profile.count)]
            let length = UInt16(2 + signature.count + 2 + chunk.count)
            result.append(contentsOf: [0xff, 0xe2, UInt8(length >> 8), UInt8(truncatingIfNeeded: length)])
            result.append(signature)
            result.append(contentsOf: [UInt8(index + 1), UInt8(count)])
            result.append(contentsOf: chunk)
        }
        for segment in segments.dropLast() where (!segment.isApp && segment.marker != 0xfe) ||
            (segment.marker == 0xee && isAdobe(data[segment.payload])) {
            result.append(contentsOf: data[segment.range])
        }
        result.append(contentsOf: data[scan.range.lowerBound...])
        return result
    }

    private static func isJFIF(_ data: Data.SubSequence) -> Bool {
        data.count == 14 && data.starts(with: "JFIF\0".utf8) && data.suffix(2).elementsEqual([0, 0])
    }

    private static func isAdobe(_ data: Data.SubSequence) -> Bool {
        data.count == 12 && data.starts(with: "Adobe".utf8)
    }

    static func validateHeader(_ data: Data) throws -> Data? {
        let segments = try header(data)
        // The outward-aligned covers depend on independent 8×8 blocks in every channel.
        guard let frame = segments.first(where: { [0xc0, 0xc1, 0xc2].contains($0.marker) }),
              frame.payload.count == 15, data[frame.payload.lowerBound + 5] == 3,
              [7, 10, 13].allSatisfy({ data[frame.payload.lowerBound + $0] == 0x11 }),
              !segments.contains(where: { $0.marker == 0xfe })
        else { throw FieldPhotoPipeline.Failure.validation }
        var profile = Data()
        var index = 0, expectedCount = 0
        for segment in segments where segment.isApp {
            let payload = data[segment.payload]
            if segment.marker == 0xe0, isJFIF(payload) { continue }
            if segment.marker == 0xee, isAdobe(payload) { continue }
            guard segment.marker == 0xe2, payload.count > signature.count + 2, payload.starts(with: signature)
            else { throw FieldPhotoPipeline.Failure.validation }
            let numbers = payload.startIndex + signature.count
            index += 1
            if index == 1 { expectedCount = Int(payload[numbers + 1]) }
            guard Int(payload[numbers]) == index, Int(payload[numbers + 1]) == expectedCount
            else { throw FieldPhotoPipeline.Failure.validation }
            profile.append(contentsOf: payload.dropFirst(signature.count + 2))
        }
        guard index == expectedCount, !profile.isEmpty else { return nil }
        return profile
    }
}

private enum HEICColorProfile {
    private struct Box {
        let type: String
        let range: Range<Int>
        let body: Range<Int>
    }

    private struct Layout {
        let meta: Box
        let properties: Box
        let container: Box
        let colors: [Box]
    }

    private static func boxes(_ bytes: Data, in region: Range<Int>) throws -> [Box] {
        var result: [Box] = []
        var offset = region.lowerBound
        while offset < region.upperBound {
            guard region.upperBound - offset >= 8 else { throw FieldPhotoPipeline.Failure.validation }
            let shortLength = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | UInt64($1) }
            let headerLength = shortLength == 1 ? 16 : 8
            guard region.upperBound - offset >= headerLength else { throw FieldPhotoPipeline.Failure.validation }
            let length = shortLength == 1
                ? bytes[(offset + 8)..<(offset + 16)].reduce(0) { ($0 << 8) | UInt64($1) }
                : shortLength
            guard length >= headerLength, length <= region.upperBound - offset else {
                throw FieldPhotoPipeline.Failure.validation
            }
            let end = offset + Int(length)
            let type = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            result.append(Box(type: type, range: offset..<end, body: (offset + headerLength)..<end))
            offset = end
        }
        return result
    }

    private static func layout(_ data: Data) throws -> Layout {
        guard let meta = try boxes(data, in: 0..<data.count).first(where: { $0.type == "meta" }),
              meta.body.count >= 4,
              let properties = try boxes(data, in: (meta.body.lowerBound + 4)..<meta.body.upperBound)
                .first(where: { $0.type == "iprp" }),
              let container = try boxes(data, in: properties.body).first(where: { $0.type == "ipco" })
        else { throw FieldPhotoPipeline.Failure.validation }
        let colors = try boxes(data, in: container.body).filter { $0.type == "colr" }
        guard !colors.isEmpty else { throw FieldPhotoPipeline.Failure.validation }
        return Layout(meta: meta, properties: properties, container: container, colors: colors)
    }

    private static func box(_ type: String, body: Data) -> Data {
        let size = UInt32(body.count + 8).bigEndian
        var result = withUnsafeBytes(of: size) { Data($0) }
        result.append(contentsOf: type.utf8)
        result.append(body)
        return result
    }

    private static func replace(_ child: Box, with replacement: Data, inside parent: Box, data: Data) -> Data {
        var body = Data(data[parent.body.lowerBound..<child.range.lowerBound])
        body.append(replacement)
        body.append(contentsOf: data[child.range.upperBound..<parent.body.upperBound])
        return box(parent.type, body: body)
    }

    static func embed(_ profile: Data, in data: Data) throws -> Data {
        let layout = try layout(data)
        if try self.profile(in: data) == profile { return data }
        var color = Data("prof".utf8)
        color.append(profile)
        let replacement = box("colr", body: color)
        var properties = Data()
        var offset = layout.container.body.lowerBound
        for old in layout.colors {
            properties.append(contentsOf: data[offset..<old.range.lowerBound])
            properties.append(replacement)
            offset = old.range.upperBound
        }
        properties.append(contentsOf: data[offset..<layout.container.body.upperBound])
        let container = box("ipco", body: properties)
        let iprp = replace(layout.container, with: container, inside: layout.properties, data: data)
        let meta = replace(layout.properties, with: iprp, inside: layout.meta, data: data)
        // Keep all ImageIO item offsets unchanged: relocate metadata after the media, and
        // replace its old byte range with an empty same-size box.
        let free = box("free", body: Data(count: layout.meta.range.count - 8))
        var result = data
        result.replaceSubrange(layout.meta.range, with: free)
        result.append(meta)
        return result
    }

    static func profile(in data: Data) throws -> Data? {
        let colors = try layout(data).colors
        for color in colors where color.body.count > 4 {
            let payload = data[color.body]
            if payload.starts(with: "prof".utf8) || payload.starts(with: "rICC".utf8) {
                return Data(payload.dropFirst(4))
            }
        }
        return nil
    }
}
