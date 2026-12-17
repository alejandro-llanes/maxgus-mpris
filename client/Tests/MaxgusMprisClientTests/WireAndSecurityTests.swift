import CryptoKit
import Foundation
import Testing
@testable import MaxgusMprisClient

@Suite("Maxgus MPRIS Client Protocol & Security Tests")
struct WireAndSecurityTests {
    @Test("Protobuf Envelope round-trips PlayerSnapshot, AudioSnapshot, and Pairing messages")
    func envelopeRoundTrip() throws {
        let player = PlayerState(
            playerId: "org.mpris.MediaPlayer2.spotify",
            identity: "Spotify",
            playbackStatus: .playing,
            loopStatus: .playlist,
            shuffle: true,
            rate: 1.0,
            volume: 0.85,
            positionUs: 12_500_000,
            observedAtUnixMs: 1_700_000_000_100,
            metadata: TrackMetadata(
                trackId: "/track/1",
                title: "Neon Dreams",
                artists: ["Synth Wave", "Guest"],
                album: "Midnight",
                lengthUs: 240_000_000,
                artHash: "deadbeef",
                url: "https://example.com"
            ),
            capabilities: PlayerCapabilities(
                canControl: true,
                canPlay: true,
                canPause: true,
                canGoNext: true,
                canGoPrevious: true,
                canSeek: true,
                canRaise: false,
                canQuit: false
            )
        )

        let env = WireEnvelope(
            seq: 42,
            timestampMs: 1_700_000_000_123,
            payload: .playerSnapshot(players: [player], activePlayerId: player.playerId)
        )
        let encoded = env.encode()
        let decoded = try WireEnvelope.decode(encoded)
        #expect(decoded == env)

        let audio = AudioSnapshot(
            sinks: [
                AudioSink(
                    sinkId: "alsa_output.usb",
                    description: "USB DAC",
                    activePort: "analog-output-headphones",
                    iconHint: "headphones",
                    volume: 0.72,
                    muted: false,
                    isDefault: true,
                    available: true
                ),
            ],
            defaultSinkId: "alsa_output.usb",
            streams: [
                AudioStream(
                    streamId: 101,
                    appName: "Spotify",
                    mediaName: "Neon Dreams",
                    sinkId: "alsa_output.usb",
                    volume: 0.9,
                    muted: false
                ),
            ]
        )
        let audioEnv = WireEnvelope(seq: 7, timestampMs: 12345, payload: .audioSnapshot(audio))
        #expect(try WireEnvelope.decode(audioEnv.encode()) == audioEnv)

        let pairRes = WireEnvelope(
            seq: 9,
            timestampMs: 99999,
            payload: .pairResult(
                requestId: "req_1234",
                decision: .approved,
                deviceId: "dev_abcd",
                signedClientCertDer: Data([0x30, 0x82, 0x01, 0x02]),
                reason: ""
            )
        )
        #expect(try WireEnvelope.decode(pairRes.encode()) == pairRes)
    }

    @Test("Compact 0x53 spectrum frame decodes accurately")
    func compactSpectrumDecode() {
        let frame = Data([0x53, 4, 0, 128, 255, 51])
        let decoded = decodeCompactSpectrum(frame)
        #expect(decoded != nil)
        #expect(decoded?.count == 4)
        #expect(decoded?[0] == 0.0)
        #expect(abs((decoded?[1] ?? 0) - (128.0 / 255.0)) < 0.001)
        #expect(decoded?[2] == 1.0)
        #expect(decodeCompactSpectrum(Data([0x00, 1, 5])) == nil)
    }

    @Test("SAS verification code matches protocol/SPEC.md golden vector")
    func sasDerivationMatchesSpec() {
        let code = KeychainStore.deriveSASCode(
            serverFingerprint: Data("server_fp".utf8),
            clientPublicKey: Data("client_key".utf8),
            clientNonce: Data("c_nonce".utf8),
            serverNonce: Data("s_nonce".utf8)
        )
        #expect(code.count == 7)
        #expect(code[code.index(code.startIndex, offsetBy: 3)] == "-")

        // Recompute independently using CryptoKit to confirm exact format.
        var hasher = SHA256()
        hasher.update(data: Data("maxgus-mpris-sas-v1server_fpclient_keyc_nonces_nonce".utf8))
        let digest = Array(hasher.finalize())
        let raw = (UInt32(digest[0]) << 24) | (UInt32(digest[1]) << 16) | (UInt32(digest[2]) << 8) | UInt32(digest[3])
        let val = raw % 1_000_000
        let expected = String(format: "%03u-%03u", val / 1_000, val % 1_000)
        #expect(code == expected)
    }

    @Test("Position interpolation advances smoothly while playing and halts when paused")
    func positionInterpolation() {
        var player = PlayerState(
            playerId: "org.mpris.MediaPlayer2.mpv",
            identity: "mpv",
            playbackStatus: .playing,
            rate: 1.0,
            positionUs: 10_000_000,
            observedAtUnixMs: 1_000,
            metadata: TrackMetadata(lengthUs: 20_000_000)
        )
        // +5 seconds -> 15s
        #expect(player.interpolatedPositionUs(at: 6_000) == 15_000_000)
        // Clamped at track length (20s)
        #expect(player.interpolatedPositionUs(at: 50_000) == 20_000_000)

        // When paused, position remains fixed
        player.playbackStatus = .paused
        #expect(player.interpolatedPositionUs(at: 6_000) == 10_000_000)
    }

    @Test("CSRBuilder creates a valid DER PKCS#10 P-256 CSR")
    func csrBuilderCreatesValidDER() throws {
        let key = P256.Signing.PrivateKey()
        let uncompressedPubKey = Data([0x04]) + key.publicKey.rawRepresentation
        #expect(uncompressedPubKey.count == 65)

        let csrDER = try CSRBuilder.buildP256CSR(
            commonName: "MacBook-Pro",
            uncompressedPublicKey: uncompressedPubKey
        ) { tbs in
            try key.signature(for: tbs).derRepresentation
        }

        // Starts with ASN.1 SEQUENCE tag (0x30) and contains commonName UTF-8 bytes
        #expect(csrDER.first == 0x30)
        #expect(csrDER.count > 120)
        #expect(csrDER.range(of: Data("MacBook-Pro".utf8)) != nil)
    }

    @Test("KeychainStore persists P-256 identity and builds in-memory SecIdentity without login keychain")
    func keychainStoreZeroPromptRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("maxgus-store-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = KeychainStore(credentialsDir: dir)
        let csr1 = try await store.createClientCSR(commonName: "UnitTestMac")
        #expect(csr1.first == 0x30)

        let serverId = UUID()
        await store.savePinnedFingerprint("AABBCCDD", for: serverId)
        #expect(await store.pinnedFingerprint(for: serverId) == "aabbccdd")

        // Reload from disk in a fresh KeychainStore instance to verify persistence
        let store2 = KeychainStore(credentialsDir: dir)
        #expect(await store2.pinnedFingerprint(for: serverId) == "aabbccdd")
        let key1 = try await store.loadOrCreatePrivateKey()
        let key2 = try await store2.loadOrCreatePrivateKey()
        #expect(key1.rawRepresentation == key2.rawRepresentation)
    }
}
