import CoreImage
import simd

enum FieldTone {
    // Original bypasses LUTNet2. Expert B had the lowest measured grayscale
    // color cast on the internal fixtures. Retain only its luminance response.
    private static let style = 1
    private static let weights = SIMD3<Float>(0.2126, 0.7152, 0.0722)

    static func predict(_ image: CIImage) -> Grade? {
        let bounds = image.extent
        guard !bounds.isEmpty, !bounds.isInfinite else { return nil }
        let scale = min(1, 1024 / max(bounds.width, bounds.height))
        // Every one of the model's 256×256 averaging cells needs a source pixel,
        // including the short axis of small photos and panoramas.
        let width = max(256, (bounds.width * scale).rounded(.down))
        let height = max(256, (bounds.height * scale).rounded(.down))
        let copy = image.transformed(by: .init(translationX: -bounds.minX, y: -bounds.minY))
            .clampedToExtent()
            .transformed(by: .init(scaleX: width / bounds.width, y: height / bounds.height))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        #if FIELD_TEST_HOOKS
        let start = ContinuousClock.now
        #endif
        guard let prediction = try? Engine.shared.tonePrediction(for: copy, style: style) else { return nil }
        #if FIELD_TEST_HOOKS
        let predicted = ContinuousClock.now
        #endif
        let grade = validatedGrade(lut: prediction.lut, tone: prediction.tone)
        #if FIELD_TEST_HOOKS
        if ProcessInfo.processInfo.arguments.contains("--field-benchmark") {
            func ms(_ elapsed: Duration) -> Double {
                let time = elapsed.components
                return 1000 * Double(time.seconds) + Double(time.attoseconds) / 1e15
            }
            let stages = "FIELD_TONE_STAGES model_ms=\(ms(start.duration(to: predicted))) prepare_ms=\(ms(predicted.duration(to: .now)))\n"
            FileHandle.standardOutput.write(Data(stages.utf8))
        }
        #endif
        return grade
    }

    static func validatedGrade(lut: [Float], tone: [Float]) -> Grade? {
        let dimension = Engine.D
        let plane = dimension * dimension
        let volume = plane * dimension
        // Reject nonfinite and implausible raw predictions as a whole. Within the
        // input envelope, reduce the correction and bound the applied results.
        guard lut.count == 3 * volume, tone.count == 2,
              lut.allSatisfy({ (-0.25...1.375).contains($0) }),
              tone.allSatisfy({ (-1...1).contains($0) })
        else { return nil }

        let last = Float(dimension - 1)
        func boundedGain(_ value: Float) -> Float { min(max(value * 0.35, -0.08), 0.08) }
        let shadows = boundedGain(tone[0]), highlights = boundedGain(tone[1])
        let axis = (0..<dimension).map { i in
            let index = i * (plane + dimension + 1)
            let predicted = simd_dot(SIMD3(linear(lut[index]), linear(lut[volume + index]),
                                           linear(lut[2 * volume + index])), weights)
            let original = Float(i) / last
            let modelDelta = min(max(srgb(predicted) - original, -0.06), 0.06) * 0.35
            // Fold the shadow/highlight gains into the same luminance curve,
            // with Tonewell's squared falloff and no spatial adjustment.
            let dark = max(1 - 2 * original, 0)
            let light = max(2 * original - 1, 0)
            let toneDelta = original * (expf(shadows * dark * dark + highlights * light * light) - 1)
            return modelDelta + toneDelta
        }
        let nodes = (0..<dimension).map { linear(Float($0) / last) }
        var cube = [Float](repeating: 1, count: volume * 4)
        for i in 0..<volume {
            let red = nodes[i % dimension], green = nodes[(i / dimension) % dimension], blue = nodes[i / plane]
            let original = simd_dot(SIMD3(red, green, blue), weights)
            guard original > 0 else {
                cube[i * 4] = 0
                cube[i * 4 + 1] = 0
                cube[i * 4 + 2] = 0
                continue
            }
            let encoded = min(srgb(original), 1)
            let index = encoded * last
            let low = Int(index), high = min(low + 1, dimension - 1)
            let delta = axis[low] + (axis[high] - axis[low]) * (index - Float(low))
            let target = linear(encoded + delta)
            // A common linear-light gain avoids a cast. Keep headroom for the
            // brightest channel to avoid creating hue changes through clipping.
            let gain = min(max(target / original, 0.90), 1.10, 1 / max(red, green, blue))
            cube[i * 4] = srgb(red * gain)
            cube[i * 4 + 1] = srgb(green * gain)
            cube[i * 4 + 2] = srgb(blue * gain)
        }
        return Grade(cube: cube.withUnsafeBufferPointer { Data(buffer: $0) }, shadows: 0, highlights: 0)
    }

    static func apply(_ image: CIImage, prediction: Grade?, exposure: Double, warmth: Double, tint: Double) -> CIImage {
        let engine = Engine.shared
        var output = prediction.map { engine.toned(image, grade: $0) } ?? image
        let ev = FieldToneControls.clamp(exposure, to: FieldToneControls.exposure)
        if ev != 0 { output = output.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev]) }
        var tweak = Tweak()
        tweak.warm = FieldToneControls.clamp(warmth, to: FieldToneControls.whiteBalance)
        tweak.tint = FieldToneControls.clamp(tint, to: FieldToneControls.whiteBalance)
        return engine.tweaked(output, tweak: tweak, ev: 0, extent: output.extent)
    }

    private static func linear(_ encoded: Float) -> Float {
        let value = min(max(encoded, 0), 1)
        return value <= 0.04045 ? value / 12.92 : powf((value + 0.055) / 1.055, 2.4)
    }

    private static func srgb(_ linear: Float) -> Float {
        let value = min(max(linear, 0), 1)
        return value <= 0.0031308 ? 12.92 * value : 1.055 * powf(value, 1 / 2.4) - 0.055
    }
}
