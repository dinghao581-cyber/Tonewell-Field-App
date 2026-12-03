#if FIELD_TEST_HOOKS
import CryptoKit
import Darwin
import Foundation
import LocalAuthentication
import Security

enum FieldEncryptionSelfTest {
    private struct Failure: Error { let reason: String }
    private static let vectorPassphrase = "Café Ångström"
    private static let benchmarkPassphrase = "Field test 2026"
    private static let vectorEntropy = Data(0..<32)

    static func run() async {
        do {
            guard let flag = CommandLine.arguments.firstIndex(of: "--field-encryption-test"),
                  CommandLine.arguments.indices.contains(flag + 1), let mnemonic = FieldMnemonic.english
            else { throw Failure(reason: "missing encryption test inputs or word list") }
            // A relative path is inside the app's own container (devices, where its absolute path is unknown).
            let argument = CommandLine.arguments[flag + 1]
            let inputs = argument.hasPrefix("/") ? URL(fileURLWithPath: argument, isDirectory: true)
                : URL.homeDirectory.appendingPathComponent(argument, isDirectory: true)
            try checkVectors(inputs, mnemonic: mnemonic)
            try checkDeviceFraming()
            try checkUniqueness()
            try await check48MP(inputs)
            print("FIELD_ENCRYPTION_PASS")
            fflush(stdout)
            exit(0)
        } catch {
            print("FIELD_ENCRYPTION_FAIL \((error as? Failure)?.reason ?? String(describing: error))")
            fflush(stdout)
            exit(1)
        }
    }

    private static func require(_ predicate: @autoclosure () throws -> Bool, _ reason: String) throws {
        guard try predicate() else { throw Failure(reason: reason) }
    }

    private static func rejects(_ reason: String, _ attempt: () throws -> Void) throws {
        do { try attempt() }
        catch { return }
        throw Failure(reason: "accepted \(reason)")
    }

    private static func checkVectors(_ inputs: URL, mnemonic: FieldMnemonic) throws {
        let vectors = try JSONDecoder().decode([[String]].self, from: Data(contentsOf: inputs.appendingPathComponent("bip39.json")))
        try require(vectors.count == 8, "official BIP-39 fixture count")
        for vector in vectors {
            let key = try fromHex(vector[0])
            let words = vector[1].split(separator: " ").map(String.init)
            try require(try mnemonic.encode(key) == words, "BIP-39 encode")
            try require(try mnemonic.decode(words) == key, "BIP-39 decode")
        }
        try rejects("bad BIP-39 checksum") {
            _ = try mnemonic.decode(Array(repeating: "abandon", count: 24))
        }

        let image = Data(Array(repeating: Array(UInt8.min...UInt8.max), count: 512).joined())
        let date = try Date("2026-11-29T00:00:00Z", strategy: .iso8601)
        let photo = FieldEncryptedFormat.PlainPhoto(metadata: .init(date: date, width: 512, height: 256,
                                                                  type: .jpeg, imageBytes: image.count), image: image)
        let salt = Data(0x20...0x3f)
        let iterations: UInt32 = 1_000_000
        let key = try FieldEncryptionKeys.independentKey(entropy: vectorEntropy, passphrase: normalized(vectorPassphrase),
                                                         salt: salt, iterations: iterations)
        let material = FieldEncryptedFormat.FileMaterial(dek: SymmetricKey(data: Data(0x40...0x5f)), nonce: Data(0x70...0x7f))
        let batch = Data(0x60...0x6f)
        let vector = try seal(photo, batch: batch, wrapper: .independent(key, salt: salt, iterations: iterations),
                              material: material, nonce: ChaChaPoly.Nonce(data: Data(0x80...0x8b)))
        let expected = try Data(contentsOf: inputs.appendingPathComponent("vector.bin"))
        try require(vector == expected && vector.count == 196_792, "Swift output differs from FORMAT.md")
        try require(try unseal(vector, key: key).image == image, "vector round trip")

        let wrongWords = try mnemonic.encode(Data(repeating: 1, count: 32))
        let wrongEntropy = try mnemonic.decode(wrongWords)
        let wrongKey = try FieldEncryptionKeys.independentKey(entropy: wrongEntropy, passphrase: normalized(vectorPassphrase),
                                                             salt: salt, iterations: iterations)
        let wrongPass = try FieldEncryptionKeys.independentKey(entropy: vectorEntropy, passphrase: normalized("Wrong phrase"),
                                                              salt: salt, iterations: iterations)
        try rejects("valid checksum wrong words") { _ = try unseal(vector, key: wrongKey) }
        try rejects("wrong passphrase") { _ = try unseal(vector, key: wrongPass) }
        var low = vector
        low.replaceSubrange(72..<76, with: [0, 0x0f, 0x42, 0x3f])
        try rejects("iteration floor") { _ = try unseal(low, key: key) }
        var high = vector
        high.replaceSubrange(72..<76, with: [0x00, 0x3d, 0x09, 0x01])
        try rejects("iteration ceiling") { _ = try unseal(high, key: key) }

        let second = try seal(photo, batch: batch, wrapper: .independent(key, salt: salt, iterations: iterations),
                              material: .fresh())
        let start = 136
        let stride = FieldEncryptedFormat.recordSize
        for (field, offset) in [
            ("magic", 0), ("version", 5), ("level", 6), ("batch ID", 7), ("file nonce", 23),
            ("method", 39), ("salt", 40), ("iterations", 75), ("wrap nonce", 76),
            ("wrapped DEK", 88), ("wrap tag", 120), ("chunk data", start), ("chunk tag", start + stride - 1),
        ] {
            var changed = vector
            changed[offset] ^= 1
            try rejects("changed \(field)") { _ = try unseal(changed, key: key) }
        }
        try rejects("truncated byte") { _ = try unseal(Data(vector.dropLast()), key: key) }
        try rejects("appended byte") { _ = try unseal(vector + Data([0]), key: key) }
        try rejects("appended chunk") { _ = try unseal(vector + vector.suffix(stride), key: key) }
        try rejects("missing last chunk") { _ = try unseal(Data(vector.dropLast(stride)), key: key) }
        var swapped = vector
        swapped.replaceSubrange(start..<(start + 2 * stride), with:
            vector[(start + stride)..<(start + 2 * stride)] + vector[start..<(start + stride)])
        try rejects("swapped chunks") { _ = try unseal(swapped, key: key) }
        var moved = vector
        moved.replaceSubrange(start..<(start + stride), with: second[start..<(start + stride)])
        try rejects("chunk from another file") { _ = try unseal(moved, key: key) }
        print("FIELD_ENCRYPTION_VECTORS swift_exact=1 bip39=8 header_and_payload_tamper=1 wrong_credentials=1 iteration_bounds=1")
        try fuzz(vector, key: key)
    }

    /// F5: random corruptions of a valid file and random garbage must never open and never crash.
    private static func fuzz(_ vector: Data, key: SymmetricKey) throws {
        var state: UInt64 = 0x5EED_F1E1_D2026
        func next() -> UInt64 {  // SplitMix64: fixed seed, so a failure can be replayed
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        func below(_ n: Int) -> Int { Int(next() % UInt64(max(1, n))) }
        var opened = 0
        let rounds = 3000
        for round in 0..<rounds {
            var data = vector
            for _ in 0..<(1 + below(3)) {
                switch below(6) {
                case 0: let i = below(data.count); data[i] ^= UInt8(1 << below(8))
                case 1: data[below(data.count)] = UInt8(truncatingIfNeeded: next())
                case 2: data = Data(data.prefix(below(data.count)))
                case 3: data.insert(contentsOf: (0..<(1 + below(64))).map { _ in UInt8(truncatingIfNeeded: next()) }, at: below(data.count + 1))
                case 4:
                    let a = below(data.count), b = min(data.count, a + 1 + below(70_000))
                    data.insert(contentsOf: data[a..<b], at: below(data.count + 1))
                default:
                    let a = below(data.count), b = min(data.count, a + 1 + below(70_000))
                    data.removeSubrange(a..<b)
                }
                if data.isEmpty { break }
            }
            if data == vector { continue }
            if (try? unseal(data, key: key)) != nil {
                opened += 1
                print("FIELD_ENCRYPTION_FUZZ_OPENED round=\(round)")
            }
        }
        for _ in 0..<1000 {
            let garbage = Data((0..<below(400)).map { _ in UInt8(truncatingIfNeeded: next()) })
            var prefixed = Data("TFENC".utf8) + Data([1, 2]) + garbage
            if (try? unseal(garbage, key: key)) != nil { opened += 1 }
            if prefixed.count > 39 { prefixed[39] = 3 }
            if (try? unseal(prefixed, key: key)) != nil { opened += 1 }
        }
        try require(opened == 0, "\(opened) corrupted files opened")
        print("FIELD_ENCRYPTION_FUZZ mutations=\(rounds) garbage=2000 opened=0")
    }

    private static func checkDeviceFraming() throws {
        let image = Data([1, 2, 3])
        let photo = FieldEncryptedFormat.PlainPhoto(metadata: .init(date: .now, width: 1, height: 1, type: .jpeg,
                                                                  imageBytes: image.count), image: image)
        let device = P256.KeyAgreement.PrivateKey()
        let sealed = try seal(photo, batch: FieldEncryptionKeys.random(16), wrapper: .hpke(device.publicKey), material: .fresh())
        try require(try unseal(sealed) { try FieldEncryptedFormat.unwrapDevice($0, key: device) }.image == image,
                    "device HPKE framing")
        try rejects("another HPKE recipient") {
            let other = P256.KeyAgreement.PrivateKey()
            _ = try unseal(sealed) { try FieldEncryptedFormat.unwrapDevice($0, key: other) }
        }
        for offset in [0, 5, 6, 7, 23, 39, 40, 105, 152] {
            var changed = sealed
            changed[offset] ^= 1
            try rejects("device header byte \(offset)") {
                _ = try unseal(changed) { try FieldEncryptedFormat.unwrapDevice($0, key: device) }
            }
        }
        print("FIELD_ENCRYPTION_HPKE software_recipient=1 device_header_tamper=1")
    }

    private static func checkUniqueness() throws {
        let key = SymmetricKey(size: .bits256)
        let image = Data([1])
        let photo = FieldEncryptedFormat.PlainPhoto(metadata: .init(date: .now, width: 1, height: 1, type: .jpeg,
                                                                   imageBytes: image.count), image: image)
        var deks = Set<Data>(), nonces = Set<Data>(), batches = Set<Data>(), salts = Set<Data>()
        for _ in 0..<1_000 {
            // Exercise production randomness and write a complete encrypted file per iteration.
            // The KEK fixture is reused because this test checks randomness, not PBKDF2 throughput.
            let (batch, salt) = try FieldEncryptedStore.independentParameters()
            let blob = try seal(photo, batch: batch,
                                wrapper: .independent(key, salt: salt, iterations: FieldEncryptionKeys.defaultIterations),
                                material: .fresh())
            let header = try FieldEncryptedFormat.readHeader(read: reader(blob))
            let dek = try FieldEncryptedFormat.unwrap(header, key: key)
            deks.insert(dek.withUnsafeBytes { Data($0) })
            nonces.insert(header.fileNonce)
            batches.insert(header.batchID)
            salts.insert(header.salt)
        }
        try require([deks.count, nonces.count, batches.count, salts.count].allSatisfy({ $0 == 1_000 }),
                    "duplicate random export material")
        print("FIELD_ENCRYPTION_UNIQUENESS files=1000")
    }

    private static func check48MP(_ inputs: URL) async throws {
        let inputFile = inputs.appendingPathComponent("input.heic")
        let original = try Data(contentsOf: inputFile)
        try FileManager.default.removeItem(at: inputFile)
        try require(try FieldDeviceKey.itemAttributes().isEmpty, "unexpected initial Keychain item")
        let base = try FieldPhotoPipeline.load(original)
        let detected = try await FieldPhotoPipeline.finishDetection(base)
        try require(detected.detectionComplete && !detected.faces.isEmpty, "48 MP face detection")
        var edits = FieldEdits()
        edits.neutral = false
        let photo = try FieldPhotoPipeline.encryptedPhoto(detected, edits: edits, prediction: nil, format: .heic, date: .now)
        try require(photo.metadata.width * photo.metadata.height == 48_000_000, "48 MP export size")

        let credentials: FieldEncryptedStore.Credentials = .independent(entropy: vectorEntropy,
                                                                        passphrase: normalized(benchmarkPassphrase))
        let kdfStart = ContinuousClock.now
        let batch = try FieldEncryptedStore.Batch.independent(entropy: vectorEntropy, passphrase: normalized(benchmarkPassphrase))
        let kdf = milliseconds(kdfStart)
        let exportStart = ContinuousClock.now
        let url = try FieldEncryptedStore.save(photo, batch: batch)
        let sealTime = milliseconds(exportStart)
        try require(try FieldEncryptedStore.list().contains { $0.url.lastPathComponent == url.lastPathComponent && $0.level == .independent },
                    "encrypted listing or file publish")
        try scan(photos: [original, photo.image])
        try require(try FieldDeviceKey.itemAttributes().isEmpty, "independent export wrote Keychain")
        let openStart = ContinuousClock.now
        let opened = try FieldEncryptedStore.open(url, credentials: credentials)
        let view = try FieldEncryptedLibrary.Viewer.make(opened)
        let openTime = milliseconds(openStart)
        try require(opened.image == photo.image && view.preview.width > 0, "48 MP round trip or viewer preview")
        try scan(photos: [original, photo.image])
        try require(try FieldDeviceKey.itemAttributes().isEmpty, "independent open wrote Keychain")
        let peak = peakFootprint()
        try require(sealTime > 0 && sealTime <= 1500 && openTime > 0 && openTime <= 2000 &&
                    kdf > 0 && peak > 0 && peak <= 2_283_000_000, "F2 performance budget")
        let hash = SHA256.hash(data: photo.image).map { String(format: "%02x", $0) }.joined()
        print("FIELD_ENCRYPTION_48MP kdf_ms=\(kdf) seal_ms=\(sealTime) open_ms=\(openTime) peak_bytes=\(peak) image_bytes=\(photo.image.count) sha256=\(hash)")
        fflush(stdout)

        let context = LAContext()
        var laError: NSError?
        let available = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &laError)
        print("FIELD_ENCRYPTION_DEVICE enclave=\(SecureEnclave.isAvailable) local_auth=\(available) la_error=\(laError?.code ?? 0)")
        fflush(stdout)
        let deviceBatch = try FieldEncryptedStore.Batch.device(context: context)
        let deviceURL = try FieldEncryptedStore.save(photo, batch: deviceBatch)
        let method = try FieldEncryptedFormat.readHeader(read: reader(Data(contentsOf: deviceURL))).method
        let reopened = try FieldEncryptedStore.open(deviceURL, credentials: .device(context))
        try require(reopened.image == photo.image, "Keychain or enclave device round trip")
        let entries = try FieldDeviceKey.itemAttributes()
        let (account, acl) = try FieldDeviceKey.expectedAttributes(simulatorFallback: method == .deviceKeychain)
        try require(entries.count == 1 && entries[0][kSecAttrAccount as String] as? String == account &&
                    entries[0][kSecAttrAccessible as String] as? String == kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly as String,
                    "device Keychain account or accessibility")
        guard let access = entries[0][kSecAttrAccessControl as String] else { throw Failure(reason: "missing device Keychain ACL") }
        try require(CFEqual(access as CFTypeRef, acl), "device Keychain access-control flags")
        try scan(photos: [original, photo.image])
        print("FIELD_ENCRYPTION_DEVICE_PASS path=\(method == .hpke ? "enclave" : "keychain")")
    }

    private static func scan(photos: [Data]) throws {
        let fileManager = FileManager.default
        for name in ["Documents", "Library", "tmp", "Library/Caches"] {
            let root = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent(name)
            guard fileManager.fileExists(atPath: root.path) else { continue }
            var enumerationError: Error?
            guard let files = fileManager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                     errorHandler: { _, error in enumerationError = error; return false })
            else { throw Failure(reason: "cannot scan app container") }
            for case let file as URL in files where file.pathExtension != "tfenc" {
                try require(file.pathExtension != "partial", "unfinished encrypted file left behind")
                guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
                let data = try Data(contentsOf: file, options: .mappedIfSafe)
                let jpeg = data.starts(with: [0xff, 0xd8, 0xff])
                let isContainer = data.count >= 12 && data[4..<8] == Data("ftyp".utf8)
                let heic = isContainer && ["heic", "heix", "hevc", "hevx", "mif1", "msf1"].contains(
                    String(decoding: data[8..<12], as: UTF8.self))
                try require(!jpeg && !heic && !photos.contains { data.range(of: $0) != nil },
                            "plaintext image or signature in app container")
            }
            if let enumerationError { throw enumerationError }
        }
    }

    private static func normalized(_ passphrase: String) -> Data {
        Data(FieldEncryptionKeys.normalize(passphrase).utf8)
    }

    private static func seal(_ photo: FieldEncryptedFormat.PlainPhoto, batch: Data, wrapper: FieldEncryptedFormat.Wrapper,
                             material: FieldEncryptedFormat.FileMaterial, nonce: ChaChaPoly.Nonce? = nil) throws -> Data {
        var output = Data()
        try FieldEncryptedFormat.seal(photo, batchID: batch, wrapper: wrapper, material: material, wrapNonce: nonce) {
            output.append($0)
        }
        return output
    }

    private static func reader(_ data: Data) -> (Int) throws -> Data {
        var offset = 0
        return { count in
            let end = min(offset + count, data.count)
            defer { offset = end }
            return Data(data[offset..<end])
        }
    }

    private static func unseal(_ data: Data, key: SymmetricKey) throws -> FieldEncryptedFormat.PlainPhoto {
        try unseal(data) { try FieldEncryptedFormat.unwrap($0, key: key) }
    }

    private static func unseal(_ data: Data,
                               unwrap: (FieldEncryptedFormat.Header) throws -> SymmetricKey) throws -> FieldEncryptedFormat.PlainPhoto {
        let read = reader(data)
        let header = try FieldEncryptedFormat.readHeader(read: read)
        return try FieldEncryptedFormat.open(header, dek: unwrap(header), read: read)
    }

    private static func fromHex(_ text: String) throws -> Data {
        let hex = Array(text.utf8)
        var binary = Data()
        for index in stride(from: 0, to: hex.count, by: 2) {
            guard let byte = UInt8(String(decoding: hex[index..<(index + 2)], as: UTF8.self), radix: 16)
            else { throw Failure(reason: "invalid vector entropy") }
            binary.append(byte)
        }
        return binary
    }

    private static func milliseconds(_ start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now).components
        return Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
    }

    private static func peakFootprint() -> Int64 {
        var info = task_vm_info_data_t()
        let capacity = MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? info.ledger_phys_footprint_peak : 0
    }
}
#endif
