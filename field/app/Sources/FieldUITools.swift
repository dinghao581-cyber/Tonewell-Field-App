import SwiftUI

struct FieldTools: View {
    private enum Tool: String, CaseIterable {
        case faces, cover, tone, crop
        var title: String { FieldStrings.text("tool.\(rawValue)") }
    }

    let editor: FieldEditor
    let bottomSheet: Bool
    let contentHeight: CGFloat
    let showExport: () -> Void
    @State private var selected = Tool.faces

    var body: some View {
        if bottomSheet {
            VStack(alignment: .leading, spacing: 8) {
                faceStatus
                toolSelector
                ScrollView {
                    selectedTool
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: selected == .faces ? 76 : selected == .cover ? min(200, max(150, contentHeight * 0.22)) : min(180, contentHeight * 0.24))
                footer
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .glass(RoundedRectangle(cornerRadius: DS.panel))
            .onChange(of: selected) { _, tool in
                if tool != .cover { editor.coverMode = .select }
            }
            .onChange(of: editor.requestedTool) { _, tool in
                if let tool, let match = Tool(rawValue: tool) { selected = match }
            }
        } else {
            VStack(alignment: .leading, spacing: DS.gap) {
                faceStatus
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        faces
                        Divider().overlay(DS.line)
                        Text(FieldStrings.text("tool.cover"))
                            .font(DS.section)
                            .accessibilityAddTraits(.isHeader)
                        FieldCoverTools(editor: editor, compact: false)
                        Divider().overlay(DS.line)
                        tone
                        Divider().overlay(DS.line)
                        crop
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                footer
            }
            .padding(DS.pad)
            .glass(RoundedRectangle(cornerRadius: DS.panel))
        }
    }

    private var faceStatus: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "viewfinder")
                .accessibilityHidden(true)
            Text(editor.faceStatus)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(DS.body)
        .foregroundStyle(DS.focus)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private var toolSelector: some View {
        HStack(spacing: 4) {
            ForEach(Tool.allCases, id: \.self) { tool in
                Button {
                    selected = tool
                } label: {
                    Text(tool.title)
                        .font(DS.section)
                        .lineLimit(1)
                        .minimumScaleFactor(0.55)
                        .padding(.horizontal, 2)
                        .foregroundStyle(tool == selected ? DS.onFocus : DS.ink)
                        .frame(maxWidth: .infinity, minHeight: DS.touch)
                        .background(tool == selected ? DS.focus : .clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(tool == selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(DS.faint, in: Capsule())
    }

    @ViewBuilder private var selectedTool: some View {
        switch selected {
        case .faces: faces
        case .cover: FieldCoverTools(editor: editor, compact: true)
        case .tone: tone
        case .crop: crop
        }
    }

    private var faces: some View {
        VStack(alignment: .leading, spacing: 4) {
            if editor.faceCount > 0 {
                Text(FieldStrings.text("face.tap_hint"))
                    .font(DS.body)
                    .foregroundStyle(DS.soft)
            }
            Button {
                editor.coverAll()
            } label: {
                Label(FieldStrings.text("face.cover_all"), systemImage: "rectangle.fill")
            }
            .buttonStyle(QuietButton())
            .disabled(editor.faceCount == 0 || !editor.photoReady)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
    }

    private var tone: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(FieldStrings.text("tone.neutral"), isOn: Binding(
                get: { editor.edits.neutral },
                set: { value in editor.change { $0.neutral = value } }
            ))
            .font(DS.body)
            .tint(DS.focus)
            .frame(minHeight: DS.touch)

            adjustment("tone.exposure", value: bind(\.exposure), in: FieldToneControls.exposure, step: 0.05,
                       format: .number.sign(strategy: .always(includingZero: false)).precision(.fractionLength(2)))
            adjustment("tone.warmth", value: bind(\.warmth), in: FieldToneControls.whiteBalance, step: 0.05)
            adjustment("tone.tint", value: bind(\.tint), in: FieldToneControls.whiteBalance, step: 0.05)
        }
        .disabled(!editor.photoReady)
    }

    private var crop: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !bottomSheet {
                Text(FieldStrings.text("tool.crop"))
                    .font(DS.section)
                    .accessibilityAddTraits(.isHeader)
            }
            adjustment("crop.straighten", value: bind(\.straighten), in: -15...15, step: 0.1, suffix: "°")
            adjustment("crop.width", value: cropSize(horizontal: true), in: 0.1...1, step: 0.01, percentage: true)
            adjustment("crop.height", value: cropSize(horizontal: false), in: 0.1...1, step: 0.01, percentage: true)
            adjustment("crop.horizontal", value: cropPosition(horizontal: true), in: -1...1, step: 0.01, percentage: true)
                .disabled(editor.edits.crop.width == 1)
            adjustment("crop.vertical", value: cropPosition(horizontal: false), in: -1...1, step: 0.01, percentage: true)
                .disabled(editor.edits.crop.height == 1)
            Button {
                editor.change {
                    $0.crop = FieldEdits().crop
                    $0.straighten = 0
                }
            } label: {
                Label(FieldStrings.text("crop.reset"), systemImage: "arrow.counterclockwise")
            }
            .buttonStyle(QuietButton())
        }
        .disabled(!editor.photoReady)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let message = editor.message {
                Text(FieldStrings.text(message, count: editor.savedCount)).font(DS.body).foregroundStyle(DS.focus)
            }
            if editor.isCheckingFaces {
                Text(FieldStrings.text("status.checking_more_faces")).font(DS.body).foregroundStyle(DS.soft)
            } else if editor.isExporting {
                Text(FieldStrings.text("status.saving") +
                     (editor.exportProgress.map { " \($0)/\(editor.exportable.count)" } ?? ""))
                    .font(DS.body).foregroundStyle(DS.soft)
            } else if editor.isBatch && !editor.canExport && editor.canSave {
                Text(FieldStrings.text("batch.check_all")).font(DS.body).foregroundStyle(DS.focus)
            }
            if editor.isBatch && editor.failedCount > 0 {
                Text(FieldStrings.text("batch.skipped", count: editor.failedCount)).font(DS.body).foregroundStyle(DS.focus)
            }
            HStack(spacing: 8) {
                // Two formats: one tap switches between them.
                Button {
                    editor.format = editor.format == .heic ? .jpeg : .heic
                } label: {
                    Text(formatName(editor.format))
                        .font(DS.label)
                        .foregroundStyle(DS.ink)
                        .padding(.horizontal, 12)
                        .frame(minWidth: 64, minHeight: DS.touch)
                        .glass(Capsule(), interactive: true)
                        .contentShape(Capsule())
                }
                .buttonStyle(PressDown())
                .accessibilityLabel(FieldStrings.text("save.format"))
                .accessibilityValue(formatName(editor.format))
                .disabled(editor.isExporting)

                PrimaryButton(title: editor.isBatch
                              ? FieldStrings.text("batch.export_all") + " (\(editor.exportable.count.formatted(.number.locale(FieldStrings.locale))))"
                              : FieldStrings.text("save.button"), wide: true, action: showExport)
                    .disabled(!editor.canExport)
                    .accessibilityIdentifier("field-export")
            }
        }
    }

    private func formatName(_ format: FieldExportFormat) -> String {
        FieldStrings.text("save.\(format.rawValue)")
    }

    private func bind(_ key: WritableKeyPath<FieldEdits, Double>) -> Binding<Double> {
        Binding(
            get: { editor.edits[keyPath: key] },
            set: { value in editor.change { $0[keyPath: key] = value } }
        )
    }

    private func cropSize(horizontal: Bool) -> Binding<Double> {
        Binding(
            get: { horizontal ? editor.edits.crop.width : editor.edits.crop.height },
            set: { size in
                editor.change {
                    let old = $0.crop
                    if horizontal {
                        $0.crop = CGRect(x: max(0, min(1 - size, old.midX - size / 2)), y: old.minY,
                                         width: size, height: old.height)
                    } else {
                        $0.crop = CGRect(x: old.minX, y: max(0, min(1 - size, old.midY - size / 2)),
                                         width: old.width, height: size)
                    }
                }
            }
        )
    }

    private func cropPosition(horizontal: Bool) -> Binding<Double> {
        Binding(
            get: {
                let crop = editor.edits.crop
                let available = horizontal ? 1 - crop.width : 1 - crop.height
                let origin = horizontal ? crop.minX : 1 - crop.maxY
                return available > 0 ? 2 * origin / available - 1 : 0
            },
            set: { position in
                editor.change {
                    let crop = $0.crop
                    let fraction = (position + 1) / 2
                    if horizontal {
                        $0.crop.origin.x = (1 - crop.width) * fraction
                    } else {
                        $0.crop.origin.y = (1 - crop.height) * (1 - fraction)
                    }
                }
            }
        )
    }

    private func adjustment(_ key: String, value: Binding<Double>, in range: ClosedRange<Double>, step: Double,
                            format: FloatingPointFormatStyle<Double> = .number.precision(.fractionLength(1...2)),
                            suffix: String = "", percentage: Bool = false) -> some View {
        let title = FieldStrings.text(key)
        let current = value.wrappedValue
        let display = percentage ? current.formatted(.percent.precision(.fractionLength(0)))
            : current.formatted(format) + suffix
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title)
                Spacer()
                Text(display).monospacedDigit()
            }
            .font(DS.label)
            .foregroundStyle(DS.soft)
            .accessibilityHidden(true)
            Slider(value: value, in: range, step: step) { Text(title) }
                .tint(DS.focus)
                .accessibilityValue(display)
                .frame(minHeight: DS.touch)
        }
    }
}
