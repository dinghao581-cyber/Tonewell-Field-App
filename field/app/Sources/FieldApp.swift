import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

@main
struct TonewellFieldApp: App {
    var body: some Scene {
        WindowGroup {
            FieldWorkspace()
                .preferredColorScheme(.dark)
        }
    }
}

enum FieldStrings {
    private struct Table: Decodable {
        let strings: [String: [String: String]]
    }

    private static let entries: [String: [String: String]] = {
        guard let url = Bundle.main.url(forResource: "strings", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let table = try? JSONDecoder().decode(Table.self, from: data)
        else { return [:] }
        return table.strings
    }()

    /// The 44 interface languages, as keys of the strings table (zh-Hans stands for Simplified Chinese).
    static let languages: Set<String> = [
        "en", "zh-Hans", "zh-TW", "ja", "ko", "de", "fr", "es", "it", "pt-BR", "nl", "sv", "nb", "pl", "cs", "tr", "ru",
        "id", "vi", "th", "ar", "fa", "ur", "he", "uk", "my", "ps", "ckb", "hi", "bn", "ta", "te", "mr", "ne", "si", "km",
        "lo", "ms", "fil", "sw", "am", "ha", "ro", "pt-PT",
    ]

    /// The first of the user's preferred languages that the app speaks, else English. Fixed for the process:
    /// iOS restarts apps when the language changes.
    static let language: String = {
        let arguments = ProcessInfo.processInfo.arguments
        let preferences: [String]
        if let flag = arguments.firstIndex(of: "-AppleLanguages"), arguments.indices.contains(flag + 1) {
            preferences = arguments[flag + 1].trimmingCharacters(in: CharacterSet(charactersIn: "() \""))
                .split(separator: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) }
        } else {
            preferences = Locale.preferredLanguages
        }
        for preference in preferences {
            if let match = match(preference) { return match }
        }
        return "en"
    }()

    static func match(_ identifier: String) -> String? {
        let locale = Locale(identifier: identifier)
        let code = locale.language.languageCode?.identifier ?? identifier
        let script = locale.language.script?.identifier
        let region = locale.region?.identifier
        switch code {
        case "zh": return script == "Hant" || ["TW", "HK", "MO"].contains(region ?? "") ? "zh-TW" : "zh-Hans"
        case "pt": return region == "BR" || region == nil ? "pt-BR" : "pt-PT"
        case "nb", "no", "nn": return "nb"
        case "fil", "tl": return "fil"
        default: return languages.contains(code) ? code : nil
        }
    }

    static var isRightToLeft: Bool {
        Locale.Language(identifier: language).characterDirection == .rightToLeft
    }

    static var locale: Locale {
        Locale(identifier: language == "zh-TW" ? "zh-Hant-TW" : language)
    }

    static func text(_ key: String, count: Int? = nil) -> String {
        let entry = entries[key]
        let value = entry?[language] ?? entry?["en"] ?? key
        guard let count else { return value }
        return value.replacingOccurrences(of: "{count}", with: count.formatted(.number.locale(locale)))
    }
}

/// Read the picker representation while its temporary URL is valid. The app writes no copy to disk.
private struct FieldPickedImage: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { incoming in
            try FieldPickedImage(data: Data(contentsOf: incoming.file))
        }
        DataRepresentation(importedContentType: .image) { incoming in
            FieldPickedImage(data: incoming)
        }
    }
}

struct FieldWorkspace: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var editor = FieldEditor()
    @State private var photoPicker = false
    @State private var pickedImages: [PhotosPickerItem] = []
    @State private var filePicker = false
    @State private var encryptedRoute: EncryptedRoute?
    @State private var pendingFile: URL?
    @AppStorage("field.tributeSeen") private var tributeSeen = false
    @State private var launchPickerShown = false

    /// Test runs drive the app themselves: no dedication, no automatic photo picker.
    private static var testSkipsIntro: Bool {
        #if FIELD_TEST_HOOKS
        return CommandLine.arguments.contains { $0.hasPrefix("--field-") }
        #else
        return false
        #endif
    }

    private enum EncryptedRoute: Identifiable {
        case export, library, file(URL)
        var id: String {
            switch self {
            case .export: return "export"
            case .library: return "library"
            case .file(let url): return url.absoluteString
            }
        }
    }

    var body: some View {
        GeometryReader { layout in
            let needsLandscape = UIDevice.current.userInterfaceIdiom == .pad && layout.size.width < layout.size.height
            ZStack {
                FieldBackdrop(image: needsLandscape ? nil : editor.backdrop)
                if !tributeSeen && !Self.testSkipsIntro {
                    FieldTribute {
                        tributeSeen = true
                        showLaunchPicker()
                    }
                } else if needsLandscape {
                    rotatePrompt
                } else if let frame = editor.frame {
                    workbench(frame, layout: layout)
                } else {
                    welcome
                }
                if scenePhase != .active {
                    Color.black.ignoresSafeArea().accessibilityHidden(true)
                }
            }
        }
        .background { FieldPrivacyShield() }
        .onAppear { if tributeSeen { showLaunchPicker() } }
        .environment(\.layoutDirection, FieldStrings.isRightToLeft ? .rightToLeft : .leftToRight)
        .environment(\.locale, FieldStrings.locale)
        .photosPicker(isPresented: $photoPicker, selection: $pickedImages, maxSelectionCount: FieldEditor.batchLimit,
                      selectionBehavior: .ordered, matching: .images, preferredItemEncoding: .current)
        .fileImporter(isPresented: $filePicker, allowedContentTypes: [.image, .rawImage, .fieldEncrypted],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): openFiles(urls)
            case .failure: editor.showOpenFailure()
            }
        }
        .onOpenURL { url in
            if url.isFileURL { openFile(url) }
        }
        .fullScreenCover(item: $encryptedRoute, onDismiss: openPendingFile) { route in
            switch route {
            case .export:
                FieldEncryptedExport(editor: editor)
            case .library:
                FieldEncryptedLibrary(imported: nil)
            case .file(let url):
                FieldEncryptedLibrary(imported: url)
            }
        }
        .onChange(of: pickedImages) { _, picked in
            guard !picked.isEmpty else { return }
            pickedImages = []
            editor.openBatch(picked.map { item in
                let rawType = item.supportedContentTypes.first { $0 != .rawImage && $0.conforms(to: .rawImage) }
                return FieldEditor.Source(typeHint: rawType) {
                    guard let image = try await item.loadTransferable(type: FieldPickedImage.self) else {
                        throw FieldEditor.InputError.missingImage
                    }
                    return image.data
                }
            })
        }
        .task {
            _ = try? await FieldEditor.work { try FieldEncryptedStore.prepareFolder() }
        }
        #if FIELD_TEST_HOOKS
        .task {
            let args = ProcessInfo.processInfo.arguments
            if args.contains("--field-encryption-test") {
                await FieldEncryptionSelfTest.run()
            } else if args.contains("--field-self-test") {
                await FieldSelfTest.run()
            } else if args.contains("--field-key-screen-probe") {
                encryptedRoute = .export
            } else if args.contains("--field-batch-fixture") {
                let folder = URL.temporaryDirectory.appendingPathComponent("field-fixtures")
                editor.startBatchFixture(["family4-1.jpg", "group6-1.jpg", "family4-6.jpg"].map {
                    folder.appendingPathComponent($0)
                })
            } else if let option = args.firstIndex(of: "--field-debug-dump"), args.indices.contains(option + 1) {
                let path = args[option + 1]
                let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : URL.homeDirectory.appendingPathComponent(path)
                await FieldEditor.debugDump(url)
                exit(0)
            } else if args.contains("--field-store-export") {
                // Store screenshot: the export choices over a covered photo.
                editor.startFixture(URL.temporaryDirectory.appendingPathComponent("field-fixtures/layout.jpg"), benchmark: false)
                while !editor.canSave { try? await Task.sleep(for: .milliseconds(200)) }
                try? await Task.sleep(for: .milliseconds(800))
                encryptedRoute = .export
            } else if args.contains("--field-use-layout-fixture") {
                editor.startFixture(URL.temporaryDirectory.appendingPathComponent("field-fixtures/layout.jpg"), benchmark: false)
            } else if let option = args.firstIndex(of: "--field-fixture"),
                      args.indices.contains(option + 1) {
                let path = args[option + 1]
                // Relative paths are inside the app's container (devices).
                editor.startFixture(path.hasPrefix("/") ? URL(fileURLWithPath: path) : URL.homeDirectory.appendingPathComponent(path),
                                    benchmark: args.contains("--field-benchmark"))
            }
        }
        #endif
    }

    private func openFile(_ url: URL) {
        guard encryptedRoute == nil else {
            pendingFile = url
            return
        }
        if url.pathExtension.lowercased() == "tfenc" {
            encryptedRoute = .file(url)
        } else {
            editor.openFile(url)
        }
    }

    /// Several files: an encrypted file opens on its own; photos open together as a batch.
    private func openFiles(_ urls: [URL]) {
        let images = urls.filter { $0.pathExtension.lowercased() != "tfenc" }
        let encrypted = urls.filter { $0.pathExtension.lowercased() == "tfenc" }
        guard !images.isEmpty else {
            if let first = encrypted.first { openFile(first) }
            return
        }
        guard images.count > 1 || !encrypted.isEmpty else {
            openFile(images[0])
            return
        }
        // Encrypted files open one at a time from the encrypted list; say so instead of dropping them silently.
        editor.openBatch(images.map { url in
            FieldEditor.Source(typeHint: UTType(filenameExtension: url.pathExtension)) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return try Data(contentsOf: url)
            }
        }, note: encrypted.isEmpty ? nil : "batch.tfenc_skipped")
    }

    private func openPendingFile() {
        guard let url = pendingFile else { return }
        pendingFile = nil
        openFile(url)
    }

    private var rotatePrompt: some View {
        VStack(spacing: DS.gap) {
            Text(FieldStrings.text("app.name"))
                .font(.custom("Songti SC", size: 38, relativeTo: .largeTitle).bold())
                .accessibilityAddTraits(.isHeader)
            Text(FieldStrings.text("photo.rotate_ipad"))
                .font(DS.body)
                .foregroundStyle(DS.soft)
                .multilineTextAlignment(.center)
        }
        .padding(DS.pad)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var welcome: some View {
        VStack(spacing: 14) {
            if editor.isOpening {
                ProgressView().tint(DS.ink)
                Text(FieldStrings.text(editor.needsInitialReview ? "status.checking_more_faces" : "status.detecting"))
                    .font(DS.body).foregroundStyle(DS.soft)
                if !editor.isBatch {
                    Button(FieldStrings.text("import.cancel"), action: { editor.close() }).buttonStyle(QuietButton())
                }
            } else if editor.needsInitialReview {
                Text(editor.faceStatus)
                    .font(DS.body)
                    .foregroundStyle(DS.focus)
                    .multilineTextAlignment(.center)
                PrimaryButton(title: FieldStrings.text("photo.review"), wide: true, action: editor.reviewPhoto)
                    .accessibilityIdentifier("field-review-photo")
                if !editor.isBatch {
                    Button(action: { editor.close() }) {
                        Label(FieldStrings.text("photo.close"), systemImage: "xmark")
                    }
                    .buttonStyle(QuietButton())
                }
            } else if editor.isBatch {
                // Between two photos of a batch: no import buttons that would replace the batch.
                if let message = editor.message {
                    Text(FieldStrings.text(message, count: editor.savedCount)).font(DS.body).foregroundStyle(DS.focus)
                        .multilineTextAlignment(.center)
                }
                ProgressView().tint(DS.ink)
            } else {
                if let message = editor.message {
                    Text(FieldStrings.text(message, count: editor.savedCount))
                        .font(DS.body)
                        .foregroundStyle(["status.saved", "enc.saved", "batch.saved", "enc.saved_many"].contains(message)
                                         ? DS.soft : DS.focus)
                        .multilineTextAlignment(.center)
                        .padding(.bottom, 6)
                }
                PrimaryButton(title: FieldStrings.text("import.photos"), wide: true) { photoPicker = true }
                    .accessibilityIdentifier("field-import-photos")
                FieldHomeButton(title: FieldStrings.text("import.files"), icon: "folder") { filePicker = true }
                FieldHomeButton(title: FieldStrings.text("enc.library"), icon: "lock") { encryptedRoute = .library }
                    .accessibilityIdentifier("field-encrypted-library")
            }
            if editor.isBatch {
                FieldBatchStrip(editor: editor).padding(.top, 10)
                Button(action: { editor.close() }) {
                    Label(FieldStrings.text("photo.close"), systemImage: "xmark")
                }
                .buttonStyle(QuietButton())
            }
        }
        .frame(maxWidth: 340)
        .padding(.horizontal, DS.pad)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Every launch goes straight to choosing a photo, unless the app was opened with a file.
    private func showLaunchPicker() {
        guard !launchPickerShown, !Self.testSkipsIntro else { return }
        launchPickerShown = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard editor.frame == nil, !editor.isOpening, encryptedRoute == nil, pendingFile == nil, !filePicker
            else { return }
            photoPicker = true
        }
    }

    private func workbench(_ frame: FieldEditor.Frame, layout: GeometryProxy) -> some View {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        return VStack(spacing: DS.gap) {
            header
            if isPad {
                HStack(spacing: DS.gap) {
                    VStack(spacing: 8) {
                        FieldImageSurface(frame: frame, editor: editor)
                        if editor.isBatch { FieldBatchStrip(editor: editor) }
                    }
                    FieldTools(editor: editor, bottomSheet: false, contentHeight: layout.size.height) { encryptedRoute = .export }
                        .frame(width: min(DS.side, layout.size.width * 0.43))
                }
                .frame(maxHeight: .infinity)
            } else {
                VStack(spacing: DS.gap) {
                    FieldImageSurface(frame: frame, editor: editor)
                    if editor.isBatch { FieldBatchStrip(editor: editor) }
                    FieldTools(editor: editor, bottomSheet: true, contentHeight: layout.size.height) { encryptedRoute = .export }
                }
            }
        }
        .padding(.horizontal, DS.gap)
        .padding(.bottom, 6)
        .id(editor.photoID)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(FieldStrings.text("app.name"))
                .font(.custom("Songti SC", size: 27, relativeTo: .title2).bold())
                .minimumScaleFactor(0.7)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 5)
            Button { photoPicker = true } label: {
                Image(systemName: "photo.on.rectangle").fieldToolbarIcon()
            }
            .buttonStyle(PressDown())
            .accessibilityLabel(FieldStrings.text("import.open_another"))
            .disabled(editor.isExporting)

            Button {
                editor.close()
            } label: {
                Image(systemName: "xmark").fieldToolbarIcon()
            }
            .buttonStyle(PressDown())
            .accessibilityLabel(FieldStrings.text("photo.close"))
            .disabled(editor.isExporting)
        }
    }
}

extension View {
    func fieldToolbarIcon() -> some View {
        font(.system(size: 15, weight: .medium))
            .foregroundStyle(DS.ink)
            .frame(width: DS.touch, height: DS.touch)
            .glass(Circle(), interactive: true)
            .contentShape(Circle())
    }
}

extension UTType {
    static let fieldEncrypted = UTType(exportedAs: "com.ding.tonewell.field.tfenc", conformingTo: .data)
}
