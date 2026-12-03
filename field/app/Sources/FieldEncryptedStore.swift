import CryptoKit
import Darwin
import Foundation
import LocalAuthentication

enum FieldEncryptedStore {
    struct Entry: Identifiable {
        let url: URL
        let date: Date
        let size: Int
        let level: FieldEncryptionLevel

        var id: URL { url }
    }

    struct Batch {
        let id: Data
        let date: Date
        let wrapper: FieldEncryptedFormat.Wrapper

        static func device(context: LAContext) throws -> Self {
            Self(id: try FieldEncryptionKeys.random(16), date: .now, wrapper: try FieldDeviceKey.wrapper(context: context))
        }

        static func independent(entropy: Data, passphrase: Data) throws -> Self {
            let (id, salt) = try FieldEncryptedStore.independentParameters()
            let iterations = FieldEncryptionKeys.defaultIterations
            let key = try FieldEncryptionKeys.independentKey(entropy: entropy, passphrase: passphrase,
                                                            salt: salt, iterations: iterations)
            return Self(id: id, date: .now, wrapper: .independent(key, salt: salt, iterations: iterations))
        }
    }

    static func independentParameters() throws -> (id: Data, salt: Data) {
        (try FieldEncryptionKeys.random(16), try FieldEncryptionKeys.random(32))
    }

    enum Credentials {
        case device(LAContext)
        case independent(entropy: Data, passphrase: Data)
    }

    private static let folderLock = NSLock()
    private static var didRemoveInterruptedWrites = false

    static func prepareFolder() throws {
        _ = try folder()
    }

    private static func folder() throws -> URL {
        try folderLock.withLock {
            let manager = FileManager.default
            let directory = URL.documentsDirectory.appendingPathComponent("Encrypted", isDirectory: true)
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            if !didRemoveInterruptedWrites {
                let children = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                for child in children where child.pathExtension == "partial" {
                    let name = child.deletingPathExtension().lastPathComponent
                    guard name.hasPrefix(".tfenc-"), name.utf8.count == 39,
                          name.dropFirst(7).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                          try child.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
                    else { continue }
                    try manager.removeItem(at: child)
                }
                didRemoveInterruptedWrites = true
            }
            return directory
        }
    }

    static func list() throws -> [Entry] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let children = try FileManager.default.contentsOfDirectory(at: folder(), includingPropertiesForKeys: Array(keys),
                                                                   options: [.skipsHiddenFiles])
        return children.compactMap { url -> Entry? in
            guard url.pathExtension.lowercased() == "tfenc",
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let size = values.fileSize, let date = values.contentModificationDate,
                  let level = try? Self.level(at: url)
            else { return nil }
            return Entry(url: url, date: date, size: size, level: level)
        }
        .sorted { $0.date > $1.date }
    }

    static func level(at url: URL) throws -> FieldEncryptionLevel {
        try reading(url) { try FieldEncryptedFormat.readHeader(read: $0).level }
    }

    /// Seal into a hidden `.partial` file and, when `publish` is true, give it its final name.
    /// An unpublished file is removed by `discard` or, after a crash, by the next launch's clean-up.
    static func save(_ photo: FieldEncryptedFormat.PlainPhoto, batch: Batch, publish: Bool = true) throws -> URL {
        let directory = try folder()
        let temporary = directory.appendingPathComponent(".tfenc-\(try hex(16)).partial")
        let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw FieldEncryptionError.storage }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var keep = false
        defer {
            try? handle.close()
            if !keep { try? FileManager.default.removeItem(at: temporary) }
        }
        // The only bytes written to the temporary file are authenticated ciphertext and its header.
        // A fresh identifier per file, so files of one export cannot be linked by it.
        try FieldEncryptedFormat.seal(photo, batchID: try FieldEncryptionKeys.random(16), wrapper: batch.wrapper,
                                      material: .fresh()) {
            try handle.write(contentsOf: $0)
        }
        try handle.synchronize()
        try handle.close()
        if !publish {
            keep = true
            return temporary
        }
        return try self.publish(temporary, date: batch.date)
    }

    /// Remove one encrypted file of the app's own folder. Files elsewhere (opened from Files) are never touched.
    static func delete(_ url: URL) throws {
        let directory = try folder().resolvingSymlinksInPath().standardizedFileURL
        guard url.pathExtension.lowercased() == "tfenc",
              url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == directory
        else { throw FieldEncryptionError.storage }
        try FileManager.default.removeItem(at: url)
    }

    static func discard(_ pending: URL) {
        guard pending.pathExtension == "partial", pending.lastPathComponent.hasPrefix(".tfenc-") else { return }
        try? FileManager.default.removeItem(at: pending)
    }

    /// Give a sealed `.partial` file its final, dated name (never overwriting another file).
    static func publish(_ temporary: URL, date: Date) throws -> URL {
        let directory = try folder()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        // UTC, so the name together with the file date does not reveal the time zone of the export.
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd_HHmmss'Z'"
        let stamp = formatter.string(from: date)
        for _ in 0..<16 {
            try Task.checkCancellation()
            let destination = directory.appendingPathComponent("\(stamp)_\(try hex(2)).tfenc")
            if renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return destination }
            guard errno == EEXIST else { throw FieldEncryptionError.storage }
        }
        throw FieldEncryptionError.storage
    }

    static func open(_ url: URL, credentials: Credentials) throws -> FieldEncryptedFormat.PlainPhoto {
        try reading(url) { read in
            let header = try FieldEncryptedFormat.readHeader(read: read)
            let dek: SymmetricKey
            switch (header.level, credentials) {
            case (.device, .device(let context)):
                dek = try FieldDeviceKey.unwrap(header, context: context)
            case (.independent, .independent(let entropy, let passphrase)):
                let key = try FieldEncryptionKeys.independentKey(entropy: entropy, passphrase: passphrase,
                               salt: header.salt, iterations: header.iterations)
                dek = try FieldEncryptedFormat.unwrap(header, key: key)
            default:
                throw FieldEncryptionError.invalidCredentials
            }
            return try FieldEncryptedFormat.open(header, dek: dek, read: read)
        }
    }

    private static func reading<T>(_ url: URL, _ body: ((Int) throws -> Data) throws -> T) throws -> T {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        func readFile(_ url: URL) throws -> T {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return try body { count in
                var bytes = Data()
                while bytes.count < count {
                    guard let part = try handle.read(upToCount: count - bytes.count), !part.isEmpty else { break }
                    bytes.append(part)
                }
                return bytes
            }
        }
        guard granted else { return try readFile(url) }
        // File providers can materialize or move imported files during coordinated reads.
        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { local in
            result = Result { try readFile(local) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw FieldEncryptionError.storage }
        return try result.get()
    }

    private static func hex(_ count: Int) throws -> String {
        try FieldEncryptionKeys.random(count).map { String(format: "%02x", $0) }.joined()
    }
}
