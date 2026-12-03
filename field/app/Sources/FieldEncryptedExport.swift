import CryptoKit
import LocalAuthentication
import SwiftUI

struct FieldEncryptedExport: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var isCaptured
    let editor: FieldEditor

    @State private var destination: FieldEncryptionLevel?
    @State private var password = ""
    @State private var repeatPassword = ""
    @State private var words: [String] = []
    @State private var written = false
    @State private var deviceAvailable = false
    @State private var working = false
    @State private var message: String?
    /// The sealed file of an independent-key export, published only when the user confirms the words.
    @State private var pending: (urls: [URL], date: Date)?
    /// After the app was in the background or the device locked, the words need the owner again.
    @State private var needsUnlock = false

    var body: some View {
        Group {
            if words.isEmpty {
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: DS.gap) {
                            choices
                            if let message { Text(FieldStrings.text(message)).foregroundStyle(DS.focus) }
                        }
                        .frame(maxWidth: 520)
                        .padding(DS.pad)
                        .frame(maxWidth: .infinity, alignment: .top)
                    }
                    .navigationTitle(FieldStrings.text("enc.export"))
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(FieldStrings.text("import.cancel")) { dismiss() }.disabled(working)
                        }
                    }
                }
            } else {
                ZStack {
                    FieldSecureScreen(visible: phase == .active && !isCaptured && !needsUnlock, content: keyScreen)
                    if needsUnlock && phase == .active {
                        VStack(spacing: DS.gap) {
                            Text(FieldStrings.text("enc.unlock_words_hint")).foregroundStyle(DS.soft)
                                .multilineTextAlignment(.center)
                            PrimaryButton(title: FieldStrings.text("enc.unlock_words"), wide: true, action: unlockWords)
                                .accessibilityIdentifier("field-unlock-words")
                        }
                        .frame(maxWidth: 420)
                        .padding(DS.pad)
                    }
                }
            }
        }
        .background(.black)
        .onAppear {
            refreshDeviceAvailability()
            #if FIELD_TEST_HOOKS
            if CommandLine.arguments.contains("--field-key-screen-probe"),
               let sample = try? FieldMnemonic.english?.encode(Data(count: 32)) {
                words = sample
            }
            #endif
        }
        .onChange(of: phase) { _, phase in
            if phase == .active { refreshDeviceAvailability() }
            if phase == .background {
                clearPassword()
                if !words.isEmpty { needsUnlock = true }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            if !words.isEmpty { needsUnlock = true }
        }
        .onDisappear {
            clearPassword()
            clearWords()
            // Leaving without confirming the words: the file could never be opened, so it is not kept.
            if let pending {
                pending.urls.forEach(FieldEncryptedStore.discard)
                self.pending = nil
                editor.report("enc.not_saved")
            }
        }
    }

    @ViewBuilder private var choices: some View {
        if working {
            ProgressView(FieldStrings.text("status.saving") +
                         (editor.exportProgress.map { " \($0)/\(editor.exportable.count)" } ?? ""))
        } else if destination == .independent {
            Text(FieldStrings.text("enc.passphrase_rule")).foregroundStyle(DS.soft)
            FieldSecretField(title: FieldStrings.text("enc.passphrase"), text: $password)
                .frame(minHeight: DS.touch)
                .accessibilityIdentifier("field-export-passphrase")
            FieldSecretField(title: FieldStrings.text("enc.repeat"), text: $repeatPassword)
                .frame(minHeight: DS.touch)
                .accessibilityIdentifier("field-export-repeat")
            PrimaryButton(title: FieldStrings.text("enc.encrypt"), wide: true, action: independentExport)
                .disabled(password.count < 12 || FieldEncryptionKeys.normalize(password) != FieldEncryptionKeys.normalize(repeatPassword))
                .accessibilityIdentifier("field-encrypt")
            Button(FieldStrings.text("enc.back")) {
                clearPassword()
                message = nil
                destination = nil
            }.buttonStyle(QuietButton())
        } else if destination == .device {
            Text(FieldStrings.text("enc.device_explain")).foregroundStyle(DS.soft)
            PrimaryButton(title: FieldStrings.text("enc.encrypt"), wide: true, action: deviceExport)
                .disabled(!deviceAvailable)
            if !deviceAvailable { Text(FieldStrings.text("enc.passcode_required")).foregroundStyle(DS.soft) }
            Button(FieldStrings.text("enc.back")) {
                message = nil
                destination = nil
            }.buttonStyle(QuietButton())
        } else {
            PrimaryButton(title: FieldStrings.text("enc.photos"), wide: true) {
                editor.save()
                dismiss()
            }
            Divider()
            Text(FieldStrings.text("enc.file")).font(DS.section)
            if deviceAvailable {
                Button(FieldStrings.text("enc.device")) { destination = .device }.buttonStyle(QuietButton())
            } else {
                Text(FieldStrings.text("enc.passcode_required")).foregroundStyle(DS.soft)
            }
            Button(FieldStrings.text("enc.independent")) { destination = .independent }
                .buttonStyle(QuietButton())
                .accessibilityIdentifier("field-independent-export")
        }
    }

    private var keyScreen: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.gap) {
                Text(FieldStrings.text("enc.words_title"))
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("field-key-screen")
                Text(FieldStrings.text("enc.write_words")).foregroundStyle(DS.soft)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), alignment: .leading)], spacing: 12) {
                    ForEach(words.indices, id: \.self) { index in
                        HStack(spacing: 4) {
                            Text("\(index + 1)").foregroundStyle(DS.soft)
                            Text(words[index]).foregroundStyle(DS.ink)
                        }
                        .font(.system(.callout, design: .monospaced))
                    }
                }
                // The words are English and numbered as on paper: always left to right, Western digits.
                .environment(\.layoutDirection, .leftToRight)
                .accessibilityHidden(true)
                Toggle(isOn: $written) {
                    Label(FieldStrings.text("enc.written"), systemImage: written ? "checkmark.square.fill" : "square")
                }
                .toggleStyle(.button)
                .tint(DS.focus)
                .accessibilityIdentifier("field-words-written")
                PrimaryButton(title: FieldStrings.text("enc.done"), wide: true) {
                    if let pending {
                        // All files of the batch share these words: publish all, or none.
                        var published: [URL] = []
                        do {
                            for url in pending.urls { published.append(try FieldEncryptedStore.publish(url, date: pending.date)) }
                            editor.report(pending.urls.count > 1 ? "enc.saved_many" : "enc.saved")
                        } catch {
                            pending.urls.forEach(FieldEncryptedStore.discard)
                            published.forEach { try? FileManager.default.removeItem(at: $0) }
                            editor.report("enc.export_failed")
                        }
                        self.pending = nil
                    }
                    clearWords()
                    dismiss()
                }
                .disabled(!written)
                .accessibilityIdentifier("field-key-done")
            }
            .frame(maxWidth: 580)
            .padding(DS.pad)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .preferredColorScheme(.dark)
    }

    private func independentExport() {
        guard password.count >= 12, FieldEncryptionKeys.normalize(password) == FieldEncryptionKeys.normalize(repeatPassword)
        else { return }
        guard let mnemonic = FieldMnemonic.english else {
            message = "enc.export_failed"
            return
        }
        guard phase == .active, !isCaptured else {
            message = "enc.stop_capture"
            return
        }
        guard FieldSecureScreen<EmptyView>.isSupported else {
            message = "enc.reveal_unavailable"
            return
        }
        let secret = FieldSecretBuffer(Data(FieldEncryptionKeys.normalize(password).utf8))
        clearPassword()
        start {
            var entropy = try FieldEncryptionKeys.random(32)
            defer { entropy.fieldWipe() }
            let batch = try secret.consume { try FieldEncryptedStore.Batch.independent(entropy: entropy, passphrase: $0) }
            return (batch, try mnemonic.encode(entropy))
        }
    }

    private func deviceExport() {
        let context = LAContext()
        context.localizedReason = FieldStrings.text("enc.device_reason")
        start {
            defer { context.invalidate() }
            return (try FieldEncryptedStore.Batch.device(context: context), [])
        }
    }

    private func start(_ batch: @escaping @Sendable () throws -> (FieldEncryptedStore.Batch, [String])) {
        guard !working else { return }
        message = nil
        working = true
        Task {
            defer { working = false }
            do {
                let result = try await editor.exportEncrypted(makeBatch: batch)
                if !result.pending.isEmpty { pending = (result.pending, result.date) }
                words = result.words
                if words.isEmpty { dismiss() }
            } catch FieldEncryptionError.deviceUnavailable {
                refreshDeviceAvailability()
                message = "enc.passcode_required"
            } catch {
                message = "enc.export_failed"
            }
        }
    }

    private func unlockWords() {
        #if FIELD_TEST_HOOKS
        // UI automation cannot answer the system owner prompt; the real prompt is checked on a device.
        if CommandLine.arguments.contains("--field-test-unlock-without-owner") {
            needsUnlock = false
            return
        }
        #endif
        let context = LAContext()
        var error: NSError?
        // Without a device passcode there is no owner check to ask for; the words are shown again.
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            needsUnlock = false
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: FieldStrings.text("enc.unlock_words")) { success, _ in
            Task { @MainActor in if success { needsUnlock = false } }
        }
    }

    private func refreshDeviceAvailability() {
        deviceAvailable = FieldDeviceKey.isAvailable
    }

    private func clearPassword() {
        password = ""
        repeatPassword = ""
    }

    private func clearWords() {
        for index in words.indices { words[index] = "" }
        words.removeAll()
        written = false
    }
}
