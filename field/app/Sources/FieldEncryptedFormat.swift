import CryptoKit
import Foundation

enum FieldEncryptionLevel: UInt8, Sendable {
    case device = 1
    case independent = 2

    var titleKey: String { self == .device ? "enc.device" : "enc.independent" }
}

/// TFENC v1 framing. Cryptographic constructions and byte offsets are specified in docs/field/FORMAT.md.
enum FieldEncryptedFormat {
    static let chunkSize = 64 * 1024
    static let recordSize = chunkSize + 16
    static let fixedHeaderSize = 40
    private static let magic = Data("TFENC".utf8)
    private static let payloadInfo = Data("TonewellField v1 payload".utf8)
    static let deviceInfo = Data("TonewellField v1 device".utf8)
    static let deviceSuite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256

    enum Method: UInt8 {
        case hpke = 1, deviceKeychain = 2, independent = 3

        var level: FieldEncryptionLevel { self == .independent ? .independent : .device }
        var parametersSize: Int {
            switch self {
            case .hpke: return 65
            case .deviceKeychain: return 0
            case .independent: return 36
            }
        }
        var wrapSize: Int { self == .hpke ? 48 : 60 }
    }

    struct Header {
        let method: Method
        let batchID: Data
        let fileNonce: Data
        let parameters: Data
        let aad: Data
        let wrappedDEK: Data

        var level: FieldEncryptionLevel { method.level }
        var salt: Data { Data(parameters.prefix(32)) }
        var iterations: UInt32 { UInt32(bigEndianBytes: parameters.suffix(4)) }
    }

    struct Metadata: Codable, Equatable, Sendable {
        let version: Int
        let utc: String
        let width: Int
        let height: Int
        let type: FieldExportFormat
        let imageBytes: Int
        let paddingBytes: String

        init(date: Date, width: Int, height: Int, type: FieldExportFormat, imageBytes: Int, padding: Int = 0) {
            self.init(utc: date.ISO8601Format(), width: width, height: height, type: type,
                      imageBytes: imageBytes, padding: padding)
        }

        private init(utc: String, width: Int, height: Int, type: FieldExportFormat, imageBytes: Int, padding: Int) {
            version = 1
            self.utc = utc
            self.width = width
            self.height = height
            self.type = type
            self.imageBytes = imageBytes
            paddingBytes = String(format: "%05d", padding)
        }

        func withPadding(_ padding: Int) -> Self {
            Self(utc: utc, width: width, height: height, type: type, imageBytes: imageBytes, padding: padding)
        }
    }

    struct PlainPhoto: Sendable {
        let metadata: Metadata
        var image: Data
    }

    struct FileMaterial {
        let dek: SymmetricKey
        let nonce: Data

        static func fresh() throws -> Self {
            Self(dek: SymmetricKey(size: .bits256), nonce: try FieldEncryptionKeys.random(16))
        }
    }

    enum Wrapper {
        case hpke(P256.KeyAgreement.PublicKey)
        case deviceKeychain(SymmetricKey)
        case independent(SymmetricKey, salt: Data, iterations: UInt32)
    }

    static func seal(_ photo: PlainPhoto, batchID: Data, wrapper: Wrapper, material: FileMaterial,
                     wrapNonce: ChaChaPoly.Nonce? = nil, write: (Data) throws -> Void) throws {
        guard batchID.count == 16, material.nonce.count == 16, material.dek.bitCount == 256,
              !photo.image.isEmpty, photo.image.count == photo.metadata.imageBytes,
              photo.metadata.width > 0, photo.metadata.height > 0
        else { throw FieldEncryptionError.invalidFile }
        try Task.checkCancellation()

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let jsonSize = try encoder.encode(photo.metadata).count
        guard jsonSize <= 4096 else { throw FieldEncryptionError.invalidFile }
        let unpadded = 4 + jsonSize + photo.image.count
        let padding = (chunkSize - unpadded % chunkSize) % chunkSize
        let json = try encoder.encode(photo.metadata.withPadding(padding))
        guard json.count == jsonSize else { throw FieldEncryptionError.invalidFile }
        var chunk = Data(bigEndian: UInt32(jsonSize))
        chunk.reserveCapacity(chunkSize)
        chunk.append(json)
        defer { chunk.fieldWipe() }

        try write(makeHeader(batchID: batchID, wrapper: wrapper, material: material, wrapNonce: wrapNonce))
        let key = payloadKey(dek: material.dek, fileNonce: material.nonce)
        let count = (unpadded + padding) / chunkSize
        var imageOffset = 0
        for index in 0..<count {
            try Task.checkCancellation()
            let take = min(chunkSize - chunk.count, photo.image.count - imageOffset)
            chunk.append(contentsOf: photo.image[imageOffset..<(imageOffset + take)])
            imageOffset += take
            let last = index == count - 1
            if last { chunk.append(Data(count: padding)) }
            let sealed = try ChaChaPoly.seal(chunk, using: key, nonce: nonce(index, last: last))
            var record = sealed.ciphertext
            record.append(sealed.tag)
            try write(record)
            chunk.resetBytes(in: 0..<chunk.count)
            chunk.removeAll(keepingCapacity: true)
        }
    }

    static func readHeader(read: (Int) throws -> Data) throws -> Header {
        var prefix = try read(fixedHeaderSize)
        guard prefix.count == fixedHeaderSize, prefix.prefix(5) == magic, prefix[5] == 1,
              let method = Method(rawValue: prefix[39]), prefix[6] == method.level.rawValue
        else { throw FieldEncryptionError.invalidFile }
        let batchID = Data(prefix[7..<23])
        let fileNonce = Data(prefix[23..<39])
        let parameters = try read(method.parametersSize)
        guard parameters.count == method.parametersSize else { throw FieldEncryptionError.invalidFile }
        if method == .independent {
            guard FieldEncryptionKeys.allowedIterations.contains(UInt32(bigEndianBytes: parameters.suffix(4)))
            else { throw FieldEncryptionError.invalidFile }
        }
        prefix.append(parameters)
        let wrappedDEK = try read(method.wrapSize)
        guard wrappedDEK.count == method.wrapSize else { throw FieldEncryptionError.invalidFile }
        return Header(method: method, batchID: batchID, fileNonce: fileNonce, parameters: parameters,
                      aad: Data(SHA256.hash(data: prefix)), wrappedDEK: wrappedDEK)
    }

    static func open(_ header: Header, dek: SymmetricKey, read: (Int) throws -> Data) throws -> PlainPhoto {
        let key = payloadKey(dek: dek, fileNonce: header.fileNonce)
        var record = try read(recordSize)
        var metadata: Metadata?
        var image = Data()
        var success = false
        defer { if !success { image.fieldWipe() } }
        var index = 0
        var padding = 0
        while true {
            try Task.checkCancellation()
            guard record.count == recordSize else { throw FieldEncryptionError.invalidFile }
            let next = try read(recordSize)
            let last = next.isEmpty
            let box = try ChaChaPoly.SealedBox(nonce: nonce(index, last: last),
                                               ciphertext: record.prefix(chunkSize), tag: record.suffix(16))
            var chunk = try ChaChaPoly.open(box, using: key)
            defer { chunk.fieldWipe() }
            var offset = 0
            if index == 0 {
                let length = Int(UInt32(bigEndianBytes: chunk.prefix(4)))
                guard (1...4096).contains(length) else { throw FieldEncryptionError.invalidFile }
                let decoded = try JSONDecoder().decode(Metadata.self, from: chunk[4..<(4 + length)])
                guard decoded.version == 1, decoded.width > 0, decoded.height > 0,
                      (try? Date(decoded.utc, strategy: .iso8601)) != nil, decoded.utc.hasSuffix("Z"),
                      decoded.imageBytes > 0, decoded.paddingBytes.utf8.count == 5,
                      decoded.paddingBytes.utf8.allSatisfy({ (48...57).contains($0) }),
                      let pad = Int(decoded.paddingBytes), (0..<chunkSize).contains(pad)
                else { throw FieldEncryptionError.invalidFile }
                metadata = decoded
                padding = pad
                // One allocation for the whole photo: growing would leave earlier copies in freed memory.
                image.reserveCapacity(decoded.imageBytes)
                offset = 4 + length
            }
            guard let metadata else { throw FieldEncryptionError.invalidFile }
            let imageEnd = offset + min(chunk.count - offset, metadata.imageBytes - image.count)
            image.append(contentsOf: chunk[offset..<imageEnd])
            if last {
                guard image.count == metadata.imageBytes, chunk.count - imageEnd == padding,
                      chunk[imageEnd...].allSatisfy({ $0 == 0 })
                else { throw FieldEncryptionError.invalidFile }
                try Task.checkCancellation()
                success = true
                return PlainPhoto(metadata: metadata, image: image)
            }
            guard imageEnd == chunk.count, image.count < metadata.imageBytes
            else { throw FieldEncryptionError.invalidFile }
            record = next
            index += 1
        }
    }

    static func unwrap(_ header: Header, key: SymmetricKey) throws -> SymmetricKey {
        var dek = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: header.wrappedDEK),
                                      using: key, authenticating: header.aad)
        defer { dek.fieldWipe() }
        return SymmetricKey(data: dek)
    }

    static func unwrapDevice<Key: HPKEDiffieHellmanPrivateKey>(_ header: Header, key: Key) throws -> SymmetricKey {
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: deviceSuite,
                                          info: deviceInfo, encapsulatedKey: header.parameters)
        var dek = try recipient.open(header.wrappedDEK, authenticating: header.aad)
        defer { dek.fieldWipe() }
        return SymmetricKey(data: dek)
    }

    private static func makeHeader(batchID: Data, wrapper: Wrapper, material: FileMaterial,
                                   wrapNonce: ChaChaPoly.Nonce?) throws -> Data {
        let method: Method
        let parameters: Data
        var sender: HPKE.Sender?
        var key: SymmetricKey?
        switch wrapper {
        case .hpke(let publicKey):
            method = .hpke
            let hpke = try HPKE.Sender(recipientKey: publicKey, ciphersuite: deviceSuite, info: deviceInfo)
            parameters = hpke.encapsulatedKey
            sender = hpke
        case .deviceKeychain(let kek):
            method = .deviceKeychain
            parameters = Data()
            key = kek
        case .independent(let kek, let salt, let iterations):
            guard salt.count == 32, FieldEncryptionKeys.allowedIterations.contains(iterations)
            else { throw FieldEncryptionError.invalidFile }
            method = .independent
            parameters = salt + Data(bigEndian: iterations)
            key = kek
        }
        guard parameters.count == method.parametersSize else { throw FieldEncryptionError.invalidFile }
        var prefix = magic
        prefix.append(contentsOf: [1, method.level.rawValue])
        prefix.append(batchID)
        prefix.append(material.nonce)
        prefix.append(method.rawValue)
        prefix.append(parameters)
        let aad = Data(SHA256.hash(data: prefix))
        var dek = material.dek.withUnsafeBytes { Data($0) }
        defer { dek.fieldWipe() }
        if var sender {
            prefix.append(try sender.seal(dek, authenticating: aad))
        } else if let key {
            prefix.append(try ChaChaPoly.seal(dek, using: key, nonce: wrapNonce, authenticating: aad).combined)
        } else {
            throw FieldEncryptionError.invalidFile
        }
        return prefix
    }

    private static func payloadKey(dek: SymmetricKey, fileNonce: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: dek, salt: fileNonce, info: payloadInfo, outputByteCount: 32)
    }

    private static func nonce(_ index: Int, last: Bool) throws -> ChaChaPoly.Nonce {
        // An Int-sized file cannot exhaust the low 64 bits of the 88-bit age counter.
        var bytes = Data(count: 3)
        bytes.append(Data(bigEndian: UInt64(index)))
        bytes.append(last ? 1 : 0)
        return try ChaChaPoly.Nonce(data: bytes)
    }
}

private extension Data {
    init<T: FixedWidthInteger>(bigEndian value: T) {
        self = Swift.withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}

private extension UInt32 {
    init(bigEndianBytes: Data.SubSequence) {
        self = bigEndianBytes.reduce(0) { ($0 << 8) | UInt32($1) }
    }
}
