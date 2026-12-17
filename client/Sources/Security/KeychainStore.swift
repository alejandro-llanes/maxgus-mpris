import CryptoKit
import Foundation
import Security

public struct SendableSecIdentity: @unchecked Sendable {
    public let value: sec_identity_t
    public init(_ value: sec_identity_t) {
        self.value = value
    }
}

public enum KeychainError: Error, Sendable {
    case keyGenerationFailed(String)
    case signingFailed(String)
    case certificateImportFailed(String)
    case identityNotFound
}

/// Manages the client's P-256 mTLS identity, server-signed client certificates, and pinned server
/// TLS SHA-256 fingerprints in the macOS Keychain (with graceful in-memory fallback for tests).
public actor KeychainStore {
    public static let shared = KeychainStore()

    private let keyTag = Data("com.maxgus.mpris.client.p256.v1".utf8)
    private let serviceName = "com.maxgus.mpris.client"

    private var cachedSecKey: SecKey?
    private var fallbackCryptoKitKey: P256.Signing.PrivateKey?
    private var memoryPinnedFingerprints: [UUID: String] = [:]
    private var memorySignedCerts: [UUID: Data] = [:]

    /// Loads or creates the persistent P-256 signing keypair in macOS Keychain.
    public func loadOrCreatePrivateKey() throws -> SecKey {
        if let existing = cachedSecKey {
            return existing
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keyTag,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecReturnRef as String: true,
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let ref = item {
            // swiftlint:disable:next force_cast
            let key = ref as! SecKey
            cachedSecKey = key
            return key
        }

        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: keyTag,
                kSecAttrLabel as String: "Maxgus MPRIS Client Identity",
            ] as [String: Any],
        ]

        var error: Unmanaged<CFError>?
        if let created = SecKeyCreateRandomKey(attributes as CFDictionary, &error) {
            cachedSecKey = created
            return created
        }

        // Fallback to non-permanent SecKey if Keychain access is unavailable (e.g. headless CI/sandbox).
        let ephemeralAttrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
        ]
        var ephemeralErr: Unmanaged<CFError>?
        if let ephemeral = SecKeyCreateRandomKey(ephemeralAttrs as CFDictionary, &ephemeralErr) {
            cachedSecKey = ephemeral
            return ephemeral
        }

        let desc = error?.takeRetainedValue().localizedDescription ?? "unknown error"
        throw KeychainError.keyGenerationFailed(desc)
    }

    /// Creates a DER-encoded PKCS#10 CSR signed with the client's P-256 Keychain private key.
    public func createClientCSR(commonName: String) throws -> Data {
        let privKey = try loadOrCreatePrivateKey()
        guard let pubKey = SecKeyCopyPublicKey(privKey) else {
            throw KeychainError.keyGenerationFailed("failed to extract public key")
        }
        var pubErr: Unmanaged<CFError>?
        guard let pubData = SecKeyCopyExternalRepresentation(pubKey, &pubErr) as Data? else {
            throw KeychainError.keyGenerationFailed("failed to export uncompressed public key")
        }

        return try CSRBuilder.buildP256CSR(commonName: commonName, uncompressedPublicKey: pubData) { tbs in
            var signErr: Unmanaged<CFError>?
            guard let sig = SecKeyCreateSignature(
                privKey,
                .ecdsaSignatureMessageX962SHA256,
                tbs as CFData,
                &signErr
            ) as Data? else {
                let msg = signErr?.takeRetainedValue().localizedDescription ?? "unknown signing error"
                throw KeychainError.signingFailed(msg)
            }
            return sig
        }
    }

    /// Persists the server-CA-signed X.509 client certificate DER for a paired server.
    public func saveSignedClientCertificate(_ certDER: Data, for serverId: UUID) throws {
        memorySignedCerts[serverId] = certDER

        // Add certificate to Keychain so `SecIdentityCreateWithCertificate` pairs it with our SecKey.
        if let secCert = SecCertificateCreateWithData(nil, certDER as CFData) {
            let addQuery: [String: Any] = [
                kSecClass as String: kSecClassCertificate,
                kSecValueRef as String: secCert,
                kSecAttrLabel as String: "Maxgus MPRIS Cert (\(serverId.uuidString))",
            ]
            let status = SecItemAdd(addQuery as CFDictionary, nil)
            if status != errSecSuccess && status != errSecDuplicateItem {
                // Keep going with generic-password + memory fallback.
            }
        }

        saveGenericPassword(certDER, account: "client-cert-\(serverId.uuidString)")
    }

    /// Builds a `SendableSecIdentity` for `NWProtocolTLS` mTLS authentication against `serverId`.
    public func loadSecIdentity(for serverId: UUID) -> SendableSecIdentity? {
        guard let certDER = memorySignedCerts[serverId]
            ?? loadGenericPassword(account: "client-cert-\(serverId.uuidString)"),
            let secCert = SecCertificateCreateWithData(nil, certDER as CFData)
        else {
            return nil
        }

        var identity: SecIdentity?
        let status = SecIdentityCreateWithCertificate(nil, secCert, &identity)
        if status == errSecSuccess, let id = identity, let secId = sec_identity_create(id) {
            return SendableSecIdentity(secId)
        }
        return nil
    }

    public func savePinnedFingerprint(_ fingerprint: String, for serverId: UUID) {
        let normalized = fingerprint.lowercased()
        memoryPinnedFingerprints[serverId] = normalized
        saveGenericPassword(Data(normalized.utf8), account: "server-fp-\(serverId.uuidString)")
    }

    public func pinnedFingerprint(for serverId: UUID) -> String? {
        if let cached = memoryPinnedFingerprints[serverId] {
            return cached
        }
        if let data = loadGenericPassword(account: "server-fp-\(serverId.uuidString)"),
           let str = String(data: data, encoding: .utf8)
        {
            memoryPinnedFingerprints[serverId] = str
            return str
        }
        return nil
    }

    public func removeCredentials(for serverId: UUID) {
        memoryPinnedFingerprints.removeValue(forKey: serverId)
        memorySignedCerts.removeValue(forKey: serverId)
        deleteGenericPassword(account: "server-fp-\(serverId.uuidString)")
        deleteGenericPassword(account: "client-cert-\(serverId.uuidString)")
    }

    /// Derives the 6-digit SAS verification code (`XXX-XXX`) matching `protocol/SPEC.md` and Rust.
    public static func deriveSASCode(
        serverFingerprint: Data,
        clientPublicKey: Data,
        clientNonce: Data,
        serverNonce: Data
    ) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("maxgus-mpris-sas-v1".utf8))
        hasher.update(data: serverFingerprint)
        hasher.update(data: clientPublicKey)
        hasher.update(data: clientNonce)
        hasher.update(data: serverNonce)
        let digest = Array(hasher.finalize())

        let raw =
            (UInt32(digest[0]) << 24)
            | (UInt32(digest[1]) << 16)
            | (UInt32(digest[2]) << 8)
            | UInt32(digest[3])
        let value = raw % 1_000_000
        return String(format: "%03u-%03u", value / 1_000, value % 1_000)
    }

    public static func sha256Data(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    public static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    public static func colonFingerprint(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    // MARK: - Keychain Generic Password Helpers

    private func saveGenericPassword(_ data: Data, account: String) {
        deleteGenericPassword(account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    private func loadGenericPassword(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    private func deleteGenericPassword(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
