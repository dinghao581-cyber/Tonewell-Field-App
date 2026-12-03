import SwiftUI

/// The photos of a batch as covered thumbnails. A dot marks a photo not yet opened after its face check;
/// a tick marks one that was; a warning marks a photo whose face check failed or found nobody (no picture
/// is shown for it); a cross marks one that could not be opened. Only fully covered renders are drawn here.
struct FieldBatchStrip: View {
    let editor: FieldEditor

    var body: some View {
        let total = editor.exportable.count + editor.items.filter(\.exported).count
        let checked = editor.items.filter { $0.reviewed && !$0.failed }.count
        VStack(alignment: .leading, spacing: 4) {
            Text(FieldStrings.text("batch.checked") + " " +
                 checked.formatted(.number.locale(FieldStrings.locale)) + "/" + total.formatted(.number.locale(FieldStrings.locale)))
                .font(DS.label)
                .foregroundStyle(checked == total ? DS.soft : DS.focus)
                .accessibilityIdentifier("field-batch-progress")
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(editor.items.enumerated()), id: \.element.id) { index, item in
                            thumbnail(item, index: index).id(item.id)
                        }
                    }
                    .padding(.vertical, 2)
                }
                // Thumbnails are photos in import order: never mirrored.
                .environment(\.layoutDirection, .leftToRight)
                .onAppear { scroll(reader, animated: false) }
                .onChange(of: editor.current) { _, _ in scroll(reader, animated: true) }
            }
        }
    }

    private func scroll(_ reader: ScrollViewProxy, animated: Bool) {
        guard editor.items.indices.contains(editor.current) else { return }
        let id = editor.items[editor.current].id
        if animated { withAnimation { reader.scrollTo(id, anchor: .center) } } else { reader.scrollTo(id, anchor: .center) }
    }

    private func thumbnail(_ item: FieldEditor.BatchItem, index: Int) -> some View {
        let selected = index == editor.current
        return Button {
            editor.switchTo(index)
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(DS.faint)
                if item.failed {
                    Image(systemName: "xmark.octagon").foregroundStyle(DS.soft)
                } else if let image = item.thumbnail {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else if item.needsReview {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(DS.focus)
                } else {
                    ProgressView().controlSize(.small).tint(DS.soft)
                }
            }
            .frame(width: 56, height: 56)
            .overlay(alignment: .bottomTrailing) {
                if item.reviewed && !item.failed {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(DS.onFocus, DS.focus)
                        .padding(3)
                } else if item.photo != nil && !item.failed {
                    Circle().fill(DS.focus).frame(width: 9, height: 9).padding(5)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(selected ? DS.focus : .clear, lineWidth: 2)
            }
            .opacity(item.exported ? 0.4 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(item.failed || item.photo == nil || (!editor.canSwitch && !selected))
        .accessibilityLabel(FieldStrings.text("batch.photo", count: index + 1))
        .accessibilityValue(FieldStrings.text(item.failed ? "batch.state_failed"
                                              : item.reviewed ? "batch.state_checked"
                                              : item.needsReview ? "batch.state_review" : "batch.state_unchecked"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("field-batch-\(index + 1)")
    }
}
