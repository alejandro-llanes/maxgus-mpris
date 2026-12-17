import Foundation

/// Builds a RFC 2986 PKCS#10 DER-encoded Certificate Signing Request (CSR) for a P-256 ECDSA key.
/// The resulting CSR is verified and signed by `maxgus-mprisd`'s CA (`rcgen`) upon pairing approval.
public enum CSRBuilder {
    // OID 2.5.4.3 (commonName)
    private static let oidCommonName: [UInt8] = [0x06, 0x03, 0x55, 0x04, 0x03]
    // OID 1.2.840.10045.2.1 (id-ecPublicKey)
    private static let oidEcPublicKey: [UInt8] = [0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]
    // OID 1.2.840.10045.3.1.7 (prime256v1 / secp256r1)
    private static let oidPrime256v1: [UInt8] = [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]
    // OID 1.2.840.10045.4.3.2 (ecdsa-with-SHA256)
    private static let oidEcdsaWithSHA256: [UInt8] = [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]

    /// Build a PKCS#10 CSR DER given the 65-byte uncompressed X9.62 P-256 public key (`0x04 || X || Y`)
    /// and a signing closure returning an ASN.1 DER ECDSA-SHA256 signature over `certificationRequestInfo`.
    public static func buildP256CSR(
        commonName: String,
        uncompressedPublicKey: Data,
        signSHA256: (Data) throws -> Data
    ) throws -> Data {
        // version INTEGER 0
        let version = derTLV(tag: 0x02, content: Data([0x00]))

        // subject Name ::= SEQUENCE { SET { SEQUENCE { OID(CN), UTF8String(cn) } } }
        let cnValue = derTLV(tag: 0x0C, content: Data(commonName.utf8))
        let atv = derSequence([Data(oidCommonName), cnValue])
        let rdn = derTLV(tag: 0x31, content: atv)
        let subject = derSequence([rdn])

        // subjectPKInfo ::= SEQUENCE { SEQUENCE { id-ecPublicKey, prime256v1 }, BIT STRING(0x00 || pubkey) }
        let algId = derSequence([Data(oidEcPublicKey), Data(oidPrime256v1)])
        let pubKeyBits = derBitString(uncompressedPublicKey)
        let subjectPKInfo = derSequence([algId, pubKeyBits])

        // attributes [0] IMPLICIT Attributes (empty)
        let attributes = derTLV(tag: 0xA0, content: Data())

        let certificationRequestInfo = derSequence([version, subject, subjectPKInfo, attributes])

        let signatureDER = try signSHA256(certificationRequestInfo)
        let sigAlg = derSequence([Data(oidEcdsaWithSHA256)])
        let sigBits = derBitString(signatureDER)

        return derSequence([certificationRequestInfo, sigAlg, sigBits])
    }

    private static func derSequence(_ elements: [Data]) -> Data {
        var body = Data()
        for el in elements {
            body.append(el)
        }
        return derTLV(tag: 0x30, content: body)
    }

    private static func derBitString(_ payload: Data) -> Data {
        var body = Data([0x00]) // 0 unused bits
        body.append(payload)
        return derTLV(tag: 0x03, content: body)
    }

    private static func derTLV(tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        let len = content.count
        if len < 0x80 {
            out.append(UInt8(len))
        } else if len <= 0xFF {
            out.append(0x81)
            out.append(UInt8(len))
        } else if len <= 0xFFFF {
            out.append(0x82)
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        } else {
            out.append(0x83)
            out.append(UInt8((len >> 16) & 0xFF))
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        }
        out.append(content)
        return out
    }
}
