import CoreGraphics; import ImageIO; import Foundation; import UniformTypeIdentifiers
// Tonewell Field app icon: a focus-yellow viewfinder frames a person whose face is hidden under a cover
// made of square blocks (the app burns covers in on a block grid). Three variants for iOS:
//   any    - dark room background,
//   dark   - transparent background (iOS draws its own dark backing),
//   tinted - greyscale on transparent (iOS tints it).
// usage: swift make_icon.swift <out-dir>

let size = 1024
let s = CGFloat(size)
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let yellow = CGColor(red: 1.0, green: 0.84, blue: 0.04, alpha: 1)

enum Variant { case any, dark, tinted }

func draw(_ v: Variant) -> CGImage {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setShouldAntialias(true); ctx.interpolationQuality = .high
    let accent = v == .tinted ? CGColor(gray: 1, alpha: 1) : yellow
    let figure = v == .tinted ? CGColor(gray: 0.62, alpha: 1) : CGColor(red: 0.86, green: 0.86, blue: 0.88, alpha: 1)

    if v == .any {
        // dark room: near black with a faint lift towards the top
        let g = CGGradient(colorsSpace: space, colors: [CGColor(red: 0.105, green: 0.105, blue: 0.115, alpha: 1),
                                                         CGColor(red: 0.055, green: 0.055, blue: 0.06, alpha: 1)] as CFArray,
                           locations: [0, 1])!
        ctx.drawLinearGradient(g, start: CGPoint(x: s/2, y: s), end: CGPoint(x: s/2, y: 0), options: [])
    }

    // person: shoulders running off the bottom edge, and the head
    ctx.setFillColor(figure)
    ctx.addPath(CGPath(roundedRect: CGRect(x: s * 0.175, y: -s * 0.30, width: s * 0.65, height: s * 0.715), cornerWidth: s * 0.30, cornerHeight: s * 0.24, transform: nil)); ctx.fillPath()
    ctx.fillEllipse(in: CGRect(x: s * 0.385, y: s * 0.475, width: s * 0.23, height: s * 0.29)) // head: the top shows above the cover

    // viewfinder corners
    let inset = s * 0.17, len = s * 0.15, w = s * 0.042
    ctx.setStrokeColor(accent); ctx.setLineWidth(w); ctx.setLineCap(.round); ctx.setLineJoin(.round)
    let a = inset, b = s - inset
    for (x, y, dx, dy) in [(a, a, 1.0, 1.0), (b, a, -1.0, 1.0), (a, b, 1.0, -1.0), (b, b, -1.0, -1.0)] as [(CGFloat, CGFloat, CGFloat, CGFloat)] {
        ctx.move(to: CGPoint(x: x, y: y + dy * len)); ctx.addLine(to: CGPoint(x: x, y: y)); ctx.addLine(to: CGPoint(x: x + dx * len, y: y))
    }
    ctx.strokePath()

    // the cover: a 3 x 3 grid of blocks over the face, with hairline gaps
    let cover = CGRect(x: s * 0.365, y: s * 0.455, width: s * 0.27, height: s * 0.24)
    if v != .tinted {
        // a thin dark rim so the cover reads against the light figure
        ctx.setFillColor(CGColor(red: 0.07, green: 0.07, blue: 0.075, alpha: 1))
        ctx.fill(cover.insetBy(dx: -s * 0.016, dy: -s * 0.016))
    } else {
        ctx.setBlendMode(.clear); ctx.fill(cover.insetBy(dx: -s * 0.016, dy: -s * 0.016)); ctx.setBlendMode(.normal)
    }
    let gap = s * 0.006, cell = (cover.width - 2 * gap) / 3
    ctx.setFillColor(accent)
    for i in 0..<3 { for j in 0..<3 {
        ctx.fill(CGRect(x: cover.minX + CGFloat(i) * (cell + gap), y: cover.minY + CGFloat(j) * (cell + gap), width: cell, height: cell))
    } }
    return ctx.makeImage()!
}

func write(_ image: CGImage, _ name: String, opaque: Bool) {
    var img = image
    if opaque { // App Store icons must have no alpha channel
        let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        c.draw(image, in: CGRect(x: 0, y: 0, width: s, height: s)); img = c.makeImage()!
    }
    let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(name) as CFURL
    let dest = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, img, nil); CGImageDestinationFinalize(dest)
}

write(draw(.any), "icon-1024.png", opaque: true)
write(draw(.dark), "icon-dark-1024.png", opaque: false)
write(draw(.tinted), "icon-tinted-1024.png", opaque: false)
