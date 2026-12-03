import SwiftUI

/// The "Cover" tool group: modes, history and finder actions.
struct FieldCoverTools: View {
    let editor: FieldEditor
    let compact: Bool

    private static let modes: [(FieldEditor.CoverMode, String)] = [
        (.select, "hand.point.up.left"), (.face, "person.crop.square"), (.rectangle, "rectangle"),
        (.ellipse, "oval"), (.polygon, "pentagon"), (.brush, "paintbrush.pointed"),
        (.text, "textformat"), (.person, "figure.stand"), (.keep, "person.crop.rectangle")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Self.modes, id: \.0) { mode, icon in
                        Button {
                            editor.coverMode = mode
                        } label: {
                            VStack(spacing: 2) {
                                Image(systemName: icon).font(.system(size: 16, weight: .medium))
                                Text(FieldStrings.text("cover.mode.\(mode.rawValue)")).font(DS.label).lineLimit(1)
                            }
                            .foregroundStyle(editor.coverMode == mode ? DS.onFocus : DS.ink)
                            .frame(minWidth: 58, minHeight: DS.touch)
                            .padding(.horizontal, 4)
                            .background(editor.coverMode == mode ? DS.focus : .clear, in: RoundedRectangle(cornerRadius: 10))
                            .contentShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("cover-mode-\(mode.rawValue)")
                        .accessibilityAddTraits(editor.coverMode == mode ? .isSelected : [])
                    }
                }
            }
            hint
            modeControls
            HStack(spacing: 8) {
                iconButton("arrow.uturn.backward", "cover.undo", enabled: editor.canUndo) { editor.undo() }
                iconButton("arrow.uturn.forward", "cover.redo", enabled: editor.canRedo) { editor.redo() }
                iconButton("trash", "cover.delete", enabled: editor.selectedShape != nil) { editor.deleteSelected() }
                Toggle(FieldStrings.text("cover.outlines"), isOn: Binding(
                    get: { editor.showOutlines }, set: { editor.showOutlines = $0 }))
                    .font(DS.label)
                    .tint(DS.focus)
                    .fixedSize()
            }
        }
        .disabled(!editor.photoReady)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var hint: some View {
        Text(FieldStrings.text("cover.hint.\(editor.coverMode.rawValue)"))
            .font(DS.body)
            .foregroundStyle(DS.soft)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var modeControls: some View {
        switch editor.coverMode {
        case .brush:
            HStack {
                Text(FieldStrings.text("cover.brush_width")).font(DS.label).foregroundStyle(DS.soft)
                Slider(value: Binding(get: { Double(editor.brushWidth) }, set: { editor.brushWidth = CGFloat($0) }),
                       in: 0.005...0.12)
                    .tint(DS.focus)
            }
        case .polygon:
            Button {
                editor.finishPolygon()
            } label: {
                Label(FieldStrings.text("cover.polygon_finish"), systemImage: "checkmark")
            }
            .buttonStyle(QuietButton())
            .disabled(editor.polygonDraft.count < 3)
        case .text:
            HStack(spacing: 8) {
                Button {
                    editor.findText()
                } label: {
                    Label(FieldStrings.text(editor.isFindingText ? "cover.text_finding" : "cover.text_find"),
                          systemImage: "text.viewfinder")
                }
                .buttonStyle(QuietButton())
                .disabled(editor.isFindingText)
                .accessibilityIdentifier("cover-find-text")
                Button {
                    editor.coverAllText()
                } label: {
                    Label(FieldStrings.text("cover.text_all", count: editor.textProposals.count), systemImage: "rectangle.fill")
                }
                .buttonStyle(QuietButton())
                .disabled(editor.textProposals.isEmpty)
            }
        case .person:
            if editor.isFindingPeople { ProgressView().controlSize(.small) }
        case .keep:
            HStack(spacing: 8) {
                Button {
                    editor.coverAllButKept()
                } label: {
                    Label(FieldStrings.text("cover.keep_apply"), systemImage: "square.dashed.inset.filled")
                }
                .buttonStyle(QuietButton())
                .accessibilityIdentifier("cover-keep-apply")
                Text(editor.keptMasks.isEmpty ? FieldStrings.text("cover.keep_all")
                     : FieldStrings.text("cover.keep_count", count: editor.keptMasks.count))
                    .font(DS.label).foregroundStyle(DS.soft)
                if editor.isFindingPeople { ProgressView().controlSize(.small) }
            }
        default:
            EmptyView()
        }
    }

    private func iconButton(_ icon: String, _ key: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).frame(width: DS.touch, height: DS.touch).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(FieldStrings.text(key))
    }
}

/// Draws, selects and edits scene covers on top of the photo. `size` is the displayed picture size.
struct FieldCoverLayer: View {
    let frame: FieldEditor.Frame
    let editor: FieldEditor
    let size: CGSize

    @State private var dragStart: CGPoint?
    @State private var dragNow: CGPoint?
    @State private var brushPoints: [CGPoint] = []
    @State private var action: DragAction?

    private var sourceToView: CGAffineTransform {
        frame.preview.sourceToView.concatenating(.init(scaleX: size.width, y: size.height))
    }
    private var viewToSource: CGAffineTransform { sourceToView.inverted() }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Shapes the render has not caught up with yet are drawn here, opaque.
            Canvas { context, _ in
                for shape in editor.edits.shapes where !frame.edits.shapes.contains(shape) {
                    if case .mask = shape.kind { continue }
                    if let path = viewPath(shape) { context.fill(path, with: .color(.black)) }
                }
                if let draft = draftShape(), let path = viewPath(draft) {
                    context.fill(path, with: .color(.black))
                }
                if !editor.polygonDraft.isEmpty {
                    var line = Path()
                    line.addLines(editor.polygonDraft.map { $0.applying(sourceToView) })
                    context.stroke(line, with: .color(DS.focus), style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                    for point in editor.polygonDraft {
                        let p = point.applying(sourceToView)
                        context.fill(Path(ellipseIn: CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)), with: .color(DS.focus))
                    }
                }
                if editor.coverMode == .text {
                    for polygon in editor.textProposals {
                        var path = Path()
                        path.addLines(polygon.map { $0.applying(sourceToView) })
                        path.closeSubpath()
                        context.stroke(path, with: .color(DS.focus), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    }
                }
                if editor.coverMode == .keep {
                    for mask in editor.keptMasks {
                        let box = CGRect(x: 0, y: 0, width: 1, height: 1).applying(maskBounds(mask)).applying(sourceToView)
                        context.stroke(Path(box), with: .color(DS.focus), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    }
                }
                if editor.showOutlines {
                    for shape in editor.edits.shapes {
                        if let path = viewPath(shape) { context.stroke(path, with: .color(DS.focus), lineWidth: 1.5) }
                    }
                }
                if let id = editor.selectedShape, let box = viewBounds(id) {
                    context.stroke(Path(box), with: .color(DS.focus), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    context.fill(Path(ellipseIn: CGRect(x: box.maxX - 11, y: box.maxY - 11, width: 22, height: 22)),
                                 with: .color(DS.focus))
                }
            }
            .allowsHitTesting(false)
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
        .gesture(drawing, including: editor.coverMode == .select && editor.edits.shapes.isEmpty ? .none : .all)
        .simultaneousGesture(tapping, including: tapEnabled ? .all : .none)
        .accessibilityHidden(true)
    }

    private var tapEnabled: Bool { true }

    // MARK: Gestures

    /// What the current drag does, decided at its first movement.
    private enum DragAction {
        case none
        case draw
        case move(id: Int, last: CGPoint)
        case resize(original: FieldShape, anchor: CGPoint, box: CGRect, from: CGPoint)
    }

    private var drawing: some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .local)
            .onChanged { value in
                if action == nil { action = begin(at: value.startLocation) }
                switch action {
                case .move(let id, let last):
                    // Follow the finger live; the history got one step when the drag began.
                    editor.moveShapeLive(id, by: inView(CGAffineTransform(translationX: value.location.x - last.x,
                                                                          y: value.location.y - last.y)))
                    action = .move(id: id, last: value.location)
                case .resize(let original, let anchor, let box, let from):
                    let w = max(12, box.width + value.location.x - from.x)
                    let h = max(12, box.height + value.location.y - from.y)
                    let s = CGAffineTransform(translationX: -anchor.x, y: -anchor.y)
                        .concatenating(.init(scaleX: w / max(box.width, 1), y: h / max(box.height, 1)))
                        .concatenating(.init(translationX: anchor.x, y: anchor.y))
                    editor.setShapeLive(original.applying(inView(s)))
                case .draw:
                    switch editor.coverMode {
                    case .face, .rectangle, .ellipse:
                        dragStart = value.startLocation
                        dragNow = value.location
                    case .brush:
                        if brushPoints.isEmpty { brushPoints = [value.startLocation] }
                        brushPoints.append(value.location)
                    default:
                        break
                    }
                default:
                    break
                }
            }
            .onEnded { value in
                defer { dragStart = nil; dragNow = nil; brushPoints = []; action = nil }
                guard case .draw = action else { return }
                switch editor.coverMode {
                case .face, .rectangle, .ellipse, .brush:
                    dragNow = value.location
                    if editor.coverMode != .brush { dragStart = value.startLocation }
                    else { brushPoints.append(value.location) }
                    if let shape = draftShape() {
                        let id = editor.addShape(shape.role, shape.kind)
                        if editor.coverMode != .brush { editor.selectedShape = id }
                    }
                default:
                    break
                }
            }
    }

    /// A drag on the selected cover's corner resizes it; a drag on any cover moves it (in every mode);
    /// elsewhere the drawing tools draw.
    private func begin(at start: CGPoint) -> DragAction {
        if let id = editor.selectedShape, let box = viewBounds(id),
           let original = editor.edits.shapes.first(where: { $0.id == id }),
           hypot(start.x - box.maxX, start.y - box.maxY) < 36 {
            editor.beginShapeEdit()
            return .resize(original: original, anchor: CGPoint(x: box.minX, y: box.minY), box: box, from: start)
        }
        if editor.coverMode != .polygon, let id = hitShape(start) {
            editor.selectedShape = id
            editor.beginShapeEdit()
            return .move(id: id, last: start)
        }
        return [.face, .rectangle, .ellipse, .brush].contains(editor.coverMode) ? .draw : .none
    }

    private var tapping: some Gesture {
        SpatialTapGesture(coordinateSpace: .local).onEnded { value in
            let point = value.location.applying(viewToSource)
            switch editor.coverMode {
            case .select, .face, .rectangle, .ellipse, .brush:
                editor.selectedShape = hitShape(value.location)
            case .keep:
                editor.toggleKeep(at: point)
            case .polygon:
                if editor.polygonDraft.count >= 3, let first = editor.polygonDraft.first {
                    let p = first.applying(sourceToView)
                    if hypot(p.x - value.location.x, p.y - value.location.y) < 22 { editor.finishPolygon(); return }
                }
                editor.polygonDraft.append(point)
            case .text:
                if let index = editor.textProposals.lastIndex(where: { polygon in
                    var path = Path()
                    path.addLines(polygon.map { $0.applying(sourceToView) })
                    path.closeSubpath()
                    return path.contains(value.location) || path.boundingRect.insetBy(dx: -8, dy: -8).contains(value.location)
                }) {
                    editor.coverText(index)
                }
            case .person:
                editor.coverSubject(at: point)
            default:
                break
            }
        }
    }

    // MARK: Geometry

    /// A view-space transform expressed in source coordinates.
    private func inView(_ t: CGAffineTransform) -> CGAffineTransform {
        sourceToView.concatenating(t).concatenating(viewToSource)
    }

    private func draftShape() -> FieldShape? {
        let next = editor.edits.nextShapeID
        switch editor.coverMode {
        case .face, .rectangle:
            guard let a = dragStart, let b = dragNow, abs(a.x - b.x) > 3, abs(a.y - b.y) > 3 else { return nil }
            let r = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            let corners = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                           CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)].map { $0.applying(viewToSource) }
            return FieldShape(id: next, role: editor.coverMode == .face ? .face : .rectangle, kind: .polygon(corners))
        case .ellipse:
            guard let a = dragStart, let b = dragNow, abs(a.x - b.x) > 3, abs(a.y - b.y) > 3 else { return nil }
            let unit = CGAffineTransform(scaleX: abs(a.x - b.x) / 2, y: abs(a.y - b.y) / 2)
                .concatenating(.init(translationX: (a.x + b.x) / 2, y: (a.y + b.y) / 2))
            return FieldShape(id: next, role: .ellipse, kind: .ellipse(unit.concatenating(viewToSource)))
        case .brush:
            guard !brushPoints.isEmpty else { return nil }
            return FieldShape(id: next, role: .brush,
                              kind: .stroke(brushPoints.map { $0.applying(viewToSource) }, width: editor.brushWidth))
        default:
            return nil
        }
    }

    private func viewPath(_ shape: FieldShape) -> Path? {
        let size = frame.preview.sourceSize
        guard size.width > 0 else { return nil }
        if case .mask = shape.kind {
            let box = shape.bounds(sourceSize: size).applying(sourceToView)
            return Path(box)
        }
        guard let path = shape.path(sourceSize: size) else { return nil }
        var t = CGAffineTransform(scaleX: 1 / size.width, y: 1 / size.height).concatenating(sourceToView)
        return path.copy(using: &t).map { Path($0) }
    }

    /// The bounding box of a mask's covered area, as a transform of the unit square (for outlines).
    private func maskBounds(_ mask: FieldMask) -> CGAffineTransform {
        let box = FieldSceneDetection.coveredBounds(mask)
        return CGAffineTransform(scaleX: box.width, y: box.height).concatenating(.init(translationX: box.minX, y: box.minY))
    }

    private func viewBounds(_ id: Int) -> CGRect? {
        guard let shape = editor.edits.shapes.first(where: { $0.id == id }) else { return nil }
        if case .mask = shape.kind {
            return shape.bounds(sourceSize: frame.preview.sourceSize).applying(sourceToView)
        }
        return viewPath(shape)?.boundingRect
    }

    private func hitShape(_ location: CGPoint) -> Int? {
        editor.edits.shapes.reversed().first { shape in
            if case .mask(let mask, let t) = shape.kind {
                let unit = location.applying(viewToSource).applying(t.inverted())
                return FieldSceneDetection.mask(at: unit, in: [mask]) != nil
            }
            guard let path = viewPath(shape) else { return false }
            return path.contains(location) || path.boundingRect.insetBy(dx: -14, dy: -14).contains(location)
        }?.id
    }
}
