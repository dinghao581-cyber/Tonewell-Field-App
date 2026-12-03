import CoreGraphics

/// Bounds for photo-space geometry. Filtering uses pixel sizes derived from the checked width.
enum FaceGeometry {
    static let frame = CGRect(x: 0, y: 0, width: 1, height: 1)
    static let landmarkGrowth: CGFloat = 0.5
    static let minimumWidth: CGFloat = 24
    static let maxWidthOverBox: CGFloat = 1.6
    static let maxWidthOverImage: CGFloat = 1
    static let maxAlignedCropShare: CGFloat = 8
    static let bilateralWorkingWidth: CGFloat = 320
    static let bilateralSigmaShare: CGFloat = 0.045
    static let bilateralRadiusOverSigma: CGFloat = 1.5
    static let underEyeBlurShare: CGFloat = 0.05
    static let eyeBlurShare: CGFloat = 0.006
    static let teethBlurShare: CGFloat = 0.004
    static let eyeZoneMaskBlurShare: CGFloat = 0.14
    static let eyeZoneToneBlurShare: CGFloat = 0.42

    static func side(in extent: CGRect) -> CGFloat? {
        let w = extent.width, h = extent.height
        guard w.isFinite, h.isFinite, w > 0, h > 0 else { return nil }
        return max(w, h)
    }

    static func box(_ raw: CGRect) -> CGRect? {
        guard raw.origin.x.isFinite, raw.origin.y.isFinite,
              raw.size.width.isFinite, raw.size.height.isFinite, raw.size.width > 0, raw.size.height > 0,
              raw.maxX.isFinite, raw.maxY.isFinite else { return nil }
        let inside = raw.minX >= 0 && raw.minY >= 0 && raw.maxX <= 1 && raw.maxY <= 1
        let clipped = inside ? raw : raw.intersection(frame)
        guard !clipped.isEmpty, clipped.width * clipped.height > 0 else { return nil }
        return clipped
    }

    static func region(_ points: [CGPoint], in box: CGRect) -> [CGPoint] {
        let limit = box.insetBy(dx: -landmarkGrowth * box.width, dy: -landmarkGrowth * box.height)
        return points.allSatisfy {
            $0.x.isFinite && $0.y.isFinite &&
            $0.x >= limit.minX && $0.x <= limit.maxX && $0.y >= limit.minY && $0.y <= limit.maxY
        } ? points : []
    }

    static func bounded(_ value: CGFloat, to cap: CGFloat) -> Bool {
        value.isFinite && value >= 0 && value <= cap
    }

    #if !TONEWELL_FIELD
    struct Filters {
        let width: CGFloat
        let splitSigma, bilateralScale, bilateralSigma, bilateralRadius, hairScale: CGFloat
        let underEyeBlur, eyeBlur, teethBlur: CGFloat

        init?(width: CGFloat, in extent: CGRect) {
            guard let side = FaceGeometry.side(in: extent),
                  width >= minimumWidth, bounded(width, to: maxWidthOverImage * side) else { return nil }
            self.width = width
            splitSigma = width * Beauty.SPLIT
            bilateralScale = min(1, bilateralWorkingWidth / width)
            bilateralSigma = width * bilateralScale * bilateralSigmaShare
            bilateralRadius = (bilateralRadiusOverSigma * bilateralSigma).rounded()
            hairScale = min(1, Beauty.HAIR_SCALE / width)
            underEyeBlur = width * underEyeBlurShare
            eyeBlur = width * eyeBlurShare
            teethBlur = width * teethBlurShare
            let sigmaCap = min(side, bilateralWorkingWidth) * bilateralSigmaShare
            guard bounded(splitSigma, to: side * Beauty.SPLIT),
                  bilateralScale > 0, bounded(bilateralScale, to: 1),
                  bounded(bilateralSigma, to: sigmaCap.nextUp),
                  bounded(bilateralRadius, to: (bilateralRadiusOverSigma * sigmaCap).rounded()),
                  hairScale > 0, bounded(hairScale, to: 1),
                  bounded(underEyeBlur, to: side * underEyeBlurShare),
                  bounded(eyeBlur, to: side * eyeBlurShare),
                  bounded(teethBlur, to: side * teethBlurShare) else { return nil }
        }
    }
    #endif
}

#if !TONEWELL_FIELD
extension Face {
    /// Regions stand alone. A mesh whose required features fail can be replaced by a five-point detection.
    func sane(in extent: CGRect) -> Face? {
        guard let box = FaceGeometry.box(box) else { return rejected("box") }
        guard width.isFinite, width <= FaceGeometry.maxWidthOverBox * box.width,
              width * extent.width >= FaceGeometry.minimumWidth else { return rejected("width") }
        guard FaceGeometry.Filters(width: width * extent.width, in: extent) != nil else { return rejected("filter geometry") }
        var clean = self
        clean.box = box
        clean.points = FaceGeometry.region(points, in: box)
        guard clean.points.count == 5 else { return rejected("five points") }
        guard clean.points[0] != clean.points[1] else { return rejected("coincident eyes") }
        clean.eyeL = FaceGeometry.region(eyeL, in: box)
        clean.eyeR = FaceGeometry.region(eyeR, in: box)
        clean.browL = FaceGeometry.region(browL, in: box)
        clean.browR = FaceGeometry.region(browR, in: box)
        clean.lipsOut = FaceGeometry.region(lipsOut, in: box)
        clean.lipsIn = FaceGeometry.region(lipsIn, in: box)
        clean.nose = FaceGeometry.region(nose, in: box)
        clean.contour = FaceGeometry.region(contour, in: box)
        clean.lipsGuess = FaceGeometry.region(lipsGuess, in: box)
        if mesh, clean.eyeL.count <= 2 || clean.eyeR.count <= 2 || clean.lipsOut.count <= 2 { return rejected("mesh regions") }
        if clean.skin != nil {
            guard let area = FaceGeometry.box(area) else { return rejected("skin area") }
            clean.area = area
        }
        return clean
    }

    private func rejected(_ reason: String) -> Face? {
        #if TESTHOOKS
        ExportTrace.rejectedFace("geometry", reason)
        #endif
        return nil
    }
}
#endif
