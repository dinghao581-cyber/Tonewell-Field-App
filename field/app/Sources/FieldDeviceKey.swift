import CryptoKit
import Foundation
import LocalAuthentication
import Security

enum FieldDeviceKey {
    private static let service = "com.ding.tonewell.field.encryption.v1"
    private static let enclaveAccount = "p256-enclave"
    private static let fallbackAccount = "device-kek"
    private static let creationLock = NSLock()

    static var isAvailable: Bool {
        var error: NSError?
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
    }

    static func wrapper(context: LAContext) throws -> FieldEncryptedFormat.Wrapper {
        guard isAvailable else { throw FieldEncryptionError.deviceUnavailable }
        #if targetEnvironment(simulator)
        // iOS 27.2 Simulator reports an enclave but rejects creation of a user-presence key.
        return .deviceKeychain(try creationLock.withLock { try keychainKEK(context: context, create: true) })
        #else
        let key = try creationLock.withLock { try enclaveKey(context: context, create: true) }
        return .hpke(key.publicKey)
        #endif
    }

    static func unwrap(_ header: FieldEncryptedFormat.Header, context: LAContext) throws -> SymmetricKey {
        guard isAvailable else { throw FieldEncryptionError.deviceUnavailable }
        switch header.method {
        case .hpke:
            return try FieldEncryptedFormat.unwrapDevice(header, key: enclaveKey(context: context, create: false))
        case .deviceKeychain:
            #if targetEnvironment(simulator)
            return try FieldEncryptedFormat.unwrap(header, key: keychainKEK(context: context, create: false))
            #else
            throw FieldEncryptionError.invalidFile
            #endif
        case .independent:
            throw FieldEncryptionError.invalidFile
        }
    }

    private static func accessControl(_ flags: SecAccessControlCreateFlags) throws -> SecAccessControl {
        guard let control = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
                                                            flags, nil) else {
            throw FieldEncryptionError.storage
        }
        return control
    }

    private static func enclaveKey(context: LAContext, create: Bool) throws -> SecureEnclave.P256.KeyAgreement.PrivateKey {
        guard SecureEnclave.isAvailable else { throw FieldEncryptionError.deviceUnavailable }
        if let blob = try read(enclaveAccount, context: context) {
            return try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: blob, authenticationContext: context)
        }
        guard create else { throw FieldEncryptionError.deviceUnavailable }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(compactRepresentable: false,
                    accessControl: accessControl([.privateKeyUsage, .userPresence]), authenticationContext: context)
        // The data representation is an opaque enclave-wrapped reference. Private operations
        // still require the access control attached to the enclave key itself.
        if try insert(key.dataRepresentation, account: enclaveAccount,
                      control: accessControl([])) { return key }
        return try enclaveKey(context: context, create: false)
    }

    #if targetEnvironment(simulator)
    private static func keychainKEK(context: LAContext, create: Bool) throws -> SymmetricKey {
        if var data = try read(fallbackAccount, context: context) {
            defer { data.fieldWipe() }
            guard data.count == 32 else { throw FieldEncryptionError.storage }
            return SymmetricKey(data: data)
        }
        guard create else { throw FieldEncryptionError.deviceUnavailable }
        var data = try FieldEncryptionKeys.random(32)
        defer { data.fieldWipe() }
        if try insert(data, account: fallbackAccount, control: accessControl([.userPresence])) {
            return SymmetricKey(data: data)
        }
        return try keychainKEK(context: context, create: false)
    }
    #endif

    private static func query(_ account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    private static func read(_ account: String, context: LAContext) throws -> Data? {
        var query = query(account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        query[kSecUseAuthenticationContext as String] = context
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw FieldEncryptionError.keychain(status) }
        return data
    }

    private static func insert(_ data: Data, account: String, control: SecAccessControl) throws -> Bool {
        var query = query(account)
        query[kSecAttrAccessControl as String] = control
        query[kSecValueData as String] = data
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem { return false }
        guard status == errSecSuccess else { throw FieldEncryptionError.keychain(status) }
        return true
    }

    #if FIELD_TEST_HOOKS
    static func itemAttributes() throws -> [[String: Any]] {
        var query = query()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let attributes = result as? [[String: Any]]
        else { throw FieldEncryptionError.keychain(status) }
        return attributes
    }

    static func expectedAttributes(simulatorFallback: Bool) throws -> (String, SecAccessControl) {
        if simulatorFallback { return (fallbackAccount, try accessControl([.userPresence])) }
        return (enclaveAccount, try accessControl([]))
    }
    #endif
}
