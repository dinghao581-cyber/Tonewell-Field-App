import CoreImage
import simd
import CoreML
import Foundation
import ImageIO
import Vision
#if TONEWELL_FIELD
import UniformTypeIdentifiers
#endif

// The same model can be resident for both photographs. Different models can still predict side by side.
extension MLModel {
    func predictOne(_ input: MLFeatureProvider) throws -> MLFeatureProvider {
        objc_sync_enter(self); defer { objc_sync_exit(self) }
        return try prediction(from: input)
    }
}

#if !TONEWELL_FIELD
/// One look the model can make. "none" = the neutral render.
struct Look: Identifiable, Hashable {
    static func == (a: Look, b: Look) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
    let id: String
    let title: String
    let note: String
    let style: Int?            // the model's expert style (0 = a, 1 = b, 2 = c)
    var grade: (Double, Double, Double, Double) = (0, 0, 0, 0)   // the look's own split toning: shadow hue/strength, highlight hue/strength (0…1)
    var extra: String? = nil     // the Mac's d/e/f: look a plus a colour table fitted on the Mac app's renders (looks/*.cube.bin)
    static var all: [Look] { perLanguage("looks") { [      // the Mac's order and words (plugin Config.lua cards)
        Look(id: "none", title: tr("look.none.title"), note: tr("look.none.note"), style: nil),
        Look(id: "d", title: tr("look.d.title"), note: tr("look.d.note"), style: 0, extra: "d"),
        Look(id: "a", title: tr("look.a.title"), note: tr("look.a.note"), style: 0),
        Look(id: "e", title: tr("look.e.title"), note: tr("look.e.note"), style: 0, grade: (34, 0.12, 212, 0.18), extra: "e"),   // styles.json e extra: strength = saturation × 2
        Look(id: "b", title: tr("look.b.title"), note: tr("look.b.note"), style: 1),
        Look(id: "c", title: tr("look.c.title"), note: tr("look.c.note"), style: 2),
        Look(id: "f", title: tr("look.f.title"), note: tr("look.f.note"), style: 0, grade: (195, 0.35, 45, 0.30), extra: "f"),
        // iPad-only, by recipe on top of a (ipad/scripts/make_extra_luts.py; user 2026-11-15)
        Look(id: "j", title: tr("look.j.title"), note: tr("look.j.note"), style: 0, extra: "j"),
        Look(id: "v", title: tr("look.v.title"), note: tr("look.v.note"), style: 0, extra: "v"),
        Look(id: "m", title: tr("look.m.title"), note: tr("look.m.note"), style: 0, extra: "m"),
    ] } }
}

#endif

/// Small corrections, -2 … 2 each: 暗/亮, 冷/暖, 淡/浓. Same meaning as the Mac app's five steps, but stepless.
struct Tweak: Equatable, Hashable {
    var bright = 0.0, warm = 0.0, rich = 0.0     // stepless (user: "滑块给我做无极的")
    var tint = 0.0, contrast = 0.0, highlights = 0.0, shadows = 0.0   // 绿/粉, 柔/硬, 压/提, 暗/亮 (user: "调色白平衡之类的")
    #if !TONEWELL_FIELD
    var skin: SkinPlan? = nil                    // 保留本色 (SkinKeep): this photo's plan for this look, after the tweaks
    var skinMask: SkinOnly.Mask? = nil           // 橙黄只落皮肤 (SkinOnly): where the look's own orange / yellow treatment stays
    var extra: String? = nil                     // the look's own colour table (Look.extra), applied before these
    #endif
    /// 分区调色 (colour wheels, docs/design/DESIGN.md §7 色盘): hue in degrees, strength 0…1 (shown 0…100)
    var shadowHue = 0.0, shadowSat = 0.0, highlightHue = 0.0, highlightSat = 0.0
    /// where those wheels start: the look's own split toning (DESIGN.md §7 起点和回默认); only the difference is added
    var shadowBaseHue = 0.0, shadowBaseSat = 0.0, highlightBaseHue = 0.0, highlightBaseSat = 0.0
    var shadowMoved: Bool { shadowSat != shadowBaseSat || (shadowSat > 0 && shadowHue != shadowBaseHue) }
    var highlightMoved: Bool { highlightSat != highlightBaseSat || (highlightSat > 0 && highlightHue != highlightBaseHue) }
    var isZero: Bool { bright == 0 && warm == 0 && rich == 0 && tint == 0 && contrast == 0 && highlights == 0 && shadows == 0 && !shadowMoved && !highlightMoved }
    #if !TONEWELL_FIELD
    /// The shadow and highlight wheels put at a look's own split toning (untouched wheels follow the look).
    func starting(at look: Look?) -> Tweak {
        var t = self
        let g = look?.grade ?? (0, 0, 0, 0)
        let sMoved = shadowMoved, hMoved = highlightMoved
        (t.shadowBaseHue, t.shadowBaseSat, t.highlightBaseHue, t.highlightBaseSat) = g
        if !sMoved { t.shadowHue = g.0; t.shadowSat = g.1 }
        if !hMoved { t.highlightHue = g.2; t.highlightSat = g.3 }
        return t
    }
    /// Everything back to as the look made it (the wheels to the look's own values).
    var reset: Tweak {
        var t = Tweak()
        (t.shadowBaseHue, t.shadowBaseSat, t.highlightBaseHue, t.highlightBaseSat) = (shadowBaseHue, shadowBaseSat, highlightBaseHue, highlightBaseSat)
        (t.shadowHue, t.shadowSat, t.highlightHue, t.highlightSat) = (shadowBaseHue, shadowBaseSat, highlightBaseHue, highlightBaseSat)
        return t
    }

    var key: String { "\(bright),\(warm),\(rich),\(tint),\(contrast),\(highlights),\(shadows),\(shadowHue),\(shadowSat),\(highlightHue),\(highlightSat)" }
    #endif
}

#if !TONEWELL_FIELD
/// Retouching for one photo: its faces, what the blemish model proposes (in the rendered picture's pixels), the level.
struct BeautyJob {
    var faces: [Face]
    var edits: [CIImage?]
    var level: BeautyLevel
    var amount: Float = 1            // the strength slider (BeautyLevel.strength k)
    var mix = BeautyMix()            // per-item multipliers (the parameter panel); default = the level as it is
    var memo: BeautyMemo? = nil      // measurements kept between renders of this photo and look
    var fullWidth: CGFloat = 0       // width of the full-size picture (0: the rendered one)
    var shape: ShapePlan? = nil      // 塑形 (Shaping.swift): applied last, any size
    var evenLight = false            // 匀光: before the retouching, as on the Mac
    var perFace: [FaceSet?] = []     // faces whose person has settings of their own
    var drafting = false             // a frame of a drag (LivePreview): nothing is judged anew
    var sourceKey = ""               // says what the picture going into the retouching is (tone, even light): the guard's kept "before" follows it
    var draftBase: CIImage? = nil    // a drag's frame: the finished picture the faces are laid back into (linear)
    var prepareBody = false          // (the drafts made while the hand rests, 0.3.4) also work out the body's parts a frame would need
    var guardFrom = ""               // (a live stage) the exact picture's sourceKey: its guard verdict for the same settings is taken as it is
    /// The retouching with the items done on request left out.
    var withoutExtras: BeautyJob {
        var j = self; j.mix = mix.withoutExtras
        j.perFace = perFace.map { $0.map { FaceSet(level: $0.level, amount: $0.amount, mix: $0.mix.withoutExtras) } }
        return j
    }
    var extrasAsked: Bool { mix.hasExtras || perFace.contains { $0?.mix.hasExtras == true } }
    var anyOwn: Bool { perFace.contains { $0 != nil } }
}

#endif

/// What the model said about one photo and one style: a 33³ colour table and the local tone gains.
struct Grade {
    let cube: Data        // RGBA float, red fastest (CIColorCube order)
    let shadows: Float    // ks
    let highlights: Float // kh
    #if !TONEWELL_FIELD
    var flat: Data? = nil // the same table without its own orange / yellow treatment (SkinOnly; only while it is on)
    #endif
}

enum EngineError: LocalizedError {
    #if TONEWELL_FIELD
    case unreadable
    #else
    case unreadable(String)
    var errorDescription: String? {
        switch self { case .unreadable(let n): return tr("engine.err.open_failed", ["name": n]) }
    }
    #endif
}

/// Decoding, the tone model and rendering. Everything is Core Image + Core ML: no Lightroom, no network.
final class Engine: @unchecked Sendable {
    static let shared = Engine()
    let context: CIContext
    let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
    #if TONEWELL_FIELD
    // First covered preview must not wait for the tone model to load.
    private static let bundledModel: MLModel? = {
        let config = MLModelConfiguration()
        config.computeUnits = Sim.units(.all)
        guard let url = Bundle.main.url(forResource: "LUTNet2", withExtension: "mlmodelc") else { return nil }
        return try? MLModel(contentsOf: url, configuration: config)
    }()
    private var model: MLModel? { Self.bundledModel }
    #else
    private let model: MLModel?
    private let rawLock = NSLock()
    private var rawChosen: [URL: CIRAWDecoderVersion] = [:]
    static let bright: Float = -0.22
    #endif
    static let D = 33

    private init() {
        context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                                      .cacheIntermediates: false].merging(MemoryRoom.ci) { a, _ in a })
        #if !TONEWELL_FIELD
        let config = MLModelConfiguration(); config.computeUnits = Sim.units(.all)
        if let url = ModelStore.url("LUTNet2") {      // an update in the container wins (Updater.swift)
            model = try? MLModel(contentsOf: url, configuration: config)
        } else { model = nil }
        #endif
    }

    #if !TONEWELL_FIELD
    var modelReady: Bool { model != nil }
    #endif

    // MARK: decoding

    #if TONEWELL_FIELD
    /// Reads the in-memory import. No provider URL, file name or per-photo cache is kept.
    func decode(_ data: Data, maxSide: CGFloat?, typeHint: UTType? = nil) throws -> CIImage {
        let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        let type = source.flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
        if type == .tiff || type?.conforms(to: .rawImage) == true ||
            (type == nil && typeHint?.conforms(to: .rawImage) == true) {
            // Some TIFF-based RAW formats look like an embedded TIFF preview to
            // ImageIO when opened from bytes. Supply the camera's UTI to Core Image.
            let hinted = [typeHint, type].compactMap { $0 }.filter { $0.conforms(to: .rawImage) }
            let candidates = hinted + ["arw", "nef", "cr2", "dng"].compactMap { UTType(filenameExtension: $0) }
            for candidate in candidates {
                guard let filter = CIRAWFilter(imageData: data, identifierHint: candidate.identifier),
                      filter.supportedDecoderVersions.contains(where: { $0 != .none }) else { continue }
                let version = firstWithPicture(filter, skipping: []) { v in
                    guard let probe = CIRAWFilter(imageData: data, identifierHint: candidate.identifier) else { return false }
                    return rawHasPicture(probe, v)
                } ?? rawPreferred(filter)
                if let version { filter.decoderVersion = version }
                if let image = scaledDecode(filter, maxSide: maxSide, isRAW: { true }) { return image }
            }
            throw EngineError.unreadable
        }
        guard let source else { throw EngineError.unreadable }
        if let maxSide {
            // Force a new thumbnail from the primary pixels, never an embedded one.
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxSide,
                kCGImageSourceShouldCacheImmediately: true
            ]
            if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source),
                                                                  options as CFDictionary) {
                return CIImage(cgImage: thumbnail)
            }
        }
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true])
        else { throw EngineError.unreadable }
        return scaledDecode(image, maxSide: maxSide)
    }
    #else
    /// The picture as Lightroom would show it before any edit: RAW through Apple's newest decoder (RAW 9: AI
    /// demosaic + denoise), anything else as it is. `maxSide` = nil for full size.
    func decode(_ url: URL, maxSide: CGFloat?) throws -> CIImage {
        if let raw = CIRAWFilter(imageURL: url), !raw.supportedDecoderVersions.isEmpty {
            if let version = rawVersion(url) { raw.decoderVersion = version }
            if let image = scaledDecode(raw, maxSide: maxSide, isRAW: { Denoise.isRAW(url) }) { return image }
        }
        guard let img = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
            throw EngineError.unreadable(url.lastPathComponent)
        }
        return scaledDecode(img, maxSide: maxSide)
    }
    #endif

    private func scaledDecode(_ raw: CIRAWFilter, maxSide: CGFloat?, isRAW: () -> Bool) -> CIImage? {
        let native = raw.nativeSize
        #if targetEnvironment(simulator)
        // the simulator's RAW decoder reports a scaled size but draws the picture unscaled (a corner of it): decode whole,
        // then scale (promotional pictures only; devices and Macs decode as below)
        if let side = maxSide, max(native.width, native.height) > side, let full = raw.outputImage {
            let s = side / max(full.extent.width, full.extent.height)
            let small = full.samplingLinear().transformed(by: CGAffineTransform(scaleX: s, y: s))
            let r = CGRect(x: small.extent.minX.rounded(.up), y: small.extent.minY.rounded(.up), width: small.extent.width.rounded(.down) - 1, height: small.extent.height.rounded(.down) - 1)
            let img = small.cropped(to: r)
            return img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        }
        #endif
        if let side = maxSide, max(native.width, native.height) > side {
            raw.scaleFactor = Float(side / max(native.width, native.height))
        }
        if var img = raw.outputImage {
            // a scaled decode's last column (right) and last row (bottom, the low y here) are not whole pixels: the size is
            // fractional (4016 × 0.266 = 1068.1) and rounded out, and with an odd original width the last column is
            // garbage even at a whole size (decoder edge). Up to 47 levels off on screen (--edgecheck). One pixel less
            // at those two edges; the full-size decode used for saving is whole and untouched.
            let e = img.extent
            if raw.scaleFactor < 1 {
                let s = CGFloat(raw.scaleFactor)
                // nativeSize is the sensor's: a photo shot upright comes out turned, its sides swapped
                let turned = (e.width > e.height) != (native.width > native.height)
                let sw = (turned ? native.height : native.width) * s, sh = (turned ? native.width : native.height) * s
                let w = min(e.width, (sw - 0.01).rounded(.up) - 1), h = min(e.height, (sh - 0.01).rounded(.up) - 1)
                if isRAW() {
                    // a camera RAW: which side is bad follows how the camera was held, so one pixel goes on all four
                    let r = e.insetBy(dx: 1, dy: 1).integral
                    img = img.cropped(to: r).transformed(by: CGAffineTransform(translationX: e.minX - r.minX, y: e.minY - r.minY))
                } else {
                    img = img.cropped(to: CGRect(x: e.minX, y: e.maxY - h, width: w, height: h))
                }
            }
            // origin at (0, 0) like every other picture: the cut above left a scaled JPEG / HEIC at y = 1, while face
            // geometry and the shaping warp count from 0 (faces one row low, shaping lost the top row; fixed in 0.3.1)
            return img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        }
        return nil
    }

    private func scaledDecode(_ image: CIImage, maxSide: CGFloat?) -> CIImage {
        var img = image
        if let side = maxSide, max(img.extent.width, img.extent.height) > side {
            let s = side / max(img.extent.width, img.extent.height)
            // whole pixels only: the scaled size is fractional (4016 × 0.266 = 1068.1), and Core Image rounds the extent
            // out, so the last column or row was a partly covered pixel - garbage on screen (an odd-width preview). The
            // edge is clamped before scaling (the kernel reads past it) and the result cut to the whole pixels.
            let e0 = img.extent
            img = img.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: s, kCIInputAspectRatioKey: 1])
                .cropped(to: CGRect(x: (e0.minX * s).rounded(.up), y: (e0.minY * s).rounded(.up), width: (e0.width * s).rounded(.down), height: (e0.height * s).rounded(.down)))
        }
        return img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
    }

    /// Which RAW decoder a file gets. A version name ending in ".dng" is the general DNG decoder; the others are made for the camera, and
    /// the two give different colours (a Leica M10-R turned red). The system's default says which kind suits the file:
    /// - default of the camera kind: the newest version of that kind;
    /// - default ".dng": the default itself (for an iPhone DNG 9.dng is far brighter and bluer than what the system shows).
    /// iPadOS offers version 9 for some Sony files (7952 x 5304) that the Mac reads only with 6 and 7, and it returns plain white. A newest
    /// version more than one step ahead of the default is tried first (testing costs most of a second on a large file); `dropRawVersion` catches the rest.
    private func rawPreferred(_ f: CIRAWFilter) -> CIRAWDecoderVersion? {
        let d = f.decoderVersion
        if d.rawValue.hasSuffix(".dng") { return d }
        return f.supportedDecoderVersions.last { !$0.rawValue.hasSuffix(".dng") } ?? d
    }
    #if !TONEWELL_FIELD
    private func rawVersion(_ url: URL) -> CIRAWDecoderVersion? {
        rawLock.lock(); let known = rawChosen[url]; rawLock.unlock()
        if let known { return known }
        guard let f = CIRAWFilter(imageURL: url), !f.supportedDecoderVersions.isEmpty, let wanted = rawPreferred(f) else { return nil }
        var chosen = wanted
        if let a = Int(wanted.rawValue), let b = Int(f.decoderVersion.rawValue), a - b > 1 { chosen = firstWithPicture(url, f, skipping: []) ?? wanted }
        rawLock.lock(); rawChosen[url] = chosen; rawLock.unlock()
        return chosen
    }
    private func firstWithPicture(_ url: URL, _ f: CIRAWFilter, skipping bad: [CIRAWDecoderVersion]) -> CIRAWDecoderVersion? {
        firstWithPicture(f, skipping: bad) { v in
            guard let probe = CIRAWFilter(imageURL: url) else { return false }
            return rawHasPicture(probe, v)
        }
    }
    #if TESTHOOKS
    func rawVersionName(_ url: URL) -> String { rawVersion(url)?.rawValue ?? "-" }
    #endif
    /// The picture decoded for a RAW came out blank: another decoder from now on. True when there is one.
    func dropRawVersion(_ url: URL) -> Bool {
        rawLock.lock(); let used = rawChosen[url]; rawLock.unlock()
        guard let used, let f = CIRAWFilter(imageURL: url), let v = firstWithPicture(url, f, skipping: [used]) else { return false }
        rawLock.lock(); rawChosen[url] = v; rawLock.unlock()
        return true
    }
    #endif
    /// All one colour (white, black or anything else): looked at on a 32 x 32 copy.
    static func isBlank(_ cg: CGImage) -> Bool {
        let n = 32
        var p = [UInt8](repeating: 0, count: n * n * 4)
        guard let c = CGContext(data: &p, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        c.interpolationQuality = .low; c.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        var low = 255, high = 0
        for i in 0..<(n * n) { let g = Int(p[i * 4 + 1]); low = min(low, g); high = max(high, g) }
        return high - low <= 2
    }
    /// The preferred version, the default, then the file's other versions: its own kind first, newest first.
    private func firstWithPicture(_ f: CIRAWFilter, skipping bad: [CIRAWDecoderVersion],
                                  check: (CIRAWDecoderVersion) -> Bool) -> CIRAWDecoderVersion? {
        let dng = f.decoderVersion.rawValue.hasSuffix(".dng"), all = Array(f.supportedDecoderVersions.reversed())
        let order = [rawPreferred(f), f.decoderVersion].compactMap { $0 } + all.filter { $0.rawValue.hasSuffix(".dng") == dng } + all.filter { $0.rawValue.hasSuffix(".dng") != dng }
        return order.first { !bad.contains($0) && check($0) }
    }

    private func rawHasPicture(_ r: CIRAWFilter, _ v: CIRAWDecoderVersion) -> Bool {
        r.decoderVersion = v; r.isDraftModeEnabled = true       // quick: only "is there a picture" is asked
        r.scaleFactor = Float(min(1, 256 / max(r.nativeSize.width, r.nativeSize.height)))
        guard let o = r.outputImage else { return false }
        let e = o.extent, n = 32
        let t = o.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY).concatenating(CGAffineTransform(scaleX: CGFloat(n) / e.width, y: CGFloat(n) / e.height)))
        var p = [UInt8](repeating: 0, count: n * n * 4)
        context.render(t, toBitmap: &p, rowBytes: n * 4, bounds: CGRect(x: 0, y: 0, width: n, height: n), format: .RGBA8, colorSpace: srgb)
        var low = 255, high = 0
        for i in 0..<(n * n) { let g = Int(p[i * 4 + 1]); low = min(low, g); high = max(high, g) }
        return high - low > 2           // all white, all black or one flat colour is no picture
    }

    #if !TONEWELL_FIELD
    /// What a saved photo keeps of its original: when and how it was taken, where, and whose it is. No thumbnail, no maker notes; the
    /// pixels are already upright, so the orientation is 1. The same list on every platform.
    nonisolated static func exportMetadata(of url: URL) -> [String: Any] {
        let software = "Tonewell " + UpdateNotice.appVersion
        var tiff: [CFString: Any] = [kCGImagePropertyTIFFOrientation: 1, kCGImagePropertyTIFFSoftware: software]
        var out: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        if let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           let all = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            let t = all[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:], e = all[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            for k in [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel, kCGImagePropertyTIFFArtist, kCGImagePropertyTIFFCopyright] { if let v = t[k] { tiff[k] = v } }
            var exif: [CFString: Any] = [:]
            for k in [kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifDateTimeDigitized, kCGImagePropertyExifOffsetTimeOriginal, kCGImagePropertyExifOffsetTimeDigitized,
                      kCGImagePropertyExifSubsecTimeOriginal, kCGImagePropertyExifSubsecTimeDigitized, kCGImagePropertyExifLensMake, kCGImagePropertyExifLensModel,
                      kCGImagePropertyExifFocalLength, kCGImagePropertyExifFocalLenIn35mmFilm, kCGImagePropertyExifFNumber, kCGImagePropertyExifExposureTime,
                      kCGImagePropertyExifISOSpeedRatings, kCGImagePropertyExifExposureBiasValue, kCGImagePropertyExifFlash] { if let v = e[k] { exif[k] = v } }
            // many RAW files name the lens only here
            if exif[kCGImagePropertyExifLensModel] == nil, let aux = all[kCGImagePropertyExifAuxDictionary] as? [CFString: Any], let l = aux[kCGImagePropertyExifAuxLensModel] { exif[kCGImagePropertyExifLensModel] = l }
            if !exif.isEmpty { out[kCGImagePropertyExifDictionary] = exif }
            if let g = all[kCGImagePropertyGPSDictionary] { out[kCGImagePropertyGPSDictionary] = g }
        }
        out[kCGImagePropertyTIFFDictionary] = tiff
        return out as [String: Any]
    }

    /// Width of the full-size decode (cheap: nothing is decoded until rendered).
    func fullWidth(_ url: URL) -> CGFloat? { (try? decode(url, maxSide: nil))?.extent.width }

    #endif

    // MARK: the tone model

    /// Runs the model once per style on a 256×256 copy (sRGB-encoded values, like PPR10K's sources).
    /// The 256 x 256 copy the tone model sees: RGBA floats, sRGB-encoded, top row first. Worked out on the CPU, step by step as in
    /// docs/tonewell/TONE_INPUT.md, so that every platform gets the same numbers: a scaled image is sampled differently by the Mac's and
    /// the iPad's GPU, and the looks followed that (the iPad's came out up to 6 levels darker).
    func gradeInput(_ image: CIImage) -> [Float] {
        let e = image.extent, w = Int(e.width), h = Int(e.height)
        var full = [Float](repeating: 0, count: w * h * 4)
        full.withUnsafeMutableBytes { context.render(image, toBitmap: $0.baseAddress!, rowBytes: w * 16, bounds: CGRect(x: e.minX, y: e.minY, width: CGFloat(w), height: CGFloat(h)), format: .RGBAf, colorSpace: nil) }
        return Self.gradeCopy(full, w, h)
    }

    /// `src`: linear RGBA floats, top row first.
    static func gradeCopy(_ src: [Float], _ w: Int, _ h: Int, side n: Int = 256) -> [Float] {
        func curve(_ v: Float) -> Float { let x = max(v, 0); return x <= 0.0031308 ? 12.92 * x : 1.055 * powf(x, 1 / 2.4) - 0.055 }
        var sum = [Float](repeating: 0, count: n * n * 3), count = [Float](repeating: 0, count: n * n)
        for y in 0..<h {
            let row = (y * n / h) * n
            for x in 0..<w { let c = row + x * n / w, i = (y * w + x) * 4; for k in 0..<3 { sum[c * 3 + k] += src[i + k] }; count[c] += 1 }
        }
        var out = [Float](repeating: 1, count: n * n * 4)
        for c in 0..<(n * n) { for k in 0..<3 { out[c * 4 + k] = curve(sum[c * 3 + k] / max(count[c], 1)) } }
        return out
    }

    private func modelInput(_ image: CIImage) throws -> MLMultiArray {
        let n = 256
        let px = gradeInput(image)
        let input = try MLMultiArray(shape: [1, 3, NSNumber(value: n), NSNumber(value: n)], dataType: .float32)
        let ptr = input.dataPointer.assumingMemoryBound(to: Float.self)
        for y in 0..<n { for x in 0..<n { for c in 0..<3 {
            ptr[c * n * n + y * n + x] = min(max(px[(y * n + x) * 4 + c], 0), 1)
        } } }
        return input
    }

    private func prediction(_ model: MLModel, input: MLMultiArray, style: Int) throws -> (lut: [Float], tone: [Float])? {
        let st = try MLMultiArray(shape: [1], dataType: .int32); st[0] = NSNumber(value: style)
        let res = try model.predictOne(MLDictionaryFeatureProvider(dictionary: ["image": input, "style": st]))
        guard let lut = res.featureValue(for: "lut")?.multiArrayValue,
              let tone = res.featureValue(for: "tone")?.multiArrayValue else { return nil }
        return (MLShapedArray<Float>(converting: lut).scalars, MLShapedArray<Float>(converting: tone).scalars) // LUT: [c][b][g][r]
    }

    #if TONEWELL_FIELD
    func tonePrediction(for image: CIImage, style: Int) throws -> (lut: [Float], tone: [Float])? {
        guard let model else { return nil }
        return try prediction(model, input: modelInput(image), style: style)
    }
    #else
    func grades(for image: CIImage) throws -> [Int: Grade] {
        guard let model else { return [:] }
        let input = try modelInput(image)
        var out: [Int: Grade] = [:]
        for style in 0..<3 {
            guard let (l, t) = try prediction(model, input: input, style: style) else { continue }
            let D = Self.D, vol = D * D * D
            var cube = [Float](repeating: 1, count: vol * 4)
            for i in 0..<vol { for c in 0..<3 { cube[i * 4 + c] = min(max(l[c * vol + i], 0), 1) } }
            out[style] = Grade(cube: cube.withUnsafeBufferPointer { Data(buffer: $0) }, shadows: t[0], highlights: t[1],
                               flat: SkinOnly.on ? SkinOnly.flatten(cube, D)?.withUnsafeBufferPointer { Data(buffer: $0) } : nil)
        }
        return out
    }

    // MARK: rendering

    nonisolated static func warmKernels() { let all: [Any?] = [luminance, localTone, tweakGain, splitTone, contrast, grain]; _ = all.count }
    #endif

    private static let luminance = CIColorKernel(source:
        "kernel vec4 l(__sample i) { float m = (i.r + i.g + i.b) / 3.0; return vec4(m, m, m, 1.0); }")!
    private static let localTone = CIColorKernel(source: """
        kernel vec4 t(__sample i, __sample b, float ks, float kh) {
          float ws = pow(clamp(1.0 - b.r / 0.5, 0.0, 1.0), 2.0);
          float wh = pow(clamp((b.r - 0.5) / 0.5, 0.0, 1.0), 2.0);
          return vec4(clamp(i.rgb * exp(ks * ws + kh * wh), 0.0, 1.0), i.a);
        }
        """)!
    /// 暗/亮, 冷/暖, 淡/浓 in linear light; numbers fitted to Lightroom's renders (see the Mac app's Quick.swift).
    private static let tweakGain = CIColorKernel(source: """
        kernel vec4 g(__sample i, vec3 gain, float sat, vec3 m0, vec3 m1, vec3 m2) {
          vec3 c = max(i.rgb, 0.0) * gain;
          c = c + vec3(dot(m0, c), dot(m1, c), dot(m2, c));     // 绿粉: the channels moved into one another (a table)
          float y = dot(c, vec3(0.2126, 0.7152, 0.0722));
          return vec4(max(y + sat * (c - y), 0.0), i.a);
        }
        """)!
    /// 绿粉 per unit on linear sRGB, out = in + T x (table x in); rows give R, G, B (DESIGN.md §7, second version)
    private static let tintTable: [SIMD3<Float>] = [[0.0569, -0.0633, 0.0079], [-0.0236, 0.0646, -0.0435], [-0.0019, 0.0684, -0.0492]]
    /// 分区调色 (DESIGN.md §7, second version): each channel moves by shape(its own sRGB value) x factor, factor = table x
    /// the hue's pure colour x strength; rows give R, G, B
    private static let shadowTable: [SIMD3<Double>] = [[0.1148, -0.1184, -0.0127], [-0.0529, 0.049, -0.0017], [-0.029, -0.0831, 0.0996]]
    private static let highTable: [SIMD3<Double>] = [[0.106, -0.1039, -0.0093], [-0.0554, 0.0542, -0.0008], [-0.0278, -0.0866, 0.1183]]
    private static let splitTone = CIColorKernel(source: """
          float sh(float v) { float a = clamp(v, 0.0, 1.0) * 24.0; return 0.673*max(0.0,1.0-abs(a-0.0)) + 0.775*max(0.0,1.0-abs(a-1.0)) + 0.908*max(0.0,1.0-abs(a-2.0)) + 0.999*max(0.0,1.0-abs(a-3.0)) + 0.983*max(0.0,1.0-abs(a-4.0)) + 1.0*max(0.0,1.0-abs(a-5.0)) + 0.972*max(0.0,1.0-abs(a-6.0)) + 0.898*max(0.0,1.0-abs(a-7.0)) + 0.793*max(0.0,1.0-abs(a-8.0)) + 0.694*max(0.0,1.0-abs(a-9.0)) + 0.59*max(0.0,1.0-abs(a-10.0)) + 0.501*max(0.0,1.0-abs(a-11.0)) + 0.426*max(0.0,1.0-abs(a-12.0)) + 0.365*max(0.0,1.0-abs(a-13.0)) + 0.315*max(0.0,1.0-abs(a-14.0)) + 0.275*max(0.0,1.0-abs(a-15.0)) + 0.24*max(0.0,1.0-abs(a-16.0)) + 0.204*max(0.0,1.0-abs(a-17.0)) + 0.17*max(0.0,1.0-abs(a-18.0)) + 0.135*max(0.0,1.0-abs(a-19.0)) + 0.104*max(0.0,1.0-abs(a-20.0)) + 0.076*max(0.0,1.0-abs(a-21.0)) + 0.051*max(0.0,1.0-abs(a-22.0)) + 0.025*max(0.0,1.0-abs(a-23.0)) + 0.01*max(0.0,1.0-abs(a-24.0)); }
          float hi(float v) { float a = clamp(v, 0.0, 1.0) * 24.0; return 0.01*max(0.0,1.0-abs(a-0.0)) + 0.011*max(0.0,1.0-abs(a-1.0)) + 0.014*max(0.0,1.0-abs(a-2.0)) + 0.022*max(0.0,1.0-abs(a-3.0)) + 0.03*max(0.0,1.0-abs(a-4.0)) + 0.051*max(0.0,1.0-abs(a-5.0)) + 0.081*max(0.0,1.0-abs(a-6.0)) + 0.111*max(0.0,1.0-abs(a-7.0)) + 0.139*max(0.0,1.0-abs(a-8.0)) + 0.177*max(0.0,1.0-abs(a-9.0)) + 0.221*max(0.0,1.0-abs(a-10.0)) + 0.258*max(0.0,1.0-abs(a-11.0)) + 0.306*max(0.0,1.0-abs(a-12.0)) + 0.377*max(0.0,1.0-abs(a-13.0)) + 0.457*max(0.0,1.0-abs(a-14.0)) + 0.551*max(0.0,1.0-abs(a-15.0)) + 0.649*max(0.0,1.0-abs(a-16.0)) + 0.759*max(0.0,1.0-abs(a-17.0)) + 0.856*max(0.0,1.0-abs(a-18.0)) + 0.953*max(0.0,1.0-abs(a-19.0)) + 1.0*max(0.0,1.0-abs(a-20.0)) + 0.972*max(0.0,1.0-abs(a-21.0)) + 0.867*max(0.0,1.0-abs(a-22.0)) + 0.611*max(0.0,1.0-abs(a-23.0)) + 0.403*max(0.0,1.0-abs(a-24.0)); }
          kernel vec4 s(__sample c, vec3 fs, vec3 fh) {
            vec3 v = c.rgb;
            vec3 o = v + vec3(sh(v.r), sh(v.g), sh(v.b)) * fs + vec3(hi(v.r), hi(v.g), hi(v.b)) * fh;
            return vec4(o, c.a);
          }
        """)!
    private static let contrast = CIColorKernel(source:
        "kernel vec4 k(__sample i, float c) { return vec4(clamp(0.5 + c * (i.rgb - 0.5), 0.0, 1.0), i.a); }")!

    #if !TONEWELL_FIELD
    /// The Mac's looks d/e/f on top of look a: a colour table on sRGB numbers (fitted by ipad/scripts/fit_style_lut.py
    /// from the Mac app's own renders), and for 港风 the vignette and film grain Lightroom adds (styles.json f).
    private static var cubes: [String: Data] = [:]
    private static let cubeLock = NSLock()
    private static func cube(_ name: String, flat: Bool = false) -> Data? {
        cubeLock.lock(); defer { cubeLock.unlock() }
        let key = flat ? name + "~flat" : name
        if let d = cubes[key] { return d }
        guard let u = Bundle.main.url(forResource: name + ".cube", withExtension: "bin"), let d = try? Data(contentsOf: u) else { return nil }
        cubes[name] = d
        if flat { let f = SkinOnly.flatten(d, 17) ?? d; cubes[key] = f; return f }     // the look's own orange / yellow part too (main session 2026-11-16)
        return d
    }
    private static let grain = CIColorKernel(source: """
        kernel vec4 grain(__sample c, __sample n, float amount) {
            float l = dot(c.rgb, vec3(0.299, 0.587, 0.114));
            float g = (n.r - 0.5) * amount * 4.0 * l * (1.0 - l);      // strongest in the mid-tones, as film
            return vec4(clamp(c.rgb + g, 0.0, 1.0), c.a);
        }
        """)!
    private func finish(_ image: CIImage, _ name: String, flat: Bool = false) -> CIImage {
        let e = image.extent
        guard let data = Self.cube(name, flat: flat) else { return image }
        var enc = image.applyingFilter("CILinearToSRGBToneCurve").applyingFilter("CIColorCube", parameters: [
            "inputCubeDimension": 17, "inputCubeData": data])
        if name == "f" || name == "v" {
            let w = Double(max(e.width, e.height))
            // vignette (PostCropVignetteAmount -12): a soft darkening towards the corners
            let ring = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": CIVector(x: e.midX, y: e.midY), "inputRadius0": 0.35 * w, "inputRadius1": 0.75 * w,
                "inputColor0": CIColor(red: 1, green: 1, blue: 1), "inputColor1": CIColor(red: 0.9, green: 0.9, blue: 0.9)])!.outputImage!
            enc = enc.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: ring.cropped(to: e)])
            // grain (GrainAmount 28, size 20): grain a fixed share of the picture, so preview and export look alike
            let cell = max(1, w / 2600)
            let noise = CIFilter(name: "CIRandomGenerator")!.outputImage!
                .transformed(by: CGAffineTransform(scaleX: cell, y: cell)).applyingGaussianBlur(sigma: 0.6 * cell)
                .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY)).cropped(to: e)
            enc = Self.grain.apply(extent: e, arguments: [enc, noise, Float(name == "v" ? 0.035 : 0.045)]) ?? enc
        }
        return enc.cropped(to: e).applyingFilter("CISRGBToneCurveToLinear")
    }

    /// The finished picture: local tone → colour table → tweaks. Works at any size (preview or full).
    func render(_ image: CIImage, grade: Grade?, tweak: Tweak, beauty: BeautyJob? = nil) -> CIImage {
        let extent = image.extent
        var img = toned(image, grade: grade, tweak: tweak)
        #if TESTHOOKS
        ExportTrace.stage("tone", img)
        #endif
        if var beauty {
            beauty.sourceKey = "\(tweak.key)|\(grade != nil)|\(tweak.skin != nil)|\(tweak.skinMask != nil)|\(beauty.evenLight)"
            img = retouched(img, beauty: beauty, extent: extent)
        }
        if let plan = beauty?.shape { img = Shaping.apply(img.cropped(to: extent), plan) }     // geometry last (beautify.geometry)
        #if TESTHOOKS
        ExportTrace.stage("final", img)
        #endif
        return img.cropped(to: extent)
    }

    /// The first stage: the look and the toning controls.
    func toned(_ image: CIImage, grade: Grade?, tweak: Tweak) -> CIImage {
        var img = image
        let extent = image.extent
        if let g = grade {
            img = applyLocalTone(img, grade: g)
            let toned = img
            func colour(_ cube: Data, flat: Bool) -> CIImage {
                let c = toned.applyingFilter("CIColorCubeWithColorSpace", parameters: [
                    "inputCubeDimension": Self.D, "inputCubeData": cube, "inputColorSpace": srgb])
                return tweak.extra.map { finish(c, $0, flat: flat) } ?? c
            }
            img = colour(g.cube, flat: false)
            if let m = tweak.skinMask, let f = g.flat {
                // 橙黄只落皮肤 (SkinOnly): the look as made on the skin, without its orange / yellow treatment elsewhere
                img = img.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: colour(f, flat: true), kCIInputMaskImageKey: m.over(extent)])
                    .cropped(to: extent)
            }
        } else if let x = tweak.extra { img = finish(img, x) }
        // the built-in looks a little darker than the experts' (user: "default a little too bright"; Mac: predict.BRIGHT)
        img = tweaked(img, tweak: tweak, ev: grade == nil ? 0 : Self.bright, extent: extent)
        if let sp = tweak.skin { img = SkinKeep.apply(img, sp) }
        return img
    }

    #endif

    private func applyLocalTone(_ image: CIImage, grade g: Grade) -> CIImage {
        var img = image
        let extent = image.extent
        // the model saw sRGB-encoded numbers: work on those for the local tone step
        let enc = img.applyingFilter("CILinearToSRGBToneCurve")
        if abs(g.shadows) > 1e-4 || abs(g.highlights) > 1e-4 {
            let lum = Self.luminance.apply(extent: extent, arguments: [enc])!
            let sigma = 0.04 * Double(min(extent.width, extent.height))
            let base = lum.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: extent)
            let toned = Self.localTone.apply(extent: extent, arguments: [enc, base, g.shadows, g.highlights])!
            img = toned.applyingFilter("CISRGBToneCurveToLinear")
        }
        return img
    }

    #if TONEWELL_FIELD
    func toned(_ image: CIImage, grade: Grade) -> CIImage {
        applyLocalTone(image, grade: grade).applyingFilter("CIColorCubeWithColorSpace", parameters: [
            "inputCubeDimension": Self.D, "inputCubeData": grade.cube, "inputColorSpace": srgb
        ])
    }
    #endif

    /// The toning controls on a picture (`ev`: the look's own small darkening). The live preview lays them over the retouched picture.
    func tweaked(_ image: CIImage, tweak: Tweak, ev: Float, extent: CGRect) -> CIImage {
        var img = image
        if !tweak.isZero || ev != 0 {
            let (b, w, r) = (Float(tweak.bright), Float(tweak.warm), Float(tweak.rich))
            let t = Float(tweak.tint)       // + = pink (magenta), - = green: the other half of white balance
            // DESIGN.md §7 即时近似 (fitted to Lightroom, the same numbers on every platform)
            let gain = CIVector(x: CGFloat(powf(2, ev + 0.162 * b + 0.070 * w - 0.012 * r)),
                                y: CGFloat(powf(2, ev + 0.158 * b + 0.026 * w - 0.012 * r)),
                                z: CGFloat(powf(2, ev + 0.150 * b - 0.025 * w - 0.013 * r)))
            let m = Self.tintTable.map { CIVector(x: CGFloat($0.x * t), y: CGFloat($0.y * t), z: CGFloat($0.z * t)) }
            img = Self.tweakGain.apply(extent: extent, arguments: [img, gain, 1 + 0.095 * r, m[0], m[1], m[2]])!
            let c = 1 - 0.055 * b + 0.016 * r + 0.10 * Float(tweak.contrast)
            var enc = Self.contrast.apply(extent: extent, arguments: [img.applyingFilter("CILinearToSRGBToneCurve"), c])!
            if tweak.highlights != 0 || tweak.shadows != 0 {
                // 高光 压/提 and 阴影 暗/亮: Core Image's local highlight/shadow tool (it keeps local contrast)
                enc = enc.applyingFilter("CIHighlightShadowAdjust", parameters: [
                    "inputHighlightAmount": 1 - 0.25 * max(0, -tweak.highlights),
                    "inputShadowAmount": 0.25 * tweak.shadows,
                    "inputRadius": 0.01 * Double(max(extent.width, extent.height))]).cropped(to: extent)
                if tweak.highlights > 0 { enc = Self.contrast.apply(extent: extent, arguments: [enc, Float(1)])! }      // (lifting highlights: the gain below)
            }
            if tweak.shadowMoved || tweak.highlightMoved {
                // 分区调色 (DESIGN.md §7 即时近似, second version): the wheels start at the look's own values, so the
                // factors of (new − the look's own) are laid on
                func f(_ h: Double, _ k: Double, _ table: [SIMD3<Double>]) -> SIMD3<Double> {
                    let r = (h.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 60, x = 1 - abs(r.truncatingRemainder(dividingBy: 2) - 1)
                    let c: SIMD3<Double> = r < 1 ? [1, x, 0] : r < 2 ? [x, 1, 0] : r < 3 ? [0, 1, x] : r < 4 ? [0, x, 1] : r < 5 ? [x, 0, 1] : [1, 0, x]
                    return SIMD3(table.map { ($0 * c).sum() * k })        // k: strength 0…1 = amount / 100
                }
                let us = tweak.shadowMoved ? f(tweak.shadowHue, tweak.shadowSat, Self.shadowTable) - f(tweak.shadowBaseHue, tweak.shadowBaseSat, Self.shadowTable) : .zero
                let uh = tweak.highlightMoved ? f(tweak.highlightHue, tweak.highlightSat, Self.highTable) - f(tweak.highlightBaseHue, tweak.highlightBaseSat, Self.highTable) : .zero
                enc = Self.splitTone.apply(extent: extent, arguments: [enc, CIVector(x: us.x, y: us.y, z: us.z), CIVector(x: uh.x, y: uh.y, z: uh.z)])!
            }
            img = enc.applyingFilter("CISRGBToneCurveToLinear")
            if tweak.highlights > 0 {
                img = Self.tweakGain.apply(extent: extent, arguments: [img, CIVector(x: 1 + 0.06 * tweak.highlights, y: 1 + 0.06 * tweak.highlights, z: 1 + 0.06 * tweak.highlights), Float(1), CIVector(x: 0, y: 0, z: 0), CIVector(x: 0, y: 0, z: 0), CIVector(x: 0, y: 0, z: 0)])!
            }
        }
        return img
    }

    #if !TONEWELL_FIELD
    func exportMemo(_ preview: CIImage, grade: Grade?, tweak: Tweak, faces: [Face],
                    level: BeautyLevel, amount: Float, mix: BeautyMix, evenLight: Bool) -> BeautyMemo? {
        guard mix.body > 0, mix.unify <= 0, let largest = faces.compactMap({ $0.sane(in: preview.extent)?.width }).max(),
              let strength = level.strength(share: largest, k: amount, mix: mix), strength.levelSmooth > 0
        else { return nil }
        let toned = toned(preview, grade: grade, tweak: tweak).applyingFilter("CILinearToSRGBToneCurve")
        let enc = evenLight ? Shaping.evenLight(toned, faces: faces, amount: ShapeSet.amount["light"]!, context: context) : toned
        return Beauty.shared.exportBodyMemo(enc, faces: faces)
    }

    /// The second stage: retouching, on sRGB numbers, as the Mac pipeline does on Lightroom's export.
    func retouched(_ toned: CIImage, beauty b: BeautyJob, extent known: CGRect? = nil) -> CIImage {
        var img = toned
        let extent = known ?? toned.extent
        if !b.faces.isEmpty, b.level != .off || b.evenLight || b.mix.hasExtras || b.anyOwn {
            var enc = img.cropped(to: extent).applyingFilter("CILinearToSRGBToneCurve")
            if b.evenLight { enc = Shaping.evenLight(enc, faces: b.faces, amount: ShapeSet.amount["light"]!, context: context) }
            if b.level != .off || b.mix.hasExtras || b.anyOwn {
                enc = Beauty.shared.apply(enc, faces: b.faces, edits: b.edits, level: b.level, amount: b.amount, mix: b.mix, memo: b.memo, fullWidth: b.fullWidth, perFace: b.perFace, drafting: b.drafting, draftBase: b.draftBase?.cropped(to: extent).applyingFilter("CILinearToSRGBToneCurve"), sourceKey: b.sourceKey, prepareBody: b.prepareBody, guardFrom: b.guardFrom)
            }
            img = enc.applyingFilter("CISRGBToneCurveToLinear")
        }
        return img
    }

    /// The items done on request, on a retouched picture; `toned`: what it was retouched from.
    func withExtras(_ retouched: CIImage, toned: CIImage, beauty b: BeautyJob) -> CIImage {
        guard b.extrasAsked, !b.faces.isEmpty, let memo = b.memo else { return retouched }
        let e = retouched.extent
        let enc = retouched.cropped(to: e).applyingFilter("CILinearToSRGBToneCurve"), raw = toned.cropped(to: e).applyingFilter("CILinearToSRGBToneCurve")
        return Beauty.shared.extrasOnly(enc, raw: raw, faces: b.faces, level: b.level, amount: b.amount, mix: b.mix, memo: memo, perFace: b.perFace)
            .applyingFilter("CISRGBToneCurveToLinear")
    }

    /// Self-test only (LRCDF_DEBUG): footprint now and the peak so far, in MB.
    /// Runs `work` on a thread of its own with a 64 MB stack. Core Image renders the graph of a group photo
    /// recursively; with 29 faces that went deeper than the 512 KB stack of Swift's task threads on the iPad and the
    /// app crashed (stack guard, 2026-11-15, first test on the user's iPad). The Mac's threads had hidden it.
    static func bigStack<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { (c: CheckedContinuation<T, Never>) in
            let t = Thread { c.resume(returning: work()) }
            t.stackSize = 64 << 20; t.qualityOfService = .userInitiated; t.start()
        }
    }

    /// LRCDF_TIME: seconds since the previous lap, for finding what makes opening a photo slow.
    nonisolated(unsafe) private static var lastLap = Date()
    static func lap(_ what: String) {
        guard Beauty.testEnv["LRCDF_TIME"] != nil else { return }
        print(String(format: "  time %@: %.2fs", what, -lastLap.timeIntervalSinceNow)); lastLap = Date()
    }

    static func mem(_ what: String) {
        let env = Beauty.testEnv
        guard env["LRCDF_DEBUG"] != nil || env["LRCDF_MEM"] != nil else { return }
        var info = task_vm_info_data_t(); var n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) } }
        #if os(iOS)
        let left = Int(os_proc_available_memory() / 1_000_000)     // what iOS still allows this app before stopping it
        #else
        let left = -1
        #endif
        print(String(format: "  mem %@: now %d MB, peak %d MB, left %d MB", what, Int(info.phys_footprint / 1_000_000), Int(info.ledger_phys_footprint_peak / 1_000_000), left))
    }

    /// The image rendered into memory (half float, working space), a band of rows at a time.
    nonisolated(unsafe) static var stripRows = Int(Beauty.testEnv["LRCDF_STRIP"] ?? "") ?? 512
    // Core Image's tiling can change RGB with the requested band extent. Use the build-12 band size in every tier.
    static var exportRows: Int { stripRows }
    private func exportDecode(_ url: URL, denoise: (iso: Int?, isRAW: Bool)?, context: CIContext,
                              rows: Int, diagnostic: ExportDiagnostic) throws -> (CIImage, ExportValidation.Sample) {
        let raw = Denoise.isRAW(url)
        func read() throws -> (CIImage, ExportValidation.Sample) {
            let image = try decode(url, maxSide: nil)
            diagnostic.dimensions = image.extent.integral.size
            if denoise != nil {
                // Non-RAW noise reduction can flatten the sample. Validate its unfiltered input.
                diagnostic.source = try ExportValidation.sample(image, context: context)
            }
            let decoded = denoise.map { Denoise.apply(image, iso: $0.iso, isRAW: $0.isRAW) } ?? image
            let bitmap = try strips(decoded, context: context, rows: rows, diagnostic: diagnostic,
                                    checkDecoded: denoise == nil)
            guard let sample = diagnostic.source else { throw ExportValidation.Failure.blankSource }
            return (bitmap, sample)
        }
        var (image, sample) = try read()
        if raw && sample.isBlankSource && dropRawVersion(url) {
            diagnostic.rawDecoderRetry = true
            (image, sample) = try read()
        }
        guard !sample.isBlankSource else { throw ExportValidation.Failure.blankSource }
        return (image, sample)
    }

    func strips(_ image: CIImage, context: CIContext? = nil, rows: Int? = nil, diagnostic: ExportDiagnostic? = nil, checkDecoded: Bool = false, validateAgainst: ExportValidation.Sample? = nil, makeOpaque: Bool = false, between: (() -> Bool)? = nil) throws -> CIImage {
        let context = context ?? self.context
        let e = image.extent.integral, w = Int(e.width), h = Int(e.height)
        let rowBytes = w * 8
        guard w > 0, h > 0, rowBytes <= Int.max / h, let mem = malloc(rowBytes * h) else { throw ExportValidation.Failure.memory }
        var y = 0
        do {
            var limit = rows ?? Self.stripRows
            guard limit > 0 else { throw ExportValidation.Failure.render }
            while y < h {
                if between?() == false { throw EngineError.unreadable("given way") }
                let n = diagnostic != nil ? try MemoryRoom.exportBand(width: w, remaining: h-y, maxRows: limit) : min(limit, h-y)
                let pass: ExportDiagnostic.Pass = validateAgainst == nil ? .decode : .final
                func render(_ count: Int) throws {
                    var inject = false
                    #if TESTHOOKS
                    inject = diagnostic != nil && Beauty.testEnv["LRCDF_FAIL_RENDER"] == "1"
                    #endif
                    diagnostic?.recordRows(count, pass: pass)
                    let band = CGRect(x: e.minX, y: e.maxY-CGFloat(y+count), width: CGFloat(w), height: CGFloat(count))
                    try autoreleasepool {
                        try ExportValidation.render(image, rect: band, into: mem + y*rowBytes, rowBytes: rowBytes,
                                                    format: .RGBAh, space: nil, context: context, inject: inject)
                    }
                }
                do { try render(n); y += n }
                catch {
                    #if TESTHOOKS
                    if diagnostic != nil && ExportTrace.active {
                        let band = CGRect(x: e.minX, y: e.maxY-CGFloat(y+n), width: CGFloat(w), height: CGFloat(n))
                        ExportTrace.graph(image, band: band)
                    }
                    #endif
                    context.clearCaches()
                    limit = max(1, n / 2)
                    diagnostic?.recordRetry(pass: pass, row: y, old: n, new: limit)
                    try render(limit)
                    y += limit
                }
            }
            if checkDecoded {
                diagnostic?.source = try ExportValidation.sampleBitmap(mem, width: w, height: h, context: ExportValidation.probe)
            }
            if let ref = validateAgainst {
                let sample = try ExportValidation.sampleBitmap(mem, width: w, height: h, context: ExportValidation.probe)
                diagnostic?.rendered = sample
                try sample.check(against: ref)
                if makeOpaque { ExportValidation.makeOpaque(mem, pixels: w * h) }
            }
        } catch { free(mem); throw error }
        let data = Data(bytesNoCopy: mem, count: rowBytes * h, deallocator: .free)
        return CIImage(bitmapData: data, bytesPerRow: rowBytes, size: CGSize(width: w, height: h), format: .RGBAh, colorSpace: nil)
            .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
    }

    #endif

    func cgImage(_ image: CIImage) -> CGImage? {
        context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: srgb)
    }

    #if !TONEWELL_FIELD
    // MARK: export

    /// Full-size render written as 10-bit HEIC (Display P3) next to nothing else; returns the file.
    /// File types of a saved picture. The iPad saves HEIC into the photo library; Tonewell (the Mac) lets the user choose.
    enum Format: String, CaseIterable {
        case heic, jpeg, tiff, jxl      // jxl: Tonewell on the Mac only (JXLWriter.swift, libjxl)
        var ext: String { switch self { case .jpeg: "jpg"; case .tiff: "tif"; case .heic: "heic"; case .jxl: "jxl" } }
        /// JPEG XL needs the encoder linked into the app (the Mac build with ipad/app/vendor/jxl)
        static var jxlAvailable: Bool {
            #if os(macOS) && canImport(CJXL)
            true
            #else
            false
            #endif
        }
    }

    /// Prepare the editing contexts for a full-size export. Tests exercise this same transition.
    @discardableResult func prepareForExport() -> Bool {
        guard !MemoryRoom.roomyExport else { return false }
        context.clearCaches(); Beauty.shared.context.clearCaches(); Beauty.shared.releaseHeld()
        return true
    }

    /// `name`: the file name without extension; nil = the iPad's "<original>-Tonewell", replacing a file of that name in
    /// `folder` (a temporary one). Studio passes a name already made unique in the user's folder.
    func export(_ url: URL, grade: Grade?, tweak: Tweak, denoise: (iso: Int?, isRAW: Bool)? = nil, faces: [Face] = [], level: BeautyLevel = .off, amount: Float = 1, mix: BeautyMix = BeautyMix(), memo: BeautyMemo? = nil, perFace: [FaceSet?] = [],
                shape: ShapePlan? = nil, evenLight: Bool = false, format: Format = .heic, name: String? = nil, diagnostic supplied: ExportDiagnostic? = nil, to folder: URL) throws -> URL {
        #if TESTHOOKS
        Self.lap("export start")
        #endif
        // Memory (the iPad allows an app about 4 GB): the RAW is decoded once into a half-float buffer, and the
        // finished picture is rendered into a second one in strips, so Core Image never holds the intermediates of
        // the whole 60 MP graph at once. Strips give the same pixels as one render (each strip reads what it needs).
        // Roomy export keeps editing pictures and models resident.
        let diagnostic = supplied ?? ExportDiagnostic(type: url.pathExtension, format: format)
        do {
            let url = try writeExport(url, grade: grade, tweak: tweak, denoise: denoise, faces: faces,
                                      level: level, amount: amount, mix: mix, memo: memo, perFace: perFace,
                                      shape: shape, evenLight: evenLight, format: format, name: name,
                                      diagnostic: diagnostic, to: folder)
            if supplied == nil { diagnostic.finish() }
            return url
        } catch {
            if supplied == nil { diagnostic.finish(error) }
            throw error
        }
    }

    private func writeExport(_ url: URL, grade: Grade?, tweak: Tweak, denoise: (iso: Int?, isRAW: Bool)?, faces inputFaces: [Face], level: BeautyLevel, amount: Float,
                             mix: BeautyMix, memo: BeautyMemo?, perFace inputSets: [FaceSet?], shape: ShapePlan?, evenLight: Bool, format: Format,
                             name: String?, diagnostic: ExportDiagnostic, to folder: URL) throws -> URL {
        // Even on the roomy tier, use the build-12 shared CI cache boundaries.
        if !prepareForExport() { context.clearCaches(); Beauty.shared.context.clearCaches() }
        let rows = Self.exportRows
        let options: [CIContextOption: Any] = [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!, .cacheIntermediates: false]
        let ctx = CIContext(options: options.merging(MemoryRoom.ci) { a, _ in a })
        var reference: ExportValidation.Sample?
        Self.mem("start")
        // the decoded original lives only inside this block: it is let go before the file is written
        let out: CIImage = try autoreleasepool {
            #if TESTHOOKS
            defer { ExportTrace.clearStages() }
            #endif
            // 降噪 first, at full resolution, inside the same strip pass as the decode (Denoise.swift: no second full buffer)
            let (full, source) = try exportDecode(url, denoise: denoise, context: ctx, rows: rows, diagnostic: diagnostic)
            reference = source
            context.clearCaches()
            Self.mem("decoded")
            let checked = inputFaces.enumerated().compactMap { i, f in f.sane(in: full.extent).map { (i, $0) } }
            let faces = checked.map { $0.1 }
            let perFace = checked.map { i, _ in i < inputSets.count ? inputSets[i] : nil }
            var job: BeautyJob? = shape != nil || evenLight ? BeautyJob(faces: faces, edits: [], level: .off, shape: shape, evenLight: evenLight) : nil
            let someone = perFace.contains { $0 != nil && $0!.level != .off }
            if level != .off || mix.hasExtras || perFace.contains(where: { $0 != nil }), !faces.isEmpty {     // the blemish model again, on the full-size faces
                job = BeautyJob(faces: faces, edits: level != .off || someone ? Beauty.shared.edits(full, faces: faces, fullWidth: full.extent.width) : [], level: level,
                               amount: amount, mix: mix, memo: faces.count == inputFaces.count ? memo?.keeping(["body", "extras.skin"]) : nil,
                               shape: shape, evenLight: evenLight, perFace: perFace)
            }
            context.clearCaches(); Beauty.shared.context.clearCaches()
            Self.mem("edits")
            #if TESTHOOKS
            if ExportTrace.active {
                let f = faces.map { "\(Int($0.width*10_000))/\($0.mesh ? 1 : 0)/\($0.skin != nil ? 1 : 0)" }
                let levels = faces.indices.map { (perFace.indices.contains($0) ? perFace[$0]?.level : nil)?.rawValue ?? level.rawValue }
                let maxWarp = shape.map { max($0.dx.map(abs).max() ?? 0, $0.dy.map(abs).max() ?? 0) } ?? 0
                let blemish = job?.edits.compactMap { $0 }.count ?? 0
                print("trace recipe size=\(full.extent.width)x\(full.extent.height) faces=\(f) levels=\(levels) tone=\(grade?.shadows ?? 0),\(grade?.highlights ?? 0) skin=\(String(describing: tweak.skin)) mask=\(tweak.skinMask != nil) blemish=\(blemish) warp=\(maxWarp) rows=\(rows)")
                ExportTrace.stage("source", full)
            }
            #endif
            return try strips(render(full, grade: grade, tweak: tweak, beauty: job), context: ctx, rows: rows,
                              diagnostic: diagnostic, validateAgainst: source, makeOpaque: format == .jxl)
        }
        context.clearCaches(); Beauty.shared.context.clearCaches()
        Self.mem("rendered")
        #if TESTHOOKS
        Self.lap("render and strip checks")
        #endif
        let ext = format.ext
        let dest = folder.appendingPathComponent((name ?? url.deletingPathExtension().lastPathComponent + "-Tonewell") + "." + ext)
        let temp = folder.appendingPathComponent(".tonewell-" + UUID().uuidString + "." + ext)
        defer { try? FileManager.default.removeItem(at: temp) }

        let quality: [CIImageRepresentationOption: Any] = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92]
        let tagged = out.settingProperties(Self.exportMetadata(of: url))
        switch format {
        case .heic:
            var options = quality; options[CIImageRepresentationOption(rawValue: kCGImageDestinationEmbedThumbnail as String)] = false
            #if TESTHOOKS
            Self.lap("heic before encode")
            #endif
            try ctx.writeHEIF10Representation(of: tagged, to: temp, colorSpace: displayP3, options: options)
            #if TESTHOOKS
            Self.lap("heic encode")
            #endif
            try OpaqueHEIF.removeAlpha(from: temp)
            #if TESTHOOKS
            Self.lap("heic remove alpha")
            #endif
        case .jpeg: try ctx.writeJPEGRepresentation(of: tagged, to: temp, colorSpace: srgb, options: quality)       // 8 bit, sRGB: for anywhere
        case .tiff:
            try ctx.writeTIFFRepresentation(of: tagged, to: temp, format: .RGBA16, colorSpace: displayP3)
            try OpaqueTIFF.removeAlpha(from: temp)
        case .jxl:                                                                                                // 10 bit, Display P3, small
            #if os(macOS) && canImport(CJXL)
            try CheckedJXLWriter.write(tagged, ctx: ctx, space: displayP3, metadata: Self.exportMetadata(of: url), diagnostic: diagnostic, to: temp)
            #else
            throw CocoaError(.featureUnsupported)
            #endif
        }
        guard let reference else { throw ExportValidation.Failure.blankSource }
        let encoded = try ExportValidation.checkFile(temp, size: out.extent.size, context: ctx)
        #if TESTHOOKS
        Self.lap("\(format.ext) read back")
        #endif
        diagnostic.encoded = encoded
        try encoded.check(against: reference)
        #if TESTHOOKS
        Self.lap("\(format.ext) compare")
        #endif
        let fm = FileManager.default
        if name == nil, fm.fileExists(atPath: dest.path) { _ = try fm.replaceItemAt(dest, withItemAt: temp) }
        else { try fm.moveItem(at: temp, to: dest) }
        Self.mem("written")
        return dest
    }
    #endif
}

/// The iOS Simulator (promotional pictures and tests only): no Neural Engine and a GPU path that gives Core ML and Vision
/// empty answers, so both run on the CPU there. A device or Mac build is unchanged.
enum Sim {
    static func units(_ u: MLComputeUnits) -> MLComputeUnits {
        #if targetEnvironment(simulator)
        return .cpuOnly
        #else
        return u
        #endif
    }
    static func cpu(_ requests: [VNRequest]) {
        #if TESTHOOKS && !targetEnvironment(simulator)
        // LRCDF_VISION_CPU=1 (tests): Vision on the CPU on a real device, as a device without a Neural Engine would run it
        if ProcessInfo.processInfo.environment["LRCDF_VISION_CPU"] == "1" {
            for r in requests { r.usesCPUOnly = true }
            if let cpu = MLComputeDevice.allComputeDevices.first(where: { if case .cpu = $0 { return true } else { return false } }) {
                for r in requests { for stage in ((try? r.supportedComputeStageDevices) ?? [:]).keys { r.setComputeDevice(cpu, for: stage) } }
            }
        }
        #endif
        #if targetEnvironment(simulator)
        for r in requests { r.usesCPUOnly = true }       // (deprecated, still the switch the simulator's Vision obeys)
        guard let cpu = MLComputeDevice.allComputeDevices.first(where: { if case .cpu = $0 { return true } else { return false } }) else { return }
        for r in requests { for stage in ((try? r.supportedComputeStageDevices) ?? [:]).keys { r.setComputeDevice(cpu, for: stage) } }
        #endif
    }
}
