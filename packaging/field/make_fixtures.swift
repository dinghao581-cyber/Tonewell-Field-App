import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum FixtureError: Error { case arguments, read, render, write }

let arguments = CommandLine.arguments
guard arguments.count == 4 else { throw FixtureError.arguments }
let groupURL = URL(fileURLWithPath: arguments[1])
let familyURL = URL(fileURLWithPath: arguments[2])
let output = URL(fileURLWithPath: arguments[3], isDirectory: true)
let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
let context = CIContext(options: [.cacheIntermediates: false])

func read(_ url: URL) throws -> CIImage {
    guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
        throw FixtureError.read
    }
    return image
}

func write(_ image: CIImage, _ name: String, type: UTType, properties: [CFString: Any] = [:]) throws {
    guard let bitmap = context.createCGImage(image, from: image.extent.integral, format: .RGBA8, colorSpace: colorSpace) else {
        throw FixtureError.render
    }
    let url = output.appendingPathComponent(name)
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
        throw FixtureError.write
    }
    CGImageDestinationAddImage(destination, bitmap, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw FixtureError.write }
}

func writeOrientations(_ image: CIImage, name: String, width: CGFloat = 1800) throws {
    let scale = width / image.extent.width
    let reduced = image.transformed(by: .init(scaleX: scale, y: scale))
    for (orientation, inverse) in [(1, 1), (3, 3), (6, 8), (8, 6)] {
        try write(reduced.oriented(forExifOrientation: Int32(inverse)), "\(name)-\(orientation).jpg", type: .jpeg,
                  properties: [
                      kCGImagePropertyOrientation: orientation,
                      kCGImageDestinationLossyCompressionQuality: 1.0,
                      kCGImageDestinationEmbedThumbnail: true,
                      kCGImagePropertyGPSDictionary: [
                          kCGImagePropertyGPSLatitude: 33.0, kCGImagePropertyGPSLatitudeRef: "S",
                          kCGImagePropertyGPSLongitude: 151.0, kCGImagePropertyGPSLongitudeRef: "E"
                      ],
                      kCGImagePropertyTIFFDictionary: [
                          kCGImagePropertyTIFFArtist: "Field test author", kCGImagePropertyTIFFMake: "Field test camera"
                      ],
                      kCGImagePropertyExifDictionary: [
                          kCGImagePropertyExifUserComment: "Field test owner",
                          kCGImagePropertyExifMakerNote: Data([1, 2, 3, 4]),
                          kCGImagePropertyExifCameraOwnerName: "Field test owner",
                          kCGImagePropertyExifBodySerialNumber: "FIELD-TEST-BODY",
                          kCGImagePropertyExifLensSerialNumber: "FIELD-TEST-LENS"
                      ],
                      kCGImagePropertyExifAuxDictionary: [
                          kCGImagePropertyExifAuxOwnerName: "Field test owner",
                          kCGImagePropertyExifAuxSerialNumber: "FIELD-TEST-BODY",
                          kCGImagePropertyExifAuxLensSerialNumber: "FIELD-TEST-LENS"
                      ],
                      kCGImagePropertyIPTCDictionary: [
                          kCGImagePropertyIPTCCity: "Field test city", kCGImagePropertyIPTCSubLocation: "Field test location"
                      ]
                  ])
    }
}

let group = try read(groupURL)
let family = try read(familyURL)
try writeOrientations(group, name: "group6")
try writeOrientations(group, name: "group6-full", width: 3840)
try writeOrientations(family, name: "family4")

// Install a known edit-history property independently of ImageIO's JPEG property writer.
let tagged = output.appendingPathComponent("group6-1.jpg")
let jpeg = try Data(contentsOf: tagged)
let xmp = """
<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
<rdf:Description rdf:about="" xmlns:xmpMM="http://ns.adobe.com/xap/1.0/mm/" xmlns:stEvt="http://ns.adobe.com/xap/1.0/sType/ResourceEvent#">
<xmpMM:History><rdf:Seq><rdf:li rdf:parseType="Resource"><stEvt:action>saved</stEvt:action></rdf:li></rdf:Seq></xmpMM:History>
</rdf:Description></rdf:RDF></x:xmpmeta>
"""
let payload = Data("http://ns.adobe.com/xap/1.0/\0".utf8) + Data(xmp.utf8)
let length = payload.count + 2
var enriched = Data(jpeg.prefix(2))
enriched.append(contentsOf: [0xff, 0xe1, UInt8(length >> 8), UInt8(length & 0xff)])
enriched.append(payload)
enriched.append(jpeg.dropFirst(2))
try enriched.write(to: tagged)

let small = family.transformed(by: .init(scaleX: 1000 / family.extent.width, y: 1000 / family.extent.width))
try write(small, "input.png", type: .png)

let frame = CGRect(x: 0, y: 0, width: 8000, height: 6000)
let factor = max(frame.width / family.extent.width, frame.height / family.extent.height)
let large = family.transformed(by: .init(scaleX: factor, y: factor))
let centered = large.transformed(by: .init(translationX: frame.midX - large.extent.midX,
                                            y: frame.midY - large.extent.midY))
try write(centered.cropped(to: frame), "benchmark-48mp.heic", type: .heic,
          properties: [kCGImageDestinationLossyCompressionQuality: 0.9])


let cell = CGSize(width: frame.width / 3, height: frame.height / 3)
let crowdScale = min(cell.width / group.extent.width, cell.height / group.extent.height)
let personGroup = group.transformed(by: .init(scaleX: crowdScale, y: crowdScale))
var crowd = CIImage(color: .black).cropped(to: frame)
for row in 0..<3 {
    for column in 0..<3 {
        let x = (CGFloat(column) + 0.5) * cell.width - personGroup.extent.midX
        let y = (CGFloat(row) + 0.5) * cell.height - personGroup.extent.midY
        crowd = personGroup.transformed(by: .init(translationX: x, y: y)).composited(over: crowd)
    }
}
try write(crowd.cropped(to: frame), "crowd-48mp.heic", type: .heic,
          properties: [kCGImageDestinationLossyCompressionQuality: 0.9])

// One copy at the same scale each person occupies on the 4096-pixel scan raster.
let scanScale = 4096 / frame.width
let singleFrame = CGRect(x: 0, y: 0, width: (cell.width * scanScale).rounded(), height: (cell.height * scanScale).rounded())
let single = group.transformed(by: .init(scaleX: singleFrame.width / group.extent.width,
                                         y: singleFrame.height / group.extent.height))
try write(single.cropped(to: singleFrame), "crowd-single.heic", type: .heic,
          properties: [kCGImageDestinationLossyCompressionQuality: 0.9])
