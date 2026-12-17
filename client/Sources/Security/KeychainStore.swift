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
/// TLS SHA-256 fingerprints in a `0700`/`0600` app-private credentials directory and constructs
/// in-memory `SecIdentity` objects (`kSecImportToMemoryOnly`) for `NWProtocolTLS`.
///
/// Avoiding the legacy file-based macOS `login.keychain-db` prevents recurring ACL password prompts
/// across ad-hoc signed app updates while keeping private keys protected with `0600` permissions.
public actor KeychainStore {
    public static let shared = KeychainStore()

    private let credentialsDir: URL
    private var cachedPrivateKey: P256.Signing.PrivateKey?
    private var cachedIdentities: [UUID: SendableSecIdentity] = [:]
    private var memoryPinnedFingerprints: [UUID: String] = [:]
    private var memorySignedCerts: [UUID: Data] = [:]

    public init(credentialsDir: URL? = nil) {
        if let custom = credentialsDir {
            self.credentialsDir = custom
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.credentialsDir = appSupport
                .appendingPathComponent("Maxgus MPRIS", isDirectory: true)
                .appendingPathComponent("credentials", isDirectory: true)
        }
    }

    // MARK: - Persistent P-256 Client Identity

    /// Loads or creates the persistent P-256 signing keypair stored with `0600` permissions.
    public func loadOrCreatePrivateKey() throws -> P256.Signing.PrivateKey {
        if let existing = cachedPrivateKey {
            return existing
        }

        let keyURL = credentialsDir.appendingPathComponent("client-p256.raw")
        if let raw = try? Data(contentsOf: keyURL), raw.count == 32,
           let loaded = try? P256.Signing.PrivateKey(rawRepresentation: raw)
        {
            cachedPrivateKey = loaded
            return loaded
        }

        let created = P256.Signing.PrivateKey()
        cachedPrivateKey = created
        try? writeRestrictedFile(created.rawRepresentation, to: keyURL)
        return created
    }

    /// Creates a DER-encoded PKCS#10 CSR signed with the client's P-256 private key.
    public func createClientCSR(commonName: String) throws -> Data {
        let privKey = try loadOrCreatePrivateKey()
        let uncompressedPubKey = Data([0x04]) + privKey.publicKey.rawRepresentation

        return try CSRBuilder.buildP256CSR(commonName: commonName, uncompressedPublicKey: uncompressedPubKey) { tbs in
            do {
                return try privKey.signature(for: tbs).derRepresentation
            } catch {
                throw KeychainError.signingFailed(error.localizedDescription)
            }
        }
    }

    // MARK: - Signed Client Certificate & In-Memory SecIdentity

    /// Persists the server-CA-signed X.509 client certificate DER for a paired server (`0600`).
    public func saveSignedClientCertificate(_ certDER: Data, for serverId: UUID) throws {
        memorySignedCerts[serverId] = certDER
        cachedIdentities.removeValue(forKey: serverId)
        let certURL = credentialsDir.appendingPathComponent("cert-\(serverId.uuidString).der")
        try? writeRestrictedFile(certDER, to: certURL)
    }

    /// Builds an in-memory `SendableSecIdentity` (`kSecImportToMemoryOnly`) for `NWProtocolTLS`
    /// mTLS authentication without touching `login.keychain-db`.
    public func loadSecIdentity(for serverId: UUID) -> SendableSecIdentity? {
        if let cached = cachedIdentities[serverId] {
            return cached
        }

        let certURL = credentialsDir.appendingPathComponent("cert-\(serverId.uuidString).der")
        guard let certDER = memorySignedCerts[serverId] ?? (try? Data(contentsOf: certURL)),
              !certDER.isEmpty,
              let privKey = try? loadOrCreatePrivateKey()
        else {
            return nil
        }
        memorySignedCerts[serverId] = certDER

        guard let secIdentity = Self.buildInMemorySecIdentity(privateKey: privKey, certDER: certDER),
              let nwIdentity = sec_identity_create(secIdentity)
        else {
            return nil
        }

        let wrapped = SendableSecIdentity(nwIdentity)
        cachedIdentities[serverId] = wrapped
        return wrapped
    }

    /// Builds an in-memory `SecIdentity` using `SecPKCS12Import` with `kSecImportToMemoryOnly: true`.
    public static func buildInMemorySecIdentity(
        privateKey: P256.Signing.PrivateKey,
        certDER: Data
    ) -> SecIdentity? {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maxgus-p12-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        do {
            try FileManager.default.createDirectory(
                at: tmpDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )

            let keyPEM = encodeSEC1PEM(privateKey: privateKey)
            let certPEM = encodePEM(label: "CERTIFICATE", der: certDER)

            let keyPath = tmpDir.appendingPathComponent("key.pem")
            let certPath = tmpDir.appendingPathComponent("cert.pem")
            let p12Path = tmpDir.appendingPathComponent("identity.p12")

            try Data(keyPEM.utf8).write(to: keyPath)
            try Data(certPEM.utf8).write(to: certPath)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyPath.path)

            let pass = UUID().uuidString
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            proc.arguments = [
                "pkcs12", "-export",
                "-inkey", keyPath.path,
                "-in", certPath.path,
                "-out", p12Path.path,
                "-passout", "pass:\(pass)",
            ]
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }

            let p12Data = try Data(contentsOf: p12Path)
            var opts: [String: Any] = [
                kSecImportExportPassphrase as String: pass,
            ]
            if #available(macOS 15.0, *) {
                opts[kSecImportToMemoryOnly as String] = true
            }
            var rawItems: CFArray?
            let status = SecPKCS12Import(p12Data as CFData, opts as CFDictionary, &rawItems)
            guard status == errSecSuccess,
                  let items = rawItems as? [[String: Any]],
                  let first = items.first,
                  let identityRef = first[kSecImportItemIdentity as String],
                  CFGetTypeID(identityRef as CFTypeRef) == SecIdentityGetTypeID()
            else {
                return nil
            }
            // swiftlint:disable:next force_cast
            return (identityRef as! SecIdentity)
        } catch {
            return nil
        }
    }

    // MARK: - Pinned Server TLS Fingerprints

    public func savePinnedFingerprint(_ fingerprint: String, for serverId: UUID) {
        let normalized = fingerprint.lowercased()
        memoryPinnedFingerprints[serverId] = normalized
        var stored = loadFingerprintsMap()
        stored[serverId.uuidString] = normalized
        saveFingerprintsMap(stored)
    }

    public func pinnedFingerprint(for serverId: UUID) -> String? {
        if let cached = memoryPinnedFingerprints[serverId] {
            return cached
        }
        let stored = loadFingerprintsMap()
        if let fp = stored[serverId.uuidString] {
            memoryPinnedFingerprints[serverId] = fp
            return fp
        }
        return nil
    }

    public func removeCredentials(for serverId: UUID) {
        memoryPinnedFingerprints.removeValue(forKey: serverId)
        memorySignedCerts.removeValue(forKey: serverId)
        cachedIdentities.removeValue(forKey: serverId)

        let certURL = credentialsDir.appendingPathComponent("cert-\(serverId.uuidString).der")
        try? FileManager.default.removeItem(at: certURL)

        var stored = loadFingerprintsMap()
        stored.removeValue(forKey: serverId.uuidString)
        saveFingerprintsMap(stored)
    }

    // MARK: - SAS Verification & Hashing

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

    // MARK: - File Storage & PEM Helpers

    private func writeRestrictedFile(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: credentialsDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func loadFingerprintsMap() -> [String: String] {
        let url = credentialsDir.appendingPathComponent("fingerprints.json")
        guard let data = try? Data(contentsOf: url),
              let map = try? JSONDecoder().decode([String: String].self, from: data)
        else {
            return [:]
        }
        return map
    }

    private func saveFingerprintsMap(_ map: [String: String]) {
        let url = credentialsDir.appendingPathComponent("fingerprints.json")
        if let data = try? JSONEncoder().encode(map) {
            try? writeRestrictedFile(data, to: url)
        }
    }

    /// Encodes a CryptoKit P-256 private key as RFC 5915 SEC1 `EC PRIVATE KEY` PEM (accepted by LibreSSL/OpenSSL).
    private static func encodeSEC1PEM(privateKey: P256.Signing.PrivateKey) -> String {
        let rawPriv = privateKey.rawRepresentation
        let pubUncompressed = Data([0x04]) + privateKey.publicKey.rawRepresentation
        var body = Data([0x02, 0x01, 0x01, 0x04, 0x20])
        body.append(rawPriv)
        body.append(contentsOf: [
            0xA0, 0x0A, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, // [0] OID prime256v1
            0xA1, 0x44, 0x03, 0x42, 0x00, // [1] BIT STRING (65-byte uncompressed pubkey)
        ])
        body.append(pubUncompressed)
        var der = Data([0x30, UInt8(body.count)])
        der.append(body)
        return encodePEM(label: "EC PRIVATE KEY", der: der)
    }

    private static func encodePEM(label: String, der: Data) -> String {
        let b64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(b64)\n-----END \(label)-----\n"
    }
}
