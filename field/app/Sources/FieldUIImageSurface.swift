import SwiftUI
import UIKit

struct FieldBackdrop: View {
    let image: CGImage?

    var body: some View {
        GeometryReader { geometry in
            Color.black.overlay {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .blur(radius: 60, opaque: true)
                        .saturation(0.6)
                        .overlay(.black.opacity(DS.roomShade))
                }
            }
            .clipped()
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    /// Only a fully scanned, covered frame can light the room. This image lives in the current editing session.
    nonisolated static func thumbnail(_ covered: CGImage) -> CGImage? {
        let ratio = 96.0 / Double(max(covered.width, covered.height))
        let width = max(1, Int((Double(covered.width) * ratio).rounded()))
        let height = max(1, Int((Double(covered.height) * ratio).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.interpolationQuality = .medium
        context.draw(covered, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}

struct FieldImageSurface: View {
    let frame: FieldEditor.Frame
    let editor: FieldEditor
    @State private var zoom: CGFloat = 1
    @State private var pan = CGSize.zero
    @GestureState private var drag = CGSize.zero
    @GestureState private var pinch: MagnifyGesture.Value?

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geometry in
                let extent = geometry.size
                let base = fit(in: extent)
                let currentZoom = boundedZoom(zoom * (pinch?.magnification ?? 1))
                let movement = currentPan(viewport: extent, image: base, zoomed: currentZoom)
                let pictureSize = CGSize(width: base.width * currentZoom, height: base.height * currentZoom)

                ZStack {
                    Color.clear
                    picture(size: pictureSize)
                        .position(x: extent.width / 2 + movement.width, y: extent.height / 2 + movement.height)
                }
                .clipped()
                .contentShape(Rectangle())
                .simultaneousGesture(
                    MagnifyGesture()
                        .updating($pinch) { value, sample, _ in sample = value }
                        .onEnded { value in
                            let target = boundedZoom(zoom * value.magnification)
                            pan = boundedPan(anchorPan(value.startAnchor, in: extent, for: target),
                                             viewport: extent, image: base, zoomed: target)
                            zoom = target
                        }
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 8)
                        .updating($drag) { value, sample, _ in
                            if zoom > 1 && pinch == nil { sample = value.translation }
                        }
                        .onEnded { value in
                            guard zoom > 1, pinch == nil else { return }
                            pan = boundedPan(CGSize(width: pan.width + value.translation.width,
                                                    height: pan.height + value.translation.height),
                                             viewport: extent, image: base, zoomed: zoom)
                        },
                    including: editor.coverMode == .select && editor.edits.shapes.isEmpty ? .all : .subviews
                )
                .onChange(of: base) { _, next in
                    pan = boundedPan(pan, viewport: extent, image: next, zoomed: zoom)
                }
            }
            zoomControls
        }
        .background {
            FieldFrameObserver(revision: frame.revision, presented: editor.presented)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        // The photo, its covers and the gestures on it are never mirrored in right-to-left languages.
        .environment(\.layoutDirection, .leftToRight)
    }

    private func picture(size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            Image(decorative: frame.preview.image, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: size.width, height: size.height)
                .accessibilityLabel(FieldStrings.text("photo.preview"))

            FieldCoverLayer(frame: frame, editor: editor, size: size)

            // Adopt newly requested covers immediately, including while an earlier render is finishing.
            ForEach(frame.preview.faceRegions) { face in
                if frame.edits.uncovered.contains(face.id) && !editor.edits.uncovered.contains(face.id) {
                    let box = displayBox(face.box, in: size)
                    Color.black
                        .frame(width: box.width, height: box.height)
                        .position(x: box.midX, y: box.midY)
                        .allowsHitTesting(false)
                }
            }

            // Draw smaller hit regions last so overlapping covers remain individually selectable.
            ForEach(frame.preview.faceRegions.sorted {
                $0.box.width * $0.box.height > $1.box.width * $1.box.height
            }) { face in
                let box = displayBox(face.box, in: size)
                let visible = frame.edits.uncovered.contains(face.id) && editor.edits.uncovered.contains(face.id)
                Button {
                    editor.toggleFace(face.id)
                } label: {
                    ZStack {
                        Color.clear
                        if visible {
                            FocusMark(arm: 7)
                                .frame(width: box.width, height: box.height)
                        }
                    }
                    .frame(width: max(DS.touch, box.width), height: max(DS.touch, box.height))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .position(x: box.midX, y: box.midY)
                .accessibilityLabel(FieldStrings.text(visible ? "face.cover_button" : "face.uncover_button", count: face.id + 1))
                .disabled(!editor.photoReady)
                .allowsHitTesting(editor.coverMode == .select)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private var zoomControls: some View {
        HStack(spacing: 0) {
            Button {
                setZoom(zoom / 1.5)
            } label: {
                Image(systemName: "minus").frame(width: DS.touch, height: DS.touch).contentShape(Rectangle())
            }
            .disabled(zoom <= 1)
            .accessibilityLabel(FieldStrings.text("photo.zoom_out"))

            Button {
                setZoom(1)
            } label: {
                Text(Double(zoom).formatted(.percent.precision(.fractionLength(0))))
                    .font(DS.label.monospacedDigit())
                    .padding(.horizontal, 4)
                    .frame(minWidth: 52, minHeight: DS.touch)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(FieldStrings.text("photo.fit"))
            .accessibilityValue(Double(zoom).formatted(.percent.precision(.fractionLength(0))))

            Button {
                setZoom(zoom * 1.5)
            } label: {
                Image(systemName: "plus").frame(width: DS.touch, height: DS.touch).contentShape(Rectangle())
            }
            .disabled(zoom >= 8)
            .accessibilityLabel(FieldStrings.text("photo.zoom_in"))
        }
        .font(.system(size: 14, weight: .medium))
        .buttonStyle(.plain)
        .glass(Capsule())
    }

    private func setZoom(_ value: CGFloat) {
        zoom = boundedZoom(value)
        if zoom == 1 { pan = .zero }
    }

    private func displayBox(_ normalized: CGRect, in size: CGSize) -> CGRect {
        CGRect(x: normalized.minX * size.width, y: normalized.minY * size.height,
               width: normalized.width * size.width, height: normalized.height * size.height)
    }

    private func fit(in viewport: CGSize) -> CGSize {
        let width = CGFloat(frame.preview.image.width), height = CGFloat(frame.preview.image.height)
        let scale = min(viewport.width / width, viewport.height / height)
        return CGSize(width: width * scale, height: height * scale)
    }

    private func boundedZoom(_ value: CGFloat) -> CGFloat { max(1, min(8, value)) }

    private func anchorPan(_ anchor: UnitPoint, in viewport: CGSize, for target: CGFloat) -> CGSize {
        let ratio = target / zoom
        return CGSize(
            width: pan.width * ratio + viewport.width * (0.5 - anchor.x) * (ratio - 1),
            height: pan.height * ratio + viewport.height * (0.5 - anchor.y) * (ratio - 1)
        )
    }

    private func boundedPan(_ proposed: CGSize, viewport: CGSize, image: CGSize, zoomed: CGFloat) -> CGSize {
        let x = max(0, (image.width * zoomed - viewport.width) / 2)
        let y = max(0, (image.height * zoomed - viewport.height) / 2)
        return CGSize(width: min(x, max(-x, proposed.width)), height: min(y, max(-y, proposed.height)))
    }

    private func currentPan(viewport: CGSize, image: CGSize, zoomed: CGFloat) -> CGSize {
        let proposed: CGSize
        if let pinch {
            proposed = anchorPan(pinch.startAnchor, in: viewport, for: zoomed)
        } else {
            proposed = CGSize(width: pan.width + drag.width, height: pan.height + drag.height)
        }
        return boundedPan(proposed, viewport: viewport, image: image, zoomed: zoomed)
    }
}

/// The next display-link callback precedes a frame commit, so acknowledge on the second tick.
private struct FieldFrameObserver: UIViewRepresentable {
    let revision: UInt64
    let presented: (UInt64) -> Void

    func makeUIView(context: Context) -> Observer { Observer() }

    func updateUIView(_ view: Observer, context: Context) {
        view.watch(revision, completion: presented)
    }

    static func dismantleUIView(_ view: Observer, coordinator: ()) {
        view.stop()
    }

    final class Observer: UIView {
        private var revision: UInt64?
        private var completion: ((UInt64) -> Void)?
        private var displayLink: CADisplayLink?
        private var ticks = 0

        func watch(_ value: UInt64, completion: @escaping (UInt64) -> Void) {
            guard value != revision else { return }
            stop()
            revision = value
            self.completion = completion
            ticks = 0
            let link = CADisplayLink(target: self, selector: #selector(tick))
            displayLink = link
            link.add(to: .main, forMode: .common)
        }

        func stop() {
            displayLink?.invalidate()
            displayLink = nil
            completion = nil
        }

        @objc private func tick() {
            guard window != nil else { return }
            ticks += 1
            guard ticks == 2, let revision, let completion else { return }
            stop()
            completion(revision)
        }
    }
}
