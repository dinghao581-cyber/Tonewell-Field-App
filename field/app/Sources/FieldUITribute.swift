import SwiftUI

/// Shown once, on the very first launch: a quiet dedication, then straight to work.
struct FieldTribute: View {
    let done: () -> Void
    @State private var shown = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 40) {
                Spacer()
                Text(FieldStrings.text("tribute.text"))
                    .font(.system(size: 21, weight: .regular, design: .serif))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineSpacing(10)
                    .padding(.horizontal, 24)
                    .opacity(shown ? 1 : 0)
                Spacer()
                Text(FieldStrings.text("tribute.continue"))
                    .font(DS.label)
                    .foregroundStyle(.white.opacity(0.45))
                    .opacity(shown ? 1 : 0)
                    .padding(.bottom, 28)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: done)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, done)
        .accessibilityIdentifier("field-tribute")
        .onAppear { withAnimation(.easeIn(duration: 1.4)) { shown = true } }
    }
}

/// A wide, quiet button for the empty screen.
struct FieldHomeButton: View {
    let title: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(DS.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .glass(Capsule(), interactive: true)
                .contentShape(Capsule())
        }
        .buttonStyle(PressDown())
    }
}
