import CoreGraphics
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class FieldEditor {
    struct Frame {
        let preview: FieldPreview
        let edits: FieldEdits
        let grade: Grade?
        let revision: UInt64
    }

    enum InputError: Error {
        case missingImage
    }

    private(set) var frame: Frame?
    private var pendingFrame: Frame?
    private(set) var backdrop: CGImage?
    private(set) var photoID = UUID()
    private(set) var isOpening = false
    private(set) var isCheckingFaces = false
    private(set) var isExporting = false
    private(set) var isRendering = false
    private(set) var message: String?
    private(set) var edits = FieldEdits()
    var format = FieldExportFormat.heic

    // Scene covers (F3)
    enum CoverMode: String, CaseIterable, Sendable { case select, face, rectangle, ellipse, polygon, brush, text, person, keep }
    var coverMode = CoverMode.select { didSet { if coverMode != oldValue { polygonDraft = []; selectedShape = nil; keptMasks = [] } } }
    /// "Keep people" mode: the people chosen to stay visible.
    private(set) var keptMasks: [FieldMask] = []
    var selectedShape: Int?
    var showOutlines = false
    /// Brush width as a fraction of the source's longer side.
    var brushWidth: CGFloat = 0.03
    var polygonDraft: [CGPoint] = []
    private(set) var textProposals: [[CGPoint]] = []
    private(set) var isFindingText = false
    private(set) var isFindingPeople = false
    @ObservationIgnored private var undoStack: [FieldCoverState] = []
    @ObservationIgnored private var redoStack: [FieldCoverState] = []
    private(set) var canUndo = false
    private(set) var canRedo = false
    @ObservationIgnored private var instances: FieldSceneDetection.Instances?
    /// Lets a test open a given tool group in the panel.
    var requestedTool: String?

    // Batch (several photos imported at once). Every photo must have been shown, fully checked, before export.
    struct Source: Sendable {
        let typeHint: UTType?
        let load: @Sendable () async throws -> Data
    }
    struct BatchItem: Identifiable {
        let id = UUID()
        let source: Source
        var photo: FieldPhoto?
        var prediction: Grade?
        var edits = FieldEdits()
        var reviewed = false
        var failed = false
        /// Already saved by an export that stopped part-way: a retry does not add it again.
        var exported = false
        /// Covered only: made from a fully covered render, never from the source. Nil (a warning icon) for a photo
        /// whose face check failed or found nobody, until the user has reviewed it.
        var thumbnail: CGImage?
        var undo: [FieldCoverState] = []
        var redo: [FieldCoverState] = []

        /// A face check that failed or found nobody: the photo must go through the review step first.
        var needsReview: Bool { photo.map { $0.detectionFailed || $0.faces.isEmpty } ?? false }
    }
    static let batchLimit = 20
    private(set) var items: [BatchItem] = []
    private(set) var current = 0
    private(set) var exportProgress: Int?
    @ObservationIgnored private var batchID = UUID()
    @ObservationIgnored private var batchTask: Task<Void, Never>?
    @ObservationIgnored private var textTask: Task<Void, Never>?
    @ObservationIgnored private var peopleTask: Task<Void, Never>?

    @ObservationIgnored private var photo: FieldPhoto?
    @ObservationIgnored private var prediction: Grade?
    @ObservationIgnored private var toneIsReady = false
    @ObservationIgnored private var revision: UInt64 = 0
    @ObservationIgnored private var awaitingInitialFrame = false
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var detectionTask: Task<Void, Never>?
    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var toneTask: Task<Void, Never>?

    #if FIELD_TEST_HOOKS
    @ObservationIgnored private var fixture = false
    @ObservationIgnored private var benchmark = false
    @ObservationIgnored private var benchmarkTapsFinished = false
    @ObservationIgnored private var importStarted: ContinuousClock.Instant?
    @ObservationIgnored private var initialPresented: ContinuousClock.Instant?
    @ObservationIgnored private var toneRevision: UInt64?
    private enum TapMode: String { case uncover, cover }
    private struct TapMeasurement {
        let mode: TapMode
        let face: Int
        let started: ContinuousClock.Instant
        let revision: UInt64
    }
    @ObservationIgnored private var tapMeasurement: TapMeasurement?
    #endif

    var needsInitialReview: Bool { pendingFrame != nil }
    var detectionFailed: Bool { photo?.detectionFailed ?? false }
    var faceCount: Int { photo?.faces.count ?? 0 }
    var photoReady: Bool { frame != nil && !isExporting }
    var canSave: Bool { photoReady && !isCheckingFaces && !isRendering && frame?.edits == edits }
    var isBatch: Bool { items.count > 1 }
    var reviewedCount: Int { items.filter(\.reviewed).count }
    /// A batch exports only when every photo has been opened after its face check finished.
    /// Photos of a batch still to export (not failed to open, not already saved).
    var exportable: [Int] { items.indices.filter { !items[$0].failed && !items[$0].exported } }
    var failedCount: Int { items.filter(\.failed).count }
    var canExport: Bool {
        guard canSave else { return false }
        guard isBatch else { return true }
        let open = exportable
        return !open.isEmpty && open.contains(current) && open.allSatisfy { items[$0].reviewed && items[$0].photo != nil }
    }

    var handFaceCount: Int { edits.shapes.filter { $0.role == .face }.count }
    var sourceSize: CGSize { photo?.size ?? .zero }

    var faceStatus: String {
        if detectionFailed {
            switch faceCount {
            case 0: return FieldStrings.text("face.failed")
            case 1: return FieldStrings.text("face.partial_one", count: faceCount)
            default: return FieldStrings.text("face.partial_many", count: faceCount)
            }
        }
        let found = faceCount == 0 ? FieldStrings.text("face.none")
            : FieldStrings.text(faceCount == 1 ? "face.found_one" : "face.found_many", count: faceCount)
        let added = handFaceCount
        return added == 0 ? found : found + " " + FieldStrings.text("face.added", count: added)
    }

    func openFile(_ url: URL) {
        open(typeHint: UTType(filenameExtension: url.pathExtension)) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try Data(contentsOf: url)
        }
    }

    func open(typeHint: UTType? = nil, keepBatch: Bool = false, _ data: @escaping @Sendable () async throws -> Data) {
        guard !isExporting else { return }
        close(keepBatch: keepBatch)
        isOpening = true
        isCheckingFaces = true
        #if FIELD_TEST_HOOKS
        importStarted = .now
        #endif
        let id = photoID
        let initial = edits
        importTask = Task {
            do {
                let prepared = try await Self.work {
                    try FieldPhotoPipeline.prepareImport(try await data(), typeHint: typeHint)
                }
                guard photoID == id else { return }
                startTone(prepared)
                let (photo, preview) = try await Self.work {
                    let photo = FieldPhotoPipeline.detectFirst(prepared)
                    try Task.checkCancellation()
                    return (photo, try FieldPhotoPipeline.preview(photo, edits: initial, prediction: nil))
                }
                guard photoID == id else { return }
                self.photo = photo
                revision += 1
                let first = Frame(preview: preview, edits: initial, grade: nil, revision: revision)
                if photo.detectionFailed || photo.faces.isEmpty {
                    pendingFrame = first
                } else {
                    isOpening = false
                    showInitialFrame(first)
                }
                startDetection(photo)
                importTask = nil
            } catch {
                guard photoID == id else { return }
                if isBatch {
                    failCurrent("status.open_failed")
                    return
                }
                close()
                showOpenFailure()
                #if FIELD_TEST_HOOKS
                if benchmark { Self.emit("FIELD_METRIC failure=import"); exit(1) }
                #endif
            }
        }
    }

    func showOpenFailure() {
        isOpening = false
        message = "status.open_failed"
    }

    func close(keepBatch: Bool = false) {
        if !keepBatch {
            batchTask?.cancel()
            batchTask = nil
            batchID = UUID()
            items = []
            current = 0
            exportProgress = nil
        }
        importTask?.cancel()
        detectionTask?.cancel()
        renderTask?.cancel()
        toneTask?.cancel()
        importTask = nil
        detectionTask = nil
        renderTask = nil
        toneTask = nil
        photoID = UUID()
        photo = nil
        frame = nil
        pendingFrame = nil
        backdrop = nil
        edits = FieldEdits()
        textTask?.cancel()
        peopleTask?.cancel()
        textTask = nil
        peopleTask = nil
        instances = nil
        textProposals = []
        isFindingText = false
        isFindingPeople = false
        undoStack = []
        redoStack = []
        canUndo = false
        canRedo = false
        selectedShape = nil
        polygonDraft = []
        coverMode = .select
        prediction = nil
        toneIsReady = false
        isOpening = false
        isCheckingFaces = false
        isRendering = false
        awaitingInitialFrame = false
        message = nil
        #if FIELD_TEST_HOOKS
        initialPresented = nil
        toneRevision = nil
        tapMeasurement = nil
        benchmarkTapsFinished = false
        #endif
    }

    func reviewPhoto() {
        guard !isCheckingFaces, let pendingFrame else { return }
        self.pendingFrame = nil
        showInitialFrame(pendingFrame)
    }

    private func showInitialFrame(_ first: Frame) {
        awaitingInitialFrame = true
        frame = first
        if !isCheckingFaces, !detectionFailed, faceCount > 0 {
            backdrop = FieldBackdrop.thumbnail(first.preview.image)
        }
    }

    func change(_ update: (inout FieldEdits) -> Void) {
        guard photoReady else { return }
        let previous = edits
        update(&edits)
        if previous != edits {
            message = nil
            requestRender()
        }
    }

    func toggleFace(_ id: Int) {
        changeCovers {
            if $0.uncovered.remove(id) == nil { $0.uncovered.insert(id) }
        }
    }

    func coverAll() {
        changeCovers { $0.uncovered.removeAll() }
    }

    /// Every cover change goes through here so it can be undone (at most 100 steps are kept).
    func changeCovers(_ update: (inout FieldCoverState) -> Void) {
        guard photoReady else { return }
        let previous = edits.coverState
        var next = previous
        update(&next)
        guard next != previous else { return }
        undoStack.append(previous)
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
        updateHistoryFlags()
        change { $0.coverState = next }
    }

    func undo() {
        guard photoReady, let last = undoStack.popLast() else { return }
        redoStack.append(edits.coverState)
        updateHistoryFlags()
        selectedShape = nil
        change { $0.coverState = last }
    }

    func redo() {
        guard photoReady, let next = redoStack.popLast() else { return }
        undoStack.append(edits.coverState)
        updateHistoryFlags()
        selectedShape = nil
        change { $0.coverState = next }
    }

    private func updateHistoryFlags() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    @discardableResult
    func addShape(_ role: FieldShape.Role, _ kind: FieldShape.Kind) -> Int? {
        var added: Int?
        changeCovers {
            let id = $0.nextShapeID
            $0.nextShapeID += 1
            $0.shapes.append(FieldShape(id: id, role: role, kind: kind))
            added = id
        }
        return added
    }

    func transformShape(_ id: Int, by transform: CGAffineTransform) {
        changeCovers { state in
            guard let index = state.shapes.firstIndex(where: { $0.id == id }) else { return }
            state.shapes[index] = state.shapes[index].applying(transform)
        }
    }

    /// A live edit (moving or resizing with the finger): one history step when it starts, then no more.
    func beginShapeEdit() {
        guard photoReady else { return }
        undoStack.append(edits.coverState)
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
        updateHistoryFlags()
    }

    func moveShapeLive(_ id: Int, by transform: CGAffineTransform) {
        change { state in
            guard let index = state.shapes.firstIndex(where: { $0.id == id }) else { return }
            state.shapes[index] = state.shapes[index].applying(transform)
        }
    }

    func setShapeLive(_ shape: FieldShape) {
        change { state in
            guard let index = state.shapes.firstIndex(where: { $0.id == shape.id }) else { return }
            state.shapes[index] = shape
        }
    }

    func deleteSelected() {
        guard let id = selectedShape else { return }
        selectedShape = nil
        changeCovers { $0.shapes.removeAll { $0.id == id } }
    }

    func finishPolygon() {
        let points = polygonDraft
        polygonDraft = []
        guard points.count >= 3 else { return }
        addShape(.polygon, .polygon(points))
    }

    // MARK: Text finder

    func findText() {
        guard photoReady, !isFindingText, let photo else { return }
        let id = photoID
        isFindingText = true
        textProposals = []
        textTask = Task {
            do {
                try await Self.work {
                    let raster = try FieldPhotoPipeline.uprightRaster(photo, maxSide: 4096)
                    try await FieldSceneDetection.text(in: raster) { [weak self] lines in
                        await self?.publishText(lines, id: id)
                    }
                }
            } catch {}
            guard photoID == id else { return }
            isFindingText = false
            textTask = nil
            if textProposals.isEmpty { message = "cover.text_none" }
        }
    }

    private func publishText(_ lines: [[CGPoint]], id: UUID) {
        guard photoID == id, !lines.isEmpty else { return }
        let covered = Set(edits.shapes.compactMap { shape -> [CGPoint]? in
            if case .polygon(let points) = shape.kind, shape.role == .text { return points }
            return nil
        }.map { "\($0)" })
        textProposals = FieldSceneDetection.merge(textProposals, lines).filter { !covered.contains("\($0)") }
    }

    func coverText(_ index: Int) {
        guard textProposals.indices.contains(index) else { return }
        let polygon = textProposals.remove(at: index)
        addShape(.text, .polygon(polygon))
    }

    func coverAllText() {
        let all = textProposals
        guard !all.isEmpty else { return }
        textProposals = []
        changeCovers { state in
            for polygon in all {
                state.shapes.append(FieldShape(id: state.nextShapeID, role: .text, kind: .polygon(polygon)))
                state.nextShapeID += 1
            }
        }
    }

    // MARK: People and objects

    private func withInstances(_ body: @escaping (FieldSceneDetection.Instances) -> Void) {
        if let instances { body(instances); return }
        guard photoReady, !isFindingPeople, let photo else { return }
        let id = photoID
        isFindingPeople = true
        peopleTask = Task {
            let result = try? await Self.work {
                try FieldSceneDetection.instances(in: FieldPhotoPipeline.uprightRaster(photo, maxSide: FieldPhotoPipeline.previewSide))
            }
            guard photoID == id else { return }
            isFindingPeople = false
            peopleTask = nil
            guard let result else { message = "cover.person_unavailable"; return }
            instances = result
            body(result)
        }
    }

    /// Cover the person (or, failing that, the object) under a normalized source point.
    func coverSubject(at point: CGPoint) {
        withInstances { [weak self] found in
            guard let self else { return }
            if let mask = FieldSceneDetection.mask(at: point, in: found.people) {
                self.addShape(.person, .mask(mask, transform: .identity))
            } else if let everyone = found.everyone, let mask = FieldSceneDetection.component(at: point, in: everyone) {
                self.addShape(.person, .mask(mask, transform: .identity))
            } else if let mask = FieldSceneDetection.mask(at: point, in: found.objects) {
                self.addShape(.person, .mask(mask, transform: .identity))
            } else {
                self.message = "cover.person_none"
            }
        }
    }

    /// "Keep people": tap a person to keep (or no longer keep) them visible.
    func toggleKeep(at point: CGPoint) {
        withInstances { [weak self] found in
            guard let self else { return }
            let mask = FieldSceneDetection.mask(at: point, in: found.people)
                ?? found.everyone.flatMap { FieldSceneDetection.component(at: point, in: $0) }
            guard let mask else { self.message = "cover.person_none"; return }
            // A crowd component is rebuilt on every tap; compare by the area it covers.
            if let index = self.keptMasks.firstIndex(where: {
                $0 === mask || FieldSceneDetection.coveredBounds($0) == FieldSceneDetection.coveredBounds(mask)
            }) {
                self.keptMasks.remove(at: index)
            } else {
                self.keptMasks.append(mask)
            }
        }
    }

    /// Cover everything except the chosen people (all people when none was chosen).
    func coverAllButKept() {
        let chosen = keptMasks
        withInstances { [weak self] found in
            guard let self else { return }
            let keep = chosen.isEmpty ? (found.everyone.map { [$0] } ?? []) + found.people : chosen
            guard let first = keep.first,
                  let inverse = FieldSceneDetection.inverse(of: keep, size: CGSize(width: first.image.width,
                                                                                    height: first.image.height))
            else { self.message = "cover.person_none"; return }
            self.addShape(.background, .mask(inverse, transform: .identity))
            self.keptMasks = []
        }
    }

    /// Cover everything except the people found in the photo.
    func coverBackground() {
        withInstances { [weak self] found in
            guard let self else { return }
            let keep = found.everyone.map { [$0] + found.people } ?? found.people
            guard let first = keep.first,
                  let inverse = FieldSceneDetection.inverse(of: keep,
                                                            size: CGSize(width: first.image.width, height: first.image.height))
            else { self.message = "cover.person_none"; return }
            self.addShape(.background, .mask(inverse, transform: .identity))
        }
    }

    #if FIELD_TEST_HOOKS
    func testInstances() async -> FieldSceneDetection.Instances? {
        guard let photo else { return nil }
        return try? await Self.work {
            try FieldSceneDetection.instances(in: FieldPhotoPipeline.uprightRaster(photo, maxSide: FieldPhotoPipeline.previewSide))
        }
    }
    #endif

    func presented(_ visibleRevision: UInt64) {
        guard frame?.revision == visibleRevision else { return }
        markReviewedIfShown()
        if awaitingInitialFrame {
            awaitingInitialFrame = false
            #if FIELD_TEST_HOOKS
            if fixture, let importStarted {
                let now = ContinuousClock.now
                Self.emit("FIELD_METRIC initial_ms=\(Self.milliseconds(from: importStarted, to: now)) scanning=\(isCheckingFaces ? 1 : 0) export_enabled=\(canSave ? 1 : 0)")
                initialPresented = now
            }
            #endif
            renderToneIfReady()
        }
        #if FIELD_TEST_HOOKS
        if fixture, let initialPresented, toneRevision == visibleRevision {
            Self.emit("FIELD_METRIC tone_ms=\(Self.milliseconds(from: initialPresented)) applied=\(prediction != nil ? 1 : 0)")
            self.initialPresented = nil
            guard benchmark else { return }
            guard let id = frame?.preview.faceRegions.first?.id else {
                Self.emit("FIELD_METRIC failure=no_face_for_tap")
                exit(1)
            }
            measureTap(on: id, mode: .uncover)
        } else if benchmark, let tapMeasurement, tapMeasurement.revision == visibleRevision {
            Self.emit("FIELD_METRIC tap_ms=\(Self.milliseconds(from: tapMeasurement.started)) mode=\(tapMeasurement.mode.rawValue)")
            self.tapMeasurement = nil
            if tapMeasurement.mode == .uncover {
                measureTap(on: tapMeasurement.face, mode: .cover)
            } else {
                benchmarkTapsFinished = true
                benchmarkExport()
            }
        }
        #endif
    }

    /// One photo to export: the detected photo, its edits and the tone it was shown with.
    struct ExportJob: @unchecked Sendable {
        let photo: FieldPhoto
        let edits: FieldEdits
        let grade: Grade?
        var index = 0
    }

    /// The current photo, or every photo of a batch (the current one with its latest shown state).
    private func exportJobs() -> [ExportJob]? {
        guard canExport, let photo, let frame else { return nil }
        let shown = ExportJob(photo: photo, edits: frame.edits, grade: frame.grade)
        guard isBatch else { return [shown] }
        stash()
        var jobs: [ExportJob] = []
        for index in exportable {
            if index == current {
                var job = shown
                job.index = index
                jobs.append(job)
                continue
            }
            guard let itemPhoto = items[index].photo else { return nil }
            let item = items[index]
            jobs.append(ExportJob(photo: itemPhoto, edits: item.edits, grade: item.edits.neutral ? item.prediction : nil,
                                  index: index))
        }
        return jobs
    }

    func save() {
        guard let jobs = exportJobs() else { return }
        let format = format
        isExporting = true
        message = nil
        let batch = jobs.count > 1
        Task {
            var saved = 0
            do {
                for job in jobs {
                    if batch { exportProgress = saved + 1 }
                    let data = try await Self.work {
                        try FieldPhotoPipeline.encode(job.photo, edits: job.edits, prediction: job.grade, format: format)
                    }
                    try await FieldPhotoPipeline.save(data, format: format)
                    saved += 1
                    if batch, items.indices.contains(job.index) { items[job.index].exported = true }
                }
                close()
                message = batch ? "batch.saved" : "status.saved"
                savedCount = saved
            } catch {
                if case FieldPhotoPipeline.Failure.permission = error, saved == 0 {
                    message = "status.save_permission"
                } else if batch, saved > 0 {
                    // Photos already added cannot be taken back by the app; say how many went in.
                    message = "batch.save_failed"
                    savedCount = saved
                } else {
                    message = "status.save_failed"
                }
                if !batch, let first = jobs.first, first.edits.neutral, first.grade == nil, prediction != nil { requestRender() }
            }
            exportProgress = nil
            isExporting = false
        }
    }

    /// How many photos the last export saved (for the status line of a batch).
    private(set) var savedCount = 0

    struct EncryptedResult: Sendable {
        let words: [String]
        /// Independent key: the sealed files wait under hidden names until the words are confirmed.
        let pending: [URL]
        let date: Date
    }

    func report(_ key: String?) { message = key }

    func exportEncrypted(makeBatch: @escaping @Sendable () throws -> (FieldEncryptedStore.Batch, [String])) async throws -> EncryptedResult {
        guard let jobs = exportJobs() else { throw FieldEncryptionError.storage }
        let format = format
        isExporting = true
        message = nil
        defer { isExporting = false; exportProgress = nil }
        let (batch, words) = try await Self.work { try makeBatch() }
        var written: [URL] = []
        do {
            for (index, job) in jobs.enumerated() {
                if jobs.count > 1 { exportProgress = index + 1 }
                let url = try await Self.work {
                    try Task.checkCancellation()
                    var encoded = try FieldPhotoPipeline.encryptedPhoto(job.photo, edits: job.edits,
                                                                       prediction: job.grade, format: format, date: batch.date)
                    defer { encoded.image.fieldWipe() }
                    return try FieldEncryptedStore.save(encoded, batch: batch, publish: words.isEmpty)
                }
                written.append(url)
                if words.isEmpty, jobs.count > 1, items.indices.contains(job.index) { items[job.index].exported = true }
            }
        } catch {
            // Independent key: nothing is kept unless every photo is sealed and the words are then confirmed.
            if !words.isEmpty { written.forEach(FieldEncryptedStore.discard) }
            if jobs.count > 1, words.isEmpty, !written.isEmpty {
                // Device level: the files written stay; a retry only adds the rest.
                savedCount = written.count
                message = "enc.saved_partial"
            }
            throw error
        }
        let count = jobs.count
        close()
        savedCount = count
        message = words.isEmpty ? (count > 1 ? "enc.saved_many" : "enc.saved") : nil
        return EncryptedResult(words: words, pending: words.isEmpty ? [] : written, date: batch.date)
    }

    // MARK: Batch

    /// Open several photos. The first one is shown as soon as its faces are covered; the others are
    /// prepared one after another in the background (face check, tone, covered thumbnail).
    func openBatch(_ sources: [Source], note: String? = nil) {
        guard !sources.isEmpty, !isExporting else { return }
        guard sources.count > 1 else {
            open(typeHint: sources[0].typeHint, sources[0].load)
            if let note { message = note }
            return
        }
        close()
        let limited = Array(sources.prefix(Self.batchLimit))
        items = limited.map { BatchItem(source: $0) }
        current = 0
        let id = batchID
        open(typeHint: limited[0].typeHint, keepBatch: true, limited[0].load)
        if sources.count > Self.batchLimit {
            message = "batch.limited"
            savedCount = Self.batchLimit
        } else if let note {
            message = note
        }
        batchTask = Task(priority: .utility) { [weak self] in
            for index in 1..<limited.count {
                guard let self, self.batchID == id else { return }
                let source = limited[index]
                do {
                    let (photo, grade, thumbnail) = try await Self.work(priority: .utility) {
                        let prepared = try FieldPhotoPipeline.prepareImport(try await source.load(), typeHint: source.typeHint)
                        let checked = try await FieldPhotoPipeline.finishDetection(FieldPhotoPipeline.detectFirst(prepared))
                        let grade = FieldPhotoPipeline.predict(prepared)
                        // No picture at all for a photo whose face check failed or found nobody.
                        guard !checked.detectionFailed, !checked.faces.isEmpty else { return (checked, grade, CGImage?.none) }
                        let preview = try FieldPhotoPipeline.preview(checked, edits: FieldEdits(), prediction: grade)
                        return (checked, grade, FieldBackdrop.thumbnail(preview.image))
                    }
                    guard self.batchID == id, self.items.indices.contains(index) else { return }
                    self.items[index].photo = photo
                    self.items[index].prediction = grade
                    self.items[index].thumbnail = thumbnail
                } catch {
                    guard self.batchID == id, self.items.indices.contains(index) else { return }
                    if error is CancellationError { return }
                    self.items[index].failed = true
                }
                self.showNextIfIdle()
            }
        }
    }

    /// Switching keeps each photo's covers, edits and history; it waits until the shown photo is fully checked.
    var canSwitch: Bool {
        isBatch && !isExporting && !isCheckingFaces && !isRendering && !isOpening && (toneIsReady || items[safe: current]?.failed == true)
    }

    func switchTo(_ index: Int) {
        guard canSwitch, index != current, items.indices.contains(index), !items[index].failed,
              let target = items[index].photo else { return }
        stash()
        current = index
        show(target, item: items[index])
    }

    /// Keep the shown photo's state in its batch item.
    private func stash() {
        guard isBatch, items.indices.contains(current), !items[current].failed, let photo else { return }
        items[current].photo = photo
        items[current].prediction = prediction
        items[current].edits = edits
        items[current].undo = undoStack
        items[current].redo = redoStack
        if let frame, let thumbnail = coveredThumbnail(frame, photo: photo) { items[current].thumbnail = thumbnail }
    }

    /// A thumbnail of the photo with every face covered again, whatever the user uncovered; none when the
    /// face check failed or found nobody.
    private func coveredThumbnail(_ frame: Frame, photo: FieldPhoto) -> CGImage? {
        guard !photo.detectionFailed, !photo.faces.isEmpty else { return nil }
        var covered = frame.edits
        covered.uncovered.removeAll()
        let image = covered == frame.edits ? frame.preview.image
            : (try? FieldPhotoPipeline.updateCovers(frame.preview, edits: covered).image)
        return image.flatMap(FieldBackdrop.thumbnail)
    }

    private func markReviewedIfShown() {
        guard isBatch, items.indices.contains(current), let frame, pendingFrame == nil, !isCheckingFaces,
              let photo, photo.detectionComplete else { return }
        items[current].photo = photo
        items[current].reviewed = true
        if let thumbnail = coveredThumbnail(frame, photo: photo) {
            items[current].thumbnail = thumbnail
            if backdrop == nil { backdrop = thumbnail }
        }
    }

    /// The shown photo of a batch failed (to open or to render): keep the batch, mark it, show another one.
    private func failCurrent(_ key: String) {
        guard isBatch, items.indices.contains(current) else { return }
        items[current].failed = true
        close(keepBatch: true)
        message = key
        showNextIfIdle()
    }

    /// When nothing is shown, show the next photo of the batch that is ready.
    private func showNextIfIdle() {
        guard isBatch, frame == nil, pendingFrame == nil, !isOpening, !isExporting,
              items.indices.contains(current), items[current].failed else { return }
        let order = Array(items.indices[current...]) + Array(items.indices[..<current])
        guard let next = order.first(where: { !items[$0].failed && items[$0].photo != nil }),
              let photo = items[next].photo else { return }
        current = next
        let note = message
        show(photo, item: items[next])
        message = note
    }

    /// Show an already checked photo of the batch without decoding or detecting again. A photo whose face
    /// check failed or found nobody goes through the same review page as a single photo.
    private func show(_ photo: FieldPhoto, item: BatchItem) {
        importTask?.cancel()
        detectionTask?.cancel()
        renderTask?.cancel()
        toneTask?.cancel()
        textTask?.cancel()
        peopleTask?.cancel()
        importTask = nil; detectionTask = nil; renderTask = nil; toneTask = nil; textTask = nil; peopleTask = nil
        photoID = UUID()
        frame = nil
        pendingFrame = nil
        backdrop = nil
        self.photo = photo
        edits = item.edits
        prediction = item.prediction
        toneIsReady = true
        isOpening = true
        isCheckingFaces = false
        awaitingInitialFrame = false
        instances = nil
        textProposals = []
        isFindingText = false
        isFindingPeople = false
        undoStack = item.undo
        redoStack = item.redo
        updateHistoryFlags()
        selectedShape = nil
        polygonDraft = []
        coverMode = .select
        keptMasks = []
        message = nil
        let id = photoID
        let snapshot = edits
        let grade = snapshot.neutral ? prediction : nil
        isRendering = true
        revision += 1
        let requested = revision
        renderTask = Task {
            let preview = try? await Self.work { try FieldPhotoPipeline.preview(photo, edits: snapshot, prediction: grade) }
            guard photoID == id else { return }
            isRendering = false
            renderTask = nil
            isOpening = false
            guard let preview else { failCurrent("status.preview_failed"); return }
            let shown = Frame(preview: preview, edits: snapshot, grade: grade, revision: requested)
            if (photo.detectionFailed || photo.faces.isEmpty) && !item.reviewed {
                pendingFrame = shown
            } else {
                frame = shown
                backdrop = coveredThumbnail(shown, photo: photo)
                if edits != snapshot { requestRender() }
            }
        }
    }

    private func startDetection(_ first: FieldPhoto) {
        let id = photoID
        // A photo waiting for its first frame is in the user's foreground work.
        let priority: TaskPriority = frame == nil ? .userInitiated : .utility
        detectionTask = Task(priority: priority) {
            do {
                let checked = try await Self.work(priority: priority) { [weak self] in
                    try await FieldPhotoPipeline.finishDetection(first) { [weak self] partial in
                        guard let self else { throw CancellationError() }
                        try await self.publishDetection(partial, id: id)
                    }
                }
                try publishDetection(checked, id: id)
                detectionTask = nil
                #if FIELD_TEST_HOOKS
                if fixture, let importStarted {
                    Self.emit("FIELD_METRIC detection_ms=\(Self.milliseconds(from: importStarted)) first=\(first.faces.count) final=\(checked.faces.count) failed=\(checked.detectionFailed ? 1 : 0)")
                }
                if benchmark && frame == nil { Self.emit("FIELD_METRIC failure=review_required"); exit(1) }
                benchmarkExport()
                if fixture, CommandLine.arguments.contains("--field-cover-demo") { coverDemo() }
                #endif
            } catch {
                guard photoID == id else { return }
                showPreviewFailure()
            }
        }
    }

    private func publishDetection(_ checked: FieldPhoto, id: UUID) throws {
        guard photoID == id, let visible = frame ?? pendingFrame else { throw CancellationError() }
        // The waiting page owns no visible photo. The scanner keeps the union,
        // so compose its covered frame once when the result can be shown.
        if frame == nil, !checked.detectionComplete { return }
        var checkedFrame = visible
        if checked.faces != photo?.faces {
            do {
                let preview = try FieldPhotoPipeline.updateCovers(visible.preview, edits: visible.edits, photo: checked)
                checkedFrame = Frame(preview: preview, edits: visible.edits, grade: visible.grade,
                                     revision: visible.revision)
            } catch {
                // Stop the scan and discard the session rather than leaving an outdated frame visible.
                showPreviewFailure()
                throw CancellationError()
            }
        }
        if checked.detectionComplete, frame != nil, !checked.detectionFailed {
            var covered = visible.edits
            covered.uncovered.removeAll()
            let image = covered == visible.edits ? checkedFrame.preview.image
                : try FieldPhotoPipeline.updateCovers(checkedFrame.preview, edits: covered).image
            backdrop = FieldBackdrop.thumbnail(image)
        }
        photo = checked
        if frame != nil {
            frame = checkedFrame
        } else {
            pendingFrame = checkedFrame
        }
        if checked.detectionComplete {
            isCheckingFaces = false
            isOpening = false
            if frame == nil, !checked.detectionFailed, !checked.faces.isEmpty {
                reviewPhoto()
            }
            markReviewedIfShown()
        }
    }

    private func startTone(_ prepared: FieldPhotoPipeline.PreparedImport) {
        let id = photoID
        toneTask = Task {
            let result = try? await Self.work { FieldPhotoPipeline.predict(prepared) }
            guard photoID == id else { return }
            toneTask = nil
            prediction = result
            toneIsReady = true
            renderToneIfReady()
        }
    }

    private func renderToneIfReady() {
        guard toneIsReady, frame != nil, !awaitingInitialFrame, edits.neutral, !isExporting else { return }
        requestRender()
        #if FIELD_TEST_HOOKS
        if fixture { toneRevision = revision }
        #endif
    }

    private func requestRender() {
        revision += 1
        renderLatest()
    }

    private func renderLatest() {
        guard !isRendering, let photo else { return }
        let id = photoID
        let requested = revision
        let snapshot = edits
        let grade = snapshot.neutral && !awaitingInitialFrame ? prediction : nil
        let reusable = frame.flatMap { current -> FieldPreview? in
            var withoutCoverChange = snapshot
            withoutCoverChange.coverState = current.edits.coverState
            // There is exactly one prediction per photo, so presence identifies the grade in this session.
            guard withoutCoverChange == current.edits, (current.grade == nil) == (grade == nil) else { return nil }
            return current.preview
        }
        // A cover-only edit copies a bounded in-memory raster. Publish it in this touch's
        // transaction, without scheduling a new decode, tone render or background round-trip.
        if let reusable, let covered = try? FieldPhotoPipeline.updateCovers(reusable, edits: snapshot) {
            frame = Frame(preview: covered, edits: snapshot, grade: grade, revision: requested)
            return
        }
        isRendering = true
        renderTask = Task {
            let result = try? await Self.work {
                try FieldPhotoPipeline.preview(photo, edits: snapshot, prediction: grade)
            }
            guard photoID == id else { return }
            isRendering = false
            renderTask = nil
            if requested != revision {
                renderLatest()
            } else if let result, let current = self.photo {
                do {
                    // A tone or geometry render may have started with the earlier face list.
                    let preview = photo.faces == current.faces ? result
                        : try FieldPhotoPipeline.updateCovers(result, edits: snapshot, photo: current)
                    frame = Frame(preview: preview, edits: snapshot, grade: grade, revision: requested)
                } catch {
                    showPreviewFailure()
                }
            } else {
                showPreviewFailure()
            }
        }
    }

    private func showPreviewFailure() {
        if isBatch {
            failCurrent("status.preview_failed")
            return
        }
        close()
        message = "status.preview_failed"
        #if FIELD_TEST_HOOKS
        if benchmark { Self.emit("FIELD_METRIC failure=preview"); exit(1) }
        #endif
    }

    nonisolated static func work<Result: Sendable>(
        priority: TaskPriority = .userInitiated, _ body: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        let worker = Task.detached(priority: priority) { try await body() }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    #if FIELD_TEST_HOOKS
    /// Batch check: open several fixtures, require every photo to be opened before export, keep per-photo
    /// covers across switches, then export all to Photos (add-only).
    func startBatchFixture(_ urls: [URL]) {
        fixture = true
        // A fourth photo with nobody in it: it must stop at the review page and never get a thumbnail.
        let blank = URL.temporaryDirectory.appendingPathComponent("field-batch-blank.png")
        let size = 640
        if let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
            context.setFillColor(CGColor(red: 0.45, green: 0.5, blue: 0.55, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: size, height: size))
            if let image = context.makeImage(), let out = CGImageDestinationCreateWithURL(blank as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(out, image, nil)
                CGImageDestinationFinalize(out)
            }
        }
        openBatch((urls + [blank]).map { url in
            Source(typeHint: UTType(filenameExtension: url.pathExtension)) { try Data(contentsOf: url) }
        })
        Task { await driveBatch() }
    }

    private func waitUntil(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if items.isEmpty { return false }
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return condition()
    }

    private func driveBatch() async {
        func fail(_ reason: String) -> Never {
            Self.emit("FIELD_BATCH_FAIL \(reason) (message \(message ?? "nil"))")
            exit(1)
        }
        let count = items.count
        guard count == 4 else { fail("batch did not open 4 photos") }
        guard await waitUntil(90, { items.count == count && items.allSatisfy({ $0.photo != nil || $0.failed })
                                    && items[0].reviewed && canSwitch })
        else { fail("photos not prepared") }
        guard !items.contains(where: \.failed) else { fail("a photo failed to open") }
        guard items[0..<3].allSatisfy({ $0.thumbnail != nil }) else { fail("missing covered thumbnails") }
        guard items[3].needsReview, items[3].thumbnail == nil else { fail("photo without faces got a picture in the strip") }
        guard reviewedCount == 1, !canExport else { fail("export allowed before every photo was opened") }
        Self.emit("FIELD_BATCH ready=\(count) reviewed=\(reviewedCount) export_enabled=\(canExport ? 1 : 0) blank_thumbnail=0")
        for index in 1..<count {
            switchTo(index)
            if index == 3 {
                // Nobody found: the review page comes first; the photo counts as checked only after Review.
                guard await waitUntil(30, { current == 3 && needsInitialReview }) else { fail("no review page for the blank photo") }
                guard !items[3].reviewed, !canExport else { fail("blank photo counted as checked before review") }
                reviewPhoto()
            }
            guard await waitUntil(30, { current == index && items[index].reviewed && canSwitch }) else {
                fail("photo \(index + 1) was not shown")
            }
            if index == 1 {
                addShape(.rectangle, .polygon([CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.3, y: 0.1),
                                               CGPoint(x: 0.3, y: 0.3), CGPoint(x: 0.1, y: 0.3)]))
                guard await waitUntil(10, { canSave }) else { fail("edit did not render") }
            } else if !edits.shapes.isEmpty {
                fail("covers of photo 2 leaked to photo \(index + 1)")
            }
            let last = index == count - 1
            guard canExport == last else { fail("export enabled=\(canExport) after photo \(index + 1) of \(count)") }
            Self.emit("FIELD_BATCH step=\(index + 1) reviewed=\(reviewedCount) export_enabled=\(canExport ? 1 : 0)")
        }
        switchTo(1)
        guard await waitUntil(30, { current == 1 && canSwitch && canSave }), edits.shapes.count == 1,
              frame?.edits.shapes.count == 1, canUndo else {
            fail("covers or history of photo 2 were lost after switching")
        }
        guard items[0].edits.shapes.isEmpty, items[2].edits.shapes.isEmpty, items[3].edits.shapes.isEmpty else {
            fail("covers leaked to other photos")
        }
        guard reviewedCount == count, canExport else { fail("export not allowed after every photo was opened") }
        Self.emit("FIELD_BATCH reviewed=\(reviewedCount) export_enabled=1 edits_kept=1")
        let started = ContinuousClock.now
        save()
        guard await waitUntil(120, { !isExporting }) || items.isEmpty else { fail("export did not finish") }
        guard message == "batch.saved", savedCount == count, items.isEmpty else {
            fail("export result \(message ?? "nil") saved=\(savedCount)")
        }
        Self.emit("FIELD_BATCH saved=\(savedCount) ms=\(Self.milliseconds(from: started))")
        exit(0)
    }

    /// Mean colour of each render stage of one photo, to find where a picture goes wrong.
    static func debugDump(_ url: URL) async {
        func mean(_ image: CGImage) -> String {
            let ci = CIImage(cgImage: image)
            let avg = ci.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: ci.extent)])
            var px = [UInt8](repeating: 0, count: 4)
            CIContext().render(avg, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                               format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            return "\(px[0]),\(px[1]),\(px[2]),\(px[3]) \(image.width)x\(image.height) bpc=\(image.bitsPerComponent) bpp=\(image.bitsPerPixel) row=\(image.bytesPerRow) alpha=\(image.alphaInfo.rawValue) order=\(image.bitmapInfo.intersection(.byteOrderMask).rawValue)"
        }
        do {
            let data = try Data(contentsOf: url)
            let prepared = try FieldPhotoPipeline.prepareImport(data, typeHint: nil)
            let photo = try await FieldPhotoPipeline.finishDetection(FieldPhotoPipeline.detectFirst(prepared))
            let grade = FieldPhotoPipeline.predict(prepared)
            var plain = FieldEdits(); plain.neutral = false
            let p0 = try FieldPhotoPipeline.preview(photo, edits: plain, prediction: nil)
            emit("FIELD_DEBUG plain_preview \(mean(p0.image))")
            var open = plain; open.uncovered = Set(photo.faces.map(\.id))
            emit("FIELD_DEBUG uncovered_preview \(mean(try FieldPhotoPipeline.preview(photo, edits: open, prediction: nil).image))")
            emit("FIELD_DEBUG faces \(photo.faces.map { "\($0.box)" }) regions \(p0.faceRegions.map { "\($0.box)" })")
            let p1 = try FieldPhotoPipeline.preview(photo, edits: FieldEdits(), prediction: grade)
            emit("FIELD_DEBUG toned_preview \(mean(p1.image)) grade=\(grade.map { "\($0)" } ?? "nil")")
            let raster = try FieldPhotoPipeline.uprightRaster(photo, maxSide: 1600)
            emit("FIELD_DEBUG upright \(mean(raster))")
        } catch {
            emit("FIELD_DEBUG error \(error)")
        }
    }

    func startFixture(_ url: URL, benchmark: Bool) {
        fixture = true
        self.benchmark = benchmark
        openFile(url)
    }

    /// Screenshot state for the scene tools: a few covers drawn, the rectangle tool chosen.
    /// Store screenshots: the Cover tab after the text finder has covered every line it found
    /// (shirts, signs), which shows a real use instead of arbitrary sample shapes.
    private func coverDemo() {
        requestedTool = "cover"
        coverMode = .rectangle
        findText()
        Task {
            while isFindingText { try? await Task.sleep(for: .milliseconds(100)) }
            coverAllText()
            Self.emit("FIELD_COVER_DEMO shapes=\(edits.shapes.count)")
        }
    }

    private func measureTap(on face: Int, mode: TapMode) {
        let started = ContinuousClock.now
        toggleFace(face)
        tapMeasurement = TapMeasurement(mode: mode, face: face, started: started, revision: revision)
    }

    private func benchmarkExport() {
        guard benchmark, benchmarkTapsFinished, canSave, let photo, let frame else { return }
        benchmarkTapsFinished = false
        let grade = frame.grade
        let exportEdits = frame.edits
        Task {
            do {
                try await Self.work {
                    for (name, format) in [("jpeg", FieldExportFormat.jpeg), ("heic", .heic)] {
                        let started = ContinuousClock.now
                        let data = try FieldPhotoPipeline.encode(photo, edits: exportEdits,
                                                                 prediction: grade, format: format)
                        Self.emit("FIELD_METRIC export_\(name)_ms=\(Self.milliseconds(from: started)) bytes=\(data.count)")
                        Self.emit("FIELD_METRIC peak_bytes=\(Self.peakFootprint()) export=\(name)")
                    }
                }
                Self.emit("FIELD_METRIC complete=1")
                exit(0)
            } catch {
                Self.emit("FIELD_METRIC failure=export")
                exit(1)
            }
        }
    }

    nonisolated private static func milliseconds(
        from start: ContinuousClock.Instant, to end: ContinuousClock.Instant = .now
    ) -> Double {
        let duration = start.duration(to: end).components
        return 1000 * Double(duration.seconds) + Double(duration.attoseconds) / 1e15
    }

    nonisolated private static func emit(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    nonisolated private static func peakFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? UInt64(max(0, info.ledger_phys_footprint_peak)) : 0
    }
    #endif
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
