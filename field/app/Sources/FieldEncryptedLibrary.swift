import ImageIO
import LocalAuthentication
import SwiftUI

struct FieldEncryptedLibrary: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.isSceneCaptured) private var isCaptured

    let imported: URL?

    @State private var entries: [FieldEncryptedStore.Entry] = []
    @State private var target: URL?
    @State private var level: FieldEncryptionLevel?
    @State private var words = Array(repeating: "", count: 24)
    @State private var password = ""
    @State private var focusedWord: Int?
    @State private var viewer: Viewer?
    @State private var operation: Task<Void, Never>?
    @State private var authentication: LAContext?
    @State private var request = UUID()
    @State private var message: String?
    @State private var confirming = false
    @State private var deleting: URL?
    @State private var loading = true

    struct Viewer: Sendable {
        var plain: FieldEncryptedFormat.PlainPhoto
        let preview: CGImage

        static func make(_ photo: FieldEncryptedFormat.PlainPhoto) throws -> Self {
            let metadata = photo.metadata
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            _ = try FieldPhotoPipeline.validate(photo.image, size: CGSize(width: metadata.width, height: metadata.height),
                                                format: metadata.type)
            guard let source = CGImageSourceCreateWithData(photo.image as CFData, options),
                  let preview = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 2400,
                      kCGImageSourceShouldCacheImmediately: true,
                  ] as CFDictionary) else { throw FieldEncryptionError.invalidFile }
            return Self(plain: photo, preview: preview)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let viewer, phase == .active, !isCaptured {
                    photoView(viewer)
                } else if viewer != nil {
                    ZStack {
                        Color.black.ignoresSafeArea()
                        if isCaptured { Text(FieldStrings.text("enc.stop_capture")).foregroundStyle(DS.focus).padding(DS.pad) }
                    }
                } else if let level, let target {
                    openForm(level: level, url: target)
                } else {
                    library
                }
            }
            .navigationTitle(FieldStrings.text(viewer == nil ? "enc.library" : "enc.viewer"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(FieldStrings.text("photo.close"), action: close)
                }
            }
        }
        .confirmationDialog(FieldStrings.text("enc.delete_confirm"), isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible) {
            Button(FieldStrings.text("enc.delete"), role: .destructive) {
                if let url = deleting { delete(url) }
                deleting = nil
            }
            Button(FieldStrings.text("import.cancel"), role: .cancel) { deleting = nil }
        } message: {
            Text(FieldStrings.text("enc.delete_detail"))
        }
        .task {
            if let imported {
                select(imported)
            } else {
                do { entries = try await FieldEditor.work { try FieldEncryptedStore.list() } }
                catch { message = "enc.list_failed" }
                loading = false
            }
        }
        .onChange(of: phase) { _, phase in
            if phase != .active, viewer != nil { closeViewer() }
            if phase == .background {
                stopOpening()
                clearCredentials()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            closeViewer()
            stopOpening()
            clearCredentials()
        }
        .onDisappear {
            closeViewer()
            stopOpening()
            clearCredentials()
        }
    }

    private var library: some View {
        List {
            if loading {
                ProgressView()
            } else if let message {
                Text(FieldStrings.text(message)).foregroundStyle(DS.focus)
            } else if entries.isEmpty {
                Text(FieldStrings.text("enc.empty")).foregroundStyle(DS.soft)
            }
            if imported == nil {
                ForEach(entries) { entry in
                    Button { select(entry.url) } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                // The file's own date can be changed by anyone; the verified time is shown once opened.
                                Text(FieldStrings.text("enc.file_date") + " " + entry.date.formatted(date: .abbreviated, time: .shortened))
                                    .foregroundStyle(DS.ink)
                                Text("\(FieldStrings.text(entry.level.titleKey)) · \(entry.size.formatted(.byteCount(style: .file)))")
                                    .font(DS.label).foregroundStyle(DS.soft)
                            }
                        } icon: {
                            Image(systemName: "lock.fill").foregroundStyle(DS.focus)
                        }
                    }
                    .accessibilityIdentifier("field-encrypted-row-\(entry.level.rawValue)")
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) { deleting = entry.url } label: {
                            Label(FieldStrings.text("enc.delete"), systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        Button(role: .destructive) { deleting = entry.url } label: {
                            Label(FieldStrings.text("enc.delete"), systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private func openForm(level: FieldEncryptionLevel, url: URL) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.gap) {
                Text(FieldStrings.text(level.titleKey)).font(.title2.bold())
                if operation != nil {
                    ProgressView(FieldStrings.text("enc.opening"))
                } else if level == .independent && isCaptured {
                    // The words must never be typed while the screen is recorded or shared.
                    Text(FieldStrings.text("enc.stop_capture")).foregroundStyle(DS.focus)
                } else if level == .independent {
                    Text(FieldStrings.text("enc.open_independent")).foregroundStyle(DS.soft)
                    wordInputs
                    FieldSecretField(title: FieldStrings.text("enc.passphrase"), text: $password,
                                     onFocus: { focusedWord = nil })
                        .frame(minHeight: DS.touch)
                        .accessibilityIdentifier("field-open-passphrase")
                    PrimaryButton(title: FieldStrings.text("enc.open"), wide: true) { openIndependent(url) }
                        .disabled(words.contains(where: \.isEmpty) || password.isEmpty)
                        .accessibilityIdentifier("field-open-encrypted")
                } else {
                    Text(FieldStrings.text("enc.device_explain")).foregroundStyle(DS.soft)
                    if FieldDeviceKey.isAvailable {
                        PrimaryButton(title: FieldStrings.text("enc.open"), wide: true) { openDevice(url) }
                    } else {
                        Text(FieldStrings.text("enc.passcode_required")).foregroundStyle(DS.soft)
                    }
                }
                if let message {
                    Text(FieldStrings.text(message)).foregroundStyle(DS.focus)
                        .accessibilityIdentifier("field-open-message")
                }
            }
            .frame(maxWidth: 560)
            .padding(DS.pad)
            .frame(maxWidth: .infinity, alignment: .top)
        }
    }

    private var wordInputs: some View {
        // Keep one field per word. The system secure keyboard does not learn the words.
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150))], spacing: 8) {
            ForEach(words.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("\(index + 1)").font(DS.label).monospacedDigit()
                            .foregroundStyle(DS.soft)
                            .accessibilityHidden(true)
                        FieldSecretField(title: FieldStrings.text("enc.word", count: index + 1), text: $words[index],
                                         wordEntry: true, onFocus: { focusedWord = index })
                            .frame(minHeight: DS.touch)
                            .accessibilityIdentifier("field-open-word-\(index + 1)")
                    }
                    if focusedWord == index {
                        let suggestions = FieldMnemonic.english?.suggestions(for: words[index]) ?? []
                        if !suggestions.isEmpty {
                            // Suggested words reveal the key: draw them only in the capture-excluded layer.
                            FieldSecureScreen(visible: phase == .active && !isCaptured, content:
                                VStack(alignment: .leading, spacing: 0) {
                                    ForEach(suggestions, id: \.self) { suggestion in
                                        Button(suggestion) {
                                            words[index] = suggestion
                                        }
                                        .buttonStyle(QuietButton())
                                        .frame(height: DS.touch)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .preferredColorScheme(.dark))
                            .frame(height: CGFloat(suggestions.count) * DS.touch)
                        }
                    }
                }
            }
        }
        // English words in paper order, whatever the interface direction.
        .environment(\.layoutDirection, .leftToRight)
    }

    private func photoView(_ viewer: Viewer) -> some View {
        VStack {
            GeometryReader { geometry in
                Image(decorative: viewer.preview, scale: 1, orientation: .up)
                    .resizable().scaledToFit()
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(FieldStrings.text("enc.viewer"))
            .accessibilityIdentifier("field-decrypted-image")
            if let exported = try? Date(viewer.plain.metadata.utc, strategy: .iso8601) {
                // The only time stored inside the authenticated file; the file's own name and date are not protected.
                // Only the independent level proves who sealed it; a device-level file proves only what it stores.
                Text(FieldStrings.text(level == .independent ? "enc.verified_time" : "enc.stored_time") + " "
                     + exported.formatted(date: .abbreviated, time: .standard))
                    .font(DS.label).foregroundStyle(DS.soft)
                    .accessibilityIdentifier("field-viewer-time")
            }
            if let message { Text(FieldStrings.text(message)).foregroundStyle(DS.focus) }
            PrimaryButton(title: FieldStrings.text("enc.photos"), wide: true) { confirming = true }
                .disabled(operation != nil)
                .accessibilityIdentifier("field-viewer-photos")
                .padding(.horizontal, DS.pad)
            if imported == nil, let target {
                Button(role: .destructive) { deleting = target } label: {
                    Label(FieldStrings.text("enc.delete"), systemImage: "trash")
                }
                .buttonStyle(QuietButton())
                .accessibilityIdentifier("field-viewer-delete")
            }
        }
        .background(.black)
        .confirmationDialog(FieldStrings.text("enc.confirm_photos"), isPresented: $confirming, titleVisibility: .visible) {
            Button(FieldStrings.text("enc.photos")) { saveToPhotos(viewer.plain) }
            Button(FieldStrings.text("import.cancel"), role: .cancel) {}
        } message: {
            Text(FieldStrings.text("enc.confirm_detail"))
        }
    }

    private func select(_ url: URL) {
        guard operation == nil else { return }
        loading = true
        message = nil
        let id = request
        operation = Task {
            defer { if request == id { operation = nil; loading = false } }
            do {
                let level = try await FieldEditor.work { try FieldEncryptedStore.level(at: url) }
                guard request == id else { return }
                self.target = url
                self.level = level
            } catch {
                if request == id { message = "enc.open_failed" }
            }
        }
    }

    private func openIndependent(_ url: URL) {
        guard operation == nil else { return }
        guard let entropy = try? FieldMnemonic.english?.decode(words) else {
            message = "enc.open_failed"
            return
        }
        let key = FieldSecretBuffer(entropy)
        let passphrase = FieldSecretBuffer(Data(FieldEncryptionKeys.normalize(password).utf8))
        clearCredentials()
        open {
            try key.consume { entropy in
                try passphrase.consume { password in
                    try FieldEncryptedStore.open(url, credentials: .independent(entropy: entropy, passphrase: password))
                }
            }
        }
    }

    private func openDevice(_ url: URL) {
        guard operation == nil else { return }
        let context = LAContext()
        let reason = FieldStrings.text("enc.device_reason")
        context.localizedReason = reason
        authentication = context
        open {
            // The same context authorizes the exact key operation. The device-owner policy permits the passcode.
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            else { throw FieldEncryptionError.invalidCredentials }
            try Task.checkCancellation()
            return try FieldEncryptedStore.open(url, credentials: .device(context))
        }
    }

    private func open(read: @escaping @Sendable () async throws -> FieldEncryptedFormat.PlainPhoto) {
        guard operation == nil else { return }
        message = nil
        let id = request
        operation = Task {
            defer {
                if request == id {
                    operation = nil
                    authentication?.invalidate()
                    authentication = nil
                }
            }
            do {
                var result = try await FieldEditor.work {
                    var photo = try await read()
                    do { return try Viewer.make(photo) }
                    catch { photo.image.fieldWipe(); throw error }
                }
                guard request == id, phase != .background else {
                    result.plain.image.fieldWipe()
                    return
                }
                viewer = result
            } catch {
                if request == id { message = level == .device ? "enc.device_open_failed" : "enc.open_failed" }
            }
        }
    }

    private func saveToPhotos(_ photo: FieldEncryptedFormat.PlainPhoto) {
        guard phase == .active, operation == nil else { return }
        let id = request
        operation = Task {
            defer { if request == id { operation = nil } }
            do {
                try await FieldPhotoPipeline.save(photo.image, format: photo.metadata.type)
                if request == id { message = "status.saved" }
            } catch {
                if request == id { message = "status.save_failed" }
            }
        }
    }

    private func stopOpening() {
        request = UUID()
        operation?.cancel()
        operation = nil
        authentication?.invalidate()
        authentication = nil
        loading = false
    }

    private func clearCredentials() {
        for index in words.indices { words[index] = "" }
        password = ""
        focusedWord = nil
    }

    private func delete(_ url: URL) {
        let shown = target?.lastPathComponent == url.lastPathComponent
        if shown {
            closeViewer()
            stopOpening()
            clearCredentials()
        }
        do {
            try FieldEncryptedStore.delete(url)
            entries.removeAll { $0.url.lastPathComponent == url.lastPathComponent }
            if shown {
                target = nil
                level = nil
            }
            message = "enc.deleted"
        } catch {
            message = "enc.delete_failed"
        }
    }

    private func closeViewer() {
        var old = viewer
        viewer = nil
        old?.plain.image.fieldWipe()
        confirming = false
    }

    private func close() {
        if imported != nil || target == nil {
            dismiss()
        } else {
            closeViewer()
            stopOpening()
            clearCredentials()
            target = nil
            level = nil
            message = nil
        }
    }
}
