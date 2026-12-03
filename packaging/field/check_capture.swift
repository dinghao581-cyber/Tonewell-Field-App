import Darwin
import Foundation
import ImageIO

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("FAIL \(message)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 2,
      let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: CommandLine.arguments[1]) as CFURL, nil),
      let screenshot = CGImageSourceCreateImageAtIndex(source, 0, nil),
      screenshot.width == 2420, screenshot.height == 1668
else { fail("missing or invalid iPad system screenshot") }

// The status bar and home indicator belong to iPadOS. Inspect the app content in between.
let margin = screenshot.height / 16
guard let body = screenshot.cropping(to: CGRect(x: 16, y: margin,
                                               width: screenshot.width - 32, height: screenshot.height - 2 * margin))
else { fail("cannot extract system screenshot pixels") }
let width = body.width
let height = body.height
var pixels = [UInt8](repeating: 0, count: width * height * 4)
let drawn = pixels.withUnsafeMutableBytes { buffer in
    guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return false }
    context.draw(body, in: CGRect(x: 0, y: 0, width: width, height: height))
    return true
}
guard drawn && stride(from: 0, to: pixels.count, by: 4).allSatisfy({
    pixels[$0] <= 1 && pixels[$0 + 1] <= 1 && pixels[$0 + 2] <= 1
}) else { fail("iPad system screenshot contains visible key-screen pixels") }
print("PASS iPad native screenshot app area is black (\(width * height) pixels)")
