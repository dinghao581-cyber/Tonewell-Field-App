import CommonCrypto
import CryptoKit
import Foundation
import Security

enum FieldEncryptionError: Error {
    case invalidFile, invalidCredentials, random, keyDerivation, deviceUnavailable, storage
    case keychain(OSStatus)
}

extension Data {
    mutating func fieldWipe() {
        resetBytes(in: startIndex..<endIndex)
        removeAll(keepingCapacity: false)
    }
}

enum FieldEncryptionKeys {
    static let defaultIterations: UInt32 = 4_000_000
    /// Writers use 2,000,000; readers refuse more than 4,000,000 so an edited header cannot force a long, uncancellable run.
    static let allowedIterations: ClosedRange<UInt32> = 1_000_000...4_000_000

    static func random(_ count: Int) throws -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, count, bytes.baseAddress!)
        }
        guard status == errSecSuccess else {
            data.fieldWipe()
            throw FieldEncryptionError.random
        }
        return data
    }

    static func normalize(_ passphrase: String) -> String {
        passphrase.decomposedStringWithCompatibilityMapping
    }

    static func independentKey(entropy: Data, passphrase: Data, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        guard entropy.count == 32, salt.count == 32, !passphrase.isEmpty, allowedIterations.contains(iterations)
        else { throw FieldEncryptionError.invalidCredentials }
        var input = Data(count: 64)
        defer { input.fieldWipe() }
        let status = input.withUnsafeMutableBytes { output in
            _ = entropy.copyBytes(to: output.bindMemory(to: UInt8.self))
            return passphrase.withUnsafeBytes { password in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         password.baseAddress!.assumingMemoryBound(to: CChar.self), password.count,
                                         saltBytes.baseAddress!.assumingMemoryBound(to: UInt8.self), saltBytes.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations,
                                         output.baseAddress!.advanced(by: 32).assumingMemoryBound(to: UInt8.self), 32)
                }
            }
        }
        guard status == kCCSuccess else { throw FieldEncryptionError.keyDerivation }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: input), salt: salt,
                                     info: Data("TonewellField v1 independent".utf8), outputByteCount: 32)
    }
}

struct FieldMnemonic: Sendable {
    static let english: Self? = {
        let fingerprint = "2f5eed53a4727b4bf8880d8f3f199efc90e58503646d9ff8eff3a2ed3b24dbda"
        guard let url = Bundle.main.url(forResource: "bip39-english", withExtension: "txt"),
              let data = try? Data(contentsOf: url),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == fingerprint
        else { return nil }
        let words = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        guard words.count == 2048, Set(words).count == 2048 else { return nil }
        return Self(words: words, positions: Dictionary(uniqueKeysWithValues: words.enumerated().map { ($1, $0) }))
    }()

    let words: [String]
    private let positions: [String: Int]

    func encode(_ entropy: Data) throws -> [String] {
        guard entropy.count == 32 else { throw FieldEncryptionError.invalidCredentials }
        let checksum = SHA256.hash(data: entropy).withUnsafeBytes { $0[0] }
        var bits = Data(entropy)
        bits.append(checksum)
        defer { bits.fieldWipe() }
        return (0..<24).map { word in
            let index = (word * 11..<(word + 1) * 11).reduce(0) { value, bit in
                (value << 1) | Int((bits[bit / 8] >> (7 - bit % 8)) & 1)
            }
            return words[index]
        }
    }

    func decode(_ phrase: [String]) throws -> Data {
        guard phrase.count == 24 else { throw FieldEncryptionError.invalidCredentials }
        var bits = Data(count: 33)
        defer { bits.fieldWipe() }
        for (word, text) in phrase.enumerated() {
            let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let index = positions[normalized] else { throw FieldEncryptionError.invalidCredentials }
            for offset in 0..<11 {
                let bit = word * 11 + offset
                bits[bit / 8] |= UInt8((index >> (10 - offset)) & 1) << (7 - bit % 8)
            }
        }
        var entropy = Data(bits.prefix(32))
        guard SHA256.hash(data: entropy).withUnsafeBytes({ $0[0] }) == bits[32] else {
            entropy.fieldWipe()
            throw FieldEncryptionError.invalidCredentials
        }
        return entropy
    }

    func suggestions(for prefix: String) -> [String] {
        let prefix = prefix.lowercased()
        guard !prefix.isEmpty, positions[prefix] == nil else { return [] }
        return Array(words.lazy.filter { $0.hasPrefix(prefix) }.prefix(4))
    }
}

/// Transfers an owned byte buffer to one worker operation and zeroes it when that operation finishes.
final class FieldSecretBuffer: @unchecked Sendable {
    private var bytes: Data
    private let lock = NSLock()

    init(_ bytes: Data) { self.bytes = bytes }

    deinit { bytes.fieldWipe() }

    func consume<T>(_ action: (Data) throws -> T) rethrows -> T {
        try lock.withLock {
            defer { bytes.fieldWipe() }
            return try action(bytes)
        }
    }
}
