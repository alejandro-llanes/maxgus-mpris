import CryptoKit
import Foundation
import Network
import Security

/// Thread-safe box used inside `sec_protocol_options_set_verify_block` C callbacks.
private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    func set(_ value: Value) {
        lock.lock()
        storage = value
        lock.unlock()
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

public enum ServerConnectionEvent: Sendable {
    case statusChanged(UUID, ConnectionStatus, String?)
    case serverHello(UUID, ServerHelloInfo)
    case playerSnapshot(UUID, [PlayerState], String)
    case playerUpdated(UUID, PlayerState)
    case playerRemoved(UUID, String)
    case audioSnapshot(UUID, AudioSnapshot)
    case artReceived(UUID, String, Data)
    case spectrumReceived(UUID, [Double])
    case serverError(UUID, String, String)
}

/// Isolated connection actor responsible for one remote `maxgus-mprisd` server.
/// Handles TLS 1.3 + mTLS WebSocket transport, TOFU pairing with SAS verification,
/// Protobuf control/event frames, compact binary spectrum frames, and auto-reconnect.
public actor ServerConnectionActor {
    public private(set) var config: ServerConfig
    private let eventHandler: @Sendable (ServerConnectionEvent) async -> Void

    private var connection: NWConnection?
    private var status: ConnectionStatus = .disconnected
    private var nextSeq: UInt64 = 1
    private var shouldReconnect = false
    private var reconnectAttempt = 0
    private var reconnectTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var spectrumWanted = false
    private var spectrumBandCount: UInt32 = 24
    private var spectrumFps: UInt32 = 30

    private let networkQueue = DispatchQueue(label: "com.maxgus.mpris.connection", qos: .userInitiated)

    public init(
        config: ServerConfig,
        eventHandler: @escaping @Sendable (ServerConnectionEvent) async -> Void
    ) {
        self.config = config
        self.eventHandler = eventHandler
    }

    public func updateConfig(_ updated: ServerConfig) {
        self.config = updated
    }

    public func currentStatus() -> ConnectionStatus {
        status
    }

    // MARK: - Authenticated mTLS Session (/v1/ws)

    public func connect() async {
        shouldReconnect = true
        reconnectTask?.cancel()
        reconnectTask = nil
        await openSessionConnection()
    }

    public func reconnectNow() async {
        guard shouldReconnect else { return }
        reconnectAttempt = 0
        reconnectTask?.cancel()
        teardownConnectionOnly()
        await openSessionConnection()
    }

    public func disconnect() async {
        shouldReconnect = false
        reconnectTask?.cancel()
        reconnectTask = nil
        teardownConnectionOnly()
        await setStatus(.disconnected, reason: nil)
    }

    private func teardownConnectionOnly() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }

    private func openSessionConnection() async {
        guard config.isPaired else {
            await setStatus(.disconnected, reason: "Server not yet paired")
            return
        }

        let pinnedFP = await KeychainStore.shared.pinnedFingerprint(for: config.id)
            ?? config.pinnedFingerprint?.lowercased()
        guard let expectedFingerprint = pinnedFP, !expectedFingerprint.isEmpty else {
            await setStatus(.failed, reason: "Missing pinned server fingerprint")
            return
        }

        let secIdentity = await KeychainStore.shared.loadSecIdentity(for: config.id)

        guard let url = buildWebSocketURL(path: "/v1/ws") else {
            await setStatus(.failed, reason: "Invalid server host or port")
            return
        }

        teardownConnectionOnly()
        await setStatus(.connecting, reason: nil)

        let tlsOptions = NWProtocolTLS.Options()
        let secOpts = tlsOptions.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv13)
        if let secIdentity {
            sec_protocol_options_set_local_identity(secOpts, secIdentity.value)
        }

        sec_protocol_options_set_verify_block(secOpts, { _, secTrust, verifyComplete in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            guard let leafDER = Self.extractLeafCertDER(from: trust) else {
                verifyComplete(false)
                return
            }
            let actualFP = KeychainStore.hexString(KeychainStore.sha256Data(leafDER))
            verifyComplete(actualFP == expectedFingerprint)
        }, networkQueue)

        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.maximumMessageSize = 8 * 1024 * 1024

        let params = NWParameters(tls: tlsOptions)
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let conn = NWConnection(to: .url(url), using: params)
        connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            Task { [weak self] in
                await self?.handleConnectionState(state)
            }
        }
        conn.start(queue: networkQueue)
    }

    private func handleConnectionState(_ state: NWConnection.State) async {
        switch state {
        case .ready:
            reconnectAttempt = 0
            await setStatus(.connected, reason: nil)
            startHeartbeat()
            receiveNextMessage()
            if spectrumWanted {
                await sendEnvelope(.spectrumSubscription(
                    enabled: true,
                    bandCount: spectrumBandCount,
                    targetFps: spectrumFps
                ))
            }
        case let .failed(error):
            teardownConnectionOnly()
            await setStatus(.failed, reason: error.localizedDescription)
            scheduleReconnect()
        case let .waiting(error):
            await setStatus(.connecting, reason: error.localizedDescription)
        case .cancelled:
            if !shouldReconnect {
                await setStatus(.disconnected, reason: nil)
            }
        default:
            break
        }
    }

    private func scheduleReconnect() {
        guard shouldReconnect else { return }
        reconnectTask?.cancel()
        let delaySecs = min(pow(2.0, Double(reconnectAttempt)), 30.0)
        reconnectAttempt += 1
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delaySecs))
            guard !Task.isCancelled else { return }
            await self?.openSessionConnection()
        }
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                guard !Task.isCancelled else { break }
                await self?.sendEnvelope(.ping)
            }
        }
    }

    private func receiveNextMessage() {
        guard let conn = connection else { return }
        conn.receiveMessage { [weak self] content, context, _, error in
            Task { [weak self] in
                guard let self else { return }
                if let error {
                    await self.handleReceiveError(error)
                    return
                }
                if let data = content, !data.isEmpty {
                    await self.handleIncomingFrame(data, context: context)
                }
                await self.receiveNextMessage()
            }
        }
    }

    private func handleReceiveError(_ error: NWError) async {
        teardownConnectionOnly()
        await setStatus(.failed, reason: error.localizedDescription)
        scheduleReconnect()
    }

    private func handleIncomingFrame(_ data: Data, context: NWConnection.ContentContext?) async {
        // Check for compact raw spectrum frame (`0x53` magic header) first.
        if let bands = decodeCompactSpectrum(data) {
            await eventHandler(.spectrumReceived(config.id, bands))
            return
        }

        // Ignore close frames cleanly.
        if let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
           metadata.opcode == .close
        {
            teardownConnectionOnly()
            await setStatus(.disconnected, reason: "Server closed connection")
            scheduleReconnect()
            return
        }

        do {
            let envelope = try WireEnvelope.decode(data)
            switch envelope.payload {
            case .ping:
                await sendEnvelope(.pong)
            case .pong:
                break
            case let .serverHello(hello):
                await eventHandler(.serverHello(config.id, hello))
            case let .playerSnapshot(players, activeId):
                await eventHandler(.playerSnapshot(config.id, players, activeId))
            case let .playerUpdated(player):
                await eventHandler(.playerUpdated(config.id, player))
            case let .playerRemoved(playerId):
                await eventHandler(.playerRemoved(config.id, playerId))
            case let .audioSnapshot(snap), let .audioUpdated(snap):
                await eventHandler(.audioSnapshot(config.id, snap))
            case let .artResponse(artHash, _, imageData):
                await eventHandler(.artReceived(config.id, artHash, imageData))
            case let .spectrumFrame(bytes):
                let normalized = bytes.map { Double($0) / 255.0 }
                await eventHandler(.spectrumReceived(config.id, normalized))
            case let .error(code, message, _):
                await eventHandler(.serverError(config.id, code, message))
            default:
                break
            }
        } catch {
            await eventHandler(.serverError(config.id, "DECODE_ERROR", "\(error)"))
        }
    }

    // MARK: - Commands

    public func sendPlayerCommand(playerId: String, action: WirePlayerCommandAction) async {
        await sendEnvelope(.playerCommand(playerId: playerId, action: action))
    }

    public func sendAudioCommand(_ action: WireAudioCommandAction) async {
        await sendEnvelope(.audioCommand(action))
    }

    public func requestArtwork(artHash: String, maxDimension: UInt32 = 512) async {
        guard !artHash.isEmpty else { return }
        await sendEnvelope(.artRequest(artHash: artHash, maxDimension: maxDimension))
    }

    public func setSpectrumSubscription(enabled: Bool, bandCount: UInt32 = 24, targetFps: UInt32 = 30) async {
        spectrumWanted = enabled
        spectrumBandCount = bandCount
        spectrumFps = targetFps
        guard status == .connected else { return }
        await sendEnvelope(.spectrumSubscription(enabled: enabled, bandCount: bandCount, targetFps: targetFps))
    }

    private func sendEnvelope(_ payload: WirePayload) async {
        guard let conn = connection else { return }
        let seq = nextSeq
        nextSeq += 1
        let data = WireEnvelope(seq: seq, payload: payload).encode()
        let wsMeta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "wire-envelope", metadata: [wsMeta])
        conn.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    // MARK: - Pairing Flow (/v1/pair)

    /// Initiates a TOFU TLS 1.3 pairing session on `/v1/pair`, reporting SAS verification code
    /// progress and storing the signed client certificate & pinned server fingerprint on approval.
    public func runPairing(
        deviceName: String,
        onProgress: @escaping @Sendable (PairingProgress) async -> Void
    ) async -> Result<(deviceId: String, pinnedFingerprint: String), Error> {
        await onProgress(.connecting)
        await setStatus(.pairing, reason: nil)

        guard let url = buildWebSocketURL(path: "/v1/pair") else {
            let err = NSError(domain: "MaxgusMpris", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid host/port"])
            await onProgress(.failed(err.localizedDescription))
            return .failure(err)
        }

        let csrDER: Data
        do {
            csrDER = try await KeychainStore.shared.createClientCSR(commonName: deviceName)
        } catch {
            await onProgress(.failed("Keychain CSR generation failed: \(error)"))
            return .failure(error)
        }

        var clientNonceBytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, clientNonceBytes.count, &clientNonceBytes)
        let clientNonce = Data(clientNonceBytes)

        let capturedServerFP = LockedBox<Data?>(nil)

        let tlsOptions = NWProtocolTLS.Options()
        let secOpts = tlsOptions.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(secOpts, .TLSv13)
        sec_protocol_options_set_verify_block(secOpts, { _, secTrust, verifyComplete in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            guard let leafDER = Self.extractLeafCertDER(from: trust) else {
                verifyComplete(false)
                return
            }
            capturedServerFP.set(KeychainStore.sha256Data(leafDER))
            verifyComplete(true) // TOFU: verified out-of-band via 6-digit SAS code
        }, networkQueue)

        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        let params = NWParameters(tls: tlsOptions)
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let pairConn = NWConnection(to: .url(url), using: params)
        defer { pairConn.cancel() }

        do {
            try await waitUntilReady(pairConn)
        } catch {
            await onProgress(.failed("Could not connect to server: \(error.localizedDescription)"))
            await setStatus(.disconnected, reason: nil)
            return .failure(error)
        }

        guard let serverFPBytes = capturedServerFP.get() else {
            let err = NSError(domain: "MaxgusMpris", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing server TLS certificate"])
            await onProgress(.failed(err.localizedDescription))
            await setStatus(.disconnected, reason: nil)
            return .failure(err)
        }

        let serverFPHex = KeychainStore.hexString(serverFPBytes)
        let serverFPColon = KeychainStore.colonFingerprint(serverFPBytes)

        let reqEnvelope = WireEnvelope(
            seq: 1,
            payload: .pairRequest(
                deviceName: deviceName,
                platform: "macos",
                clientPublicKeyDer: csrDER,
                clientNonce: clientNonce
            )
        )
        let wsMeta = NWProtocolWebSocket.Metadata(opcode: .binary)
        let sendCtx = NWConnection.ContentContext(identifier: "pair-request", metadata: [wsMeta])
        pairConn.send(content: reqEnvelope.encode(), contentContext: sendCtx, isComplete: true, completion: .idempotent)

        do {
            // 1. Expect PairPending
            let pendingData = try await receiveSingleMessage(pairConn)
            let pendingEnv = try WireEnvelope.decode(pendingData)
            guard case let .pairPending(requestId, serverNonce, expiresAtUnix) = pendingEnv.payload else {
                if case let .error(_, message, _) = pendingEnv.payload {
                    throw NSError(domain: "MaxgusMpris", code: 3, userInfo: [NSLocalizedDescriptionKey: message])
                }
                throw NSError(domain: "MaxgusMpris", code: 4, userInfo: [NSLocalizedDescriptionKey: "Unexpected response during pairing"])
            }

            let sasCode = KeychainStore.deriveSASCode(
                serverFingerprint: serverFPBytes,
                clientPublicKey: csrDER,
                clientNonce: clientNonce,
                serverNonce: serverNonce
            )
            await onProgress(.awaitingApproval(
                requestId: requestId,
                sasCode: sasCode,
                serverFingerprint: serverFPColon,
                expiresAt: Date(timeIntervalSince1970: TimeInterval(expiresAtUnix))
            ))

            // 2. Wait for PairResult (approved / rejected / expired)
            let resultData = try await receiveSingleMessage(pairConn)
            let resultEnv = try WireEnvelope.decode(resultData)
            guard case let .pairResult(_, decision, deviceId, signedCertDer, reason) = resultEnv.payload else {
                throw NSError(domain: "MaxgusMpris", code: 5, userInfo: [NSLocalizedDescriptionKey: "Unexpected pairing result"])
            }

            switch decision {
            case .approved:
                try await KeychainStore.shared.saveSignedClientCertificate(signedCertDer, for: config.id)
                await KeychainStore.shared.savePinnedFingerprint(serverFPHex, for: config.id)
                config.pinnedFingerprint = serverFPHex
                config.deviceId = deviceId
                await onProgress(.approved(deviceId: deviceId, pinnedFingerprint: serverFPHex))
                await setStatus(.disconnected, reason: nil)
                return .success((deviceId: deviceId, pinnedFingerprint: serverFPHex))
            case .rejected:
                let msg = reason.isEmpty ? "Pairing rejected on server" : reason
                let err = NSError(domain: "MaxgusMpris", code: 6, userInfo: [NSLocalizedDescriptionKey: msg])
                await onProgress(.failed(msg))
                await setStatus(.disconnected, reason: nil)
                return .failure(err)
            case .expired, .unspecified:
                let err = NSError(domain: "MaxgusMpris", code: 7, userInfo: [NSLocalizedDescriptionKey: "Pairing request expired"])
                await onProgress(.failed(err.localizedDescription))
                await setStatus(.disconnected, reason: nil)
                return .failure(err)
            }
        } catch {
            await onProgress(.failed(error.localizedDescription))
            await setStatus(.disconnected, reason: nil)
            return .failure(error)
        }
    }

    // MARK: - Helpers

    private func setStatus(_ newStatus: ConnectionStatus, reason: String?) async {
        status = newStatus
        await eventHandler(.statusChanged(config.id, newStatus, reason))
    }

    private func buildWebSocketURL(path: String) -> URL? {
        let hostFormatted = config.host.contains(":") && !config.host.hasPrefix("[")
            ? "[\(config.host)]"
            : config.host
        return URL(string: "wss://\(hostFormatted):\(config.port)\(path)")
    }

    private func waitUntilReady(_ conn: NWConnection) async throws {
        let resumed = LockedBox(false)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !resumed.get() {
                        resumed.set(true)
                        conn.stateUpdateHandler = nil
                        cont.resume()
                    }
                case let .failed(err):
                    if !resumed.get() {
                        resumed.set(true)
                        conn.stateUpdateHandler = nil
                        cont.resume(throwing: err)
                    }
                case .cancelled:
                    if !resumed.get() {
                        resumed.set(true)
                        conn.stateUpdateHandler = nil
                        cont.resume(throwing: CancellationError())
                    }
                default:
                    break
                }
            }
            conn.start(queue: networkQueue)
        }
    }

    private func receiveSingleMessage(_ conn: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            conn.receiveMessage { content, _, _, error in
                if let error {
                    cont.resume(throwing: error)
                } else if let data = content {
                    cont.resume(returning: data)
                } else {
                    cont.resume(throwing: WireError.truncated)
                }
            }
        }
    }

    private static func extractLeafCertDER(from trust: SecTrust) -> Data? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first
        else {
            return nil
        }
        return SecCertificateCopyData(leaf) as Data
    }
}
