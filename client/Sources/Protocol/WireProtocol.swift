import Foundation

/// Compact binary spectrum frame magic byte (`'S'` = `0x53`), per `protocol/SPEC.md`.
public let compactSpectrumMagic: UInt8 = 0x53

public enum WireError: Error, Sendable, Equatable {
    case truncated
    case invalidVarint
    case invalidWireType(UInt64)
    case invalidUTF8
    case unsupportedPayload
}

// ============================================================================
// Low-level Protobuf v3 Binary Reader / Writer
// ============================================================================

public struct ProtobufWriter: Sendable {
    public private(set) var data = Data()

    public init() {}

    public mutating func writeVarint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        data.append(UInt8(v))
    }

    public mutating func writeTag(fieldNumber: Int, wireType: UInt64) {
        writeVarint((UInt64(fieldNumber) << 3) | wireType)
    }

    public mutating func writeUInt64(field: Int, _ value: UInt64, omitDefault: Bool = true) {
        if omitDefault && value == 0 { return }
        writeTag(fieldNumber: field, wireType: 0)
        writeVarint(value)
    }

    public mutating func writeUInt32(field: Int, _ value: UInt32, omitDefault: Bool = true) {
        if omitDefault && value == 0 { return }
        writeTag(fieldNumber: field, wireType: 0)
        writeVarint(UInt64(value))
    }

    public mutating func writeInt64(field: Int, _ value: Int64, omitDefault: Bool = true) {
        if omitDefault && value == 0 { return }
        writeTag(fieldNumber: field, wireType: 0)
        writeVarint(UInt64(bitPattern: value))
    }

    public mutating func writeEnum(field: Int, _ value: Int32, omitDefault: Bool = true) {
        if omitDefault && value == 0 { return }
        writeTag(fieldNumber: field, wireType: 0)
        writeVarint(UInt64(bitPattern: Int64(value)))
    }

    public mutating func writeBool(field: Int, _ value: Bool, omitDefault: Bool = true) {
        if omitDefault && !value { return }
        writeTag(fieldNumber: field, wireType: 0)
        writeVarint(value ? 1 : 0)
    }

    public mutating func writeDouble(field: Int, _ value: Double, omitDefault: Bool = true) {
        if omitDefault && value == 0.0 { return }
        writeTag(fieldNumber: field, wireType: 1)
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }

    public mutating func writeBytes(field: Int, _ bytes: Data, omitDefault: Bool = true) {
        if omitDefault && bytes.isEmpty { return }
        writeTag(fieldNumber: field, wireType: 2)
        writeVarint(UInt64(bytes.count))
        data.append(bytes)
    }

    public mutating func writeString(field: Int, _ string: String, omitDefault: Bool = true) {
        if omitDefault && string.isEmpty { return }
        writeBytes(field: field, Data(string.utf8), omitDefault: false)
    }

    public mutating func writeMessage(field: Int, _ body: Data) {
        writeTag(fieldNumber: field, wireType: 2)
        writeVarint(UInt64(body.count))
        data.append(body)
    }
}

public struct ProtobufReader: Sendable {
    private let bytes: [UInt8]
    private var index: Int = 0

    public init(_ data: Data) {
        self.bytes = Array(data)
    }

    public var hasMore: Bool {
        index < bytes.count
    }

    public mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while index < bytes.count {
            let b = bytes[index]
            index += 1
            result |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 {
                return result
            }
            shift += 7
            if shift >= 64 {
                throw WireError.invalidVarint
            }
        }
        throw WireError.truncated
    }

    public mutating func readTag() throws -> (fieldNumber: Int, wireType: UInt64) {
        let raw = try readVarint()
        return (Int(raw >> 3), raw & 0x07)
    }

    public mutating func readFixed64() throws -> UInt64 {
        guard index + 8 <= bytes.count else { throw WireError.truncated }
        var val: UInt64 = 0
        for i in 0..<8 {
            val |= UInt64(bytes[index + i]) << UInt64(i * 8)
        }
        index += 8
        return val
    }

    public mutating func readDouble() throws -> Double {
        Double(bitPattern: try readFixed64())
    }

    public mutating func readBytes() throws -> Data {
        let len = Int(try readVarint())
        guard len >= 0, index + len <= bytes.count else { throw WireError.truncated }
        let slice = Data(bytes[index..<(index + len)])
        index += len
        return slice
    }

    public mutating func readString() throws -> String {
        let raw = try readBytes()
        guard let s = String(data: raw, encoding: .utf8) else {
            throw WireError.invalidUTF8
        }
        return s
    }

    public mutating func skipField(wireType: UInt64) throws {
        switch wireType {
        case 0:
            _ = try readVarint()
        case 1:
            guard index + 8 <= bytes.count else { throw WireError.truncated }
            index += 8
        case 2:
            _ = try readBytes()
        case 5:
            guard index + 4 <= bytes.count else { throw WireError.truncated }
            index += 4
        default:
            throw WireError.invalidWireType(wireType)
        }
    }
}

// ============================================================================
// Wire Protocol Messages (protocol/v1/*.proto)
// ============================================================================

public enum WirePairDecision: Int32, Sendable, Equatable {
    case unspecified = 0
    case approved = 1
    case rejected = 2
    case expired = 3
}

public enum WirePlayerCommandAction: Sendable, Equatable {
    case play
    case pause
    case playPause
    case stop
    case next
    case previous
    case seekOffsetUs(Int64)
    case setPosition(trackId: String, positionUs: Int64)
    case setVolume(Double)
    case setShuffle(Bool)
    case setLoopStatus(LoopStatus)
    case openUri(String)
    case raise
    case quit
}

public enum WireAudioCommandAction: Sendable, Equatable {
    case setSinkVolume(sinkId: String, volume: Double)
    case setSinkMute(sinkId: String, muted: Bool)
    case setDefaultSink(String)
    case setStreamVolume(streamId: UInt32, volume: Double)
    case setStreamMute(streamId: UInt32, muted: Bool)
    case moveStreamToSink(streamId: UInt32, targetSinkId: String)
}

public enum WirePayload: Sendable, Equatable {
    case ping
    case pong
    case serverHello(ServerHelloInfo)
    case error(code: String, message: String, inReplyToSeq: UInt64)

    case pairRequest(deviceName: String, platform: String, clientPublicKeyDer: Data, clientNonce: Data)
    case pairPending(requestId: String, serverNonce: Data, expiresAtUnix: UInt64)
    case pairResult(requestId: String, decision: WirePairDecision, deviceId: String, signedClientCertDer: Data, reason: String)

    case playerSnapshot(players: [PlayerState], activePlayerId: String)
    case playerUpdated(PlayerState)
    case playerRemoved(playerId: String)
    case playerCommand(playerId: String, action: WirePlayerCommandAction)
    case artRequest(artHash: String, maxDimension: UInt32)
    case artResponse(artHash: String, mimeType: String, data: Data)

    case audioSnapshot(AudioSnapshot)
    case audioUpdated(AudioSnapshot)
    case audioCommand(WireAudioCommandAction)

    case spectrumSubscription(enabled: Bool, bandCount: UInt32, targetFps: UInt32)
    case spectrumFrame(bands: [UInt8])
}

public struct WireEnvelope: Sendable, Equatable {
    public var seq: UInt64
    public var timestampMs: UInt64
    public var payload: WirePayload

    public init(seq: UInt64, timestampMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000), payload: WirePayload) {
        self.seq = seq
        self.timestampMs = timestampMs
        self.payload = payload
    }

    public func encode() -> Data {
        var w = ProtobufWriter()
        w.writeUInt64(field: 1, seq)
        w.writeUInt64(field: 2, timestampMs)

        switch payload {
        case .ping:
            w.writeMessage(field: 10, Data())
        case .pong:
            w.writeMessage(field: 11, Data())
        case let .serverHello(h):
            var sub = ProtobufWriter()
            sub.writeString(field: 1, h.serverId)
            sub.writeString(field: 2, h.hostname)
            sub.writeString(field: 3, h.platform)
            sub.writeString(field: 4, h.version)
            sub.writeBool(field: 5, h.supportsAudioControl)
            sub.writeBool(field: 6, h.supportsSpectrum)
            w.writeMessage(field: 12, sub.data)
        case let .error(code, message, inReplyToSeq):
            var sub = ProtobufWriter()
            sub.writeString(field: 1, code)
            sub.writeString(field: 2, message)
            sub.writeUInt64(field: 3, inReplyToSeq)
            w.writeMessage(field: 13, sub.data)

        case let .pairRequest(deviceName, platform, pubKey, nonce):
            var sub = ProtobufWriter()
            sub.writeString(field: 1, deviceName)
            sub.writeString(field: 2, platform)
            sub.writeBytes(field: 3, pubKey)
            sub.writeBytes(field: 4, nonce)
            w.writeMessage(field: 20, sub.data)
        case let .pairPending(requestId, serverNonce, expiresAtUnix):
            var sub = ProtobufWriter()
            sub.writeString(field: 1, requestId)
            sub.writeBytes(field: 2, serverNonce)
            sub.writeUInt64(field: 3, expiresAtUnix)
            w.writeMessage(field: 21, sub.data)
        case let .pairResult(requestId, decision, deviceId, certDer, reason):
            var sub = ProtobufWriter()
            sub.writeString(field: 1, requestId)
            sub.writeEnum(field: 2, decision.rawValue)
            sub.writeString(field: 3, deviceId)
            sub.writeBytes(field: 4, certDer)
            sub.writeString(field: 5, reason)
            w.writeMessage(field: 22, sub.data)

        case let .playerSnapshot(players, activePlayerId):
            var sub = ProtobufWriter()
            for p in players {
                sub.writeMessage(field: 1, encodePlayerState(p))
            }
            sub.writeString(field: 2, activePlayerId)
            w.writeMessage(field: 30, sub.data)
        case let .playerUpdated(player):
            var sub = ProtobufWriter()
            sub.writeMessage(field: 1, encodePlayerState(player))
            w.writeMessage(field: 31, sub.data)
        case let .playerRemoved(playerId):
            var sub = ProtobufWriter()
            sub.writeString(field: 1, playerId)
            w.writeMessage(field: 32, sub.data)
        case let .playerCommand(playerId, action):
            var sub = ProtobufWriter()
            sub.writeString(field: 1, playerId)
            switch action {
            case .play: sub.writeBool(field: 10, true, omitDefault: false)
            case .pause: sub.writeBool(field: 11, true, omitDefault: false)
            case .playPause: sub.writeBool(field: 12, true, omitDefault: false)
            case .stop: sub.writeBool(field: 13, true, omitDefault: false)
            case .next: sub.writeBool(field: 14, true, omitDefault: false)
            case .previous: sub.writeBool(field: 15, true, omitDefault: false)
            case let .seekOffsetUs(offset): sub.writeInt64(field: 16, offset, omitDefault: false)
            case let .setPosition(trackId, positionUs):
                var pos = ProtobufWriter()
                pos.writeString(field: 1, trackId)
                pos.writeInt64(field: 2, positionUs, omitDefault: false)
                sub.writeMessage(field: 17, pos.data)
            case let .setVolume(vol): sub.writeDouble(field: 18, vol, omitDefault: false)
            case let .setShuffle(shuffle): sub.writeBool(field: 19, shuffle, omitDefault: false)
            case let .setLoopStatus(loop):
                sub.writeEnum(field: 20, encodeLoopStatus(loop), omitDefault: false)
            case let .openUri(uri): sub.writeString(field: 21, uri, omitDefault: false)
            case .raise: sub.writeBool(field: 22, true, omitDefault: false)
            case .quit: sub.writeBool(field: 23, true, omitDefault: false)
            }
            w.writeMessage(field: 33, sub.data)
        case let .artRequest(artHash, maxDimension):
            var sub = ProtobufWriter()
            sub.writeString(field: 1, artHash)
            sub.writeUInt32(field: 2, maxDimension)
            w.writeMessage(field: 34, sub.data)
        case let .artResponse(artHash, mimeType, data):
            var sub = ProtobufWriter()
            sub.writeString(field: 1, artHash)
            sub.writeString(field: 2, mimeType)
            sub.writeBytes(field: 3, data)
            w.writeMessage(field: 35, sub.data)

        case let .audioSnapshot(snap):
            w.writeMessage(field: 40, encodeAudioSnapshot(snap))
        case let .audioUpdated(snap):
            var sub = ProtobufWriter()
            sub.writeMessage(field: 1, encodeAudioSnapshot(snap))
            w.writeMessage(field: 41, sub.data)
        case let .audioCommand(action):
            var sub = ProtobufWriter()
            switch action {
            case let .setSinkVolume(sinkId, volume):
                var inner = ProtobufWriter()
                inner.writeString(field: 1, sinkId)
                inner.writeDouble(field: 2, volume, omitDefault: false)
                sub.writeMessage(field: 1, inner.data)
            case let .setSinkMute(sinkId, muted):
                var inner = ProtobufWriter()
                inner.writeString(field: 1, sinkId)
                inner.writeBool(field: 2, muted, omitDefault: false)
                sub.writeMessage(field: 2, inner.data)
            case let .setDefaultSink(sinkId):
                sub.writeString(field: 3, sinkId, omitDefault: false)
            case let .setStreamVolume(streamId, volume):
                var inner = ProtobufWriter()
                inner.writeUInt32(field: 1, streamId, omitDefault: false)
                inner.writeDouble(field: 2, volume, omitDefault: false)
                sub.writeMessage(field: 4, inner.data)
            case let .setStreamMute(streamId, muted):
                var inner = ProtobufWriter()
                inner.writeUInt32(field: 1, streamId, omitDefault: false)
                inner.writeBool(field: 2, muted, omitDefault: false)
                sub.writeMessage(field: 5, inner.data)
            case let .moveStreamToSink(streamId, targetSinkId):
                var inner = ProtobufWriter()
                inner.writeUInt32(field: 1, streamId, omitDefault: false)
                inner.writeString(field: 2, targetSinkId)
                sub.writeMessage(field: 6, inner.data)
            }
            w.writeMessage(field: 42, sub.data)

        case let .spectrumSubscription(enabled, bandCount, targetFps):
            var sub = ProtobufWriter()
            sub.writeBool(field: 1, enabled)
            sub.writeUInt32(field: 2, bandCount)
            sub.writeUInt32(field: 3, targetFps)
            w.writeMessage(field: 50, sub.data)
        case let .spectrumFrame(bands):
            var sub = ProtobufWriter()
            sub.writeBytes(field: 1, Data(bands))
            w.writeMessage(field: 51, sub.data)
        }

        return w.data
    }

    public static func decode(_ data: Data) throws -> WireEnvelope {
        var r = ProtobufReader(data)
        var seq: UInt64 = 0
        var timestampMs: UInt64 = 0
        var payload: WirePayload?

        while r.hasMore {
            let (field, wireType) = try r.readTag()
            switch field {
            case 1: seq = try r.readVarint()
            case 2: timestampMs = try r.readVarint()
            case 10:
                _ = try r.readBytes()
                payload = .ping
            case 11:
                _ = try r.readBytes()
                payload = .pong
            case 12:
                payload = .serverHello(try decodeServerHello(try r.readBytes()))
            case 13:
                payload = try decodeError(try r.readBytes())
            case 20:
                payload = try decodePairRequest(try r.readBytes())
            case 21:
                payload = try decodePairPending(try r.readBytes())
            case 22:
                payload = try decodePairResult(try r.readBytes())
            case 30:
                payload = try decodePlayerSnapshot(try r.readBytes())
            case 31:
                payload = try decodePlayerUpdated(try r.readBytes())
            case 32:
                payload = try decodePlayerRemoved(try r.readBytes())
            case 35:
                payload = try decodeArtResponse(try r.readBytes())
            case 40:
                payload = .audioSnapshot(try decodeAudioSnapshot(try r.readBytes()))
            case 41:
                payload = try decodeAudioUpdated(try r.readBytes())
            case 51:
                payload = try decodeSpectrumFrame(try r.readBytes())
            default:
                try r.skipField(wireType: wireType)
            }
        }

        guard let finalPayload = payload else {
            throw WireError.unsupportedPayload
        }
        return WireEnvelope(seq: seq, timestampMs: timestampMs, payload: finalPayload)
    }
}

public func decodeCompactSpectrum(_ data: Data) -> [Double]? {
    guard data.count >= 2, data[data.startIndex] == compactSpectrumMagic else {
        return nil
    }
    let count = Int(data[data.startIndex + 1])
    guard data.count == 2 + count else {
        return nil
    }
    let start = data.startIndex + 2
    return (0..<count).map { Double(data[start + $0]) / 255.0 }
}

// ============================================================================
// Submessage Encoders / Decoders
// ============================================================================

private func encodePlaybackStatus(_ status: PlaybackStatus) -> Int32 {
    switch status {
    case .playing: return 1
    case .paused: return 2
    case .stopped: return 3
    }
}

private func decodePlaybackStatus(_ raw: Int32) -> PlaybackStatus {
    switch raw {
    case 1: return .playing
    case 2: return .paused
    default: return .stopped
    }
}

private func encodeLoopStatus(_ status: LoopStatus) -> Int32 {
    switch status {
    case .none: return 1
    case .track: return 2
    case .playlist: return 3
    }
}

private func decodeLoopStatus(_ raw: Int32) -> LoopStatus {
    switch raw {
    case 2: return .track
    case 3: return .playlist
    default: return .none
    }
}

private func encodePlayerState(_ p: PlayerState) -> Data {
    var w = ProtobufWriter()
    w.writeString(field: 1, p.playerId)
    w.writeString(field: 2, p.identity)
    w.writeEnum(field: 3, encodePlaybackStatus(p.playbackStatus))
    w.writeEnum(field: 4, encodeLoopStatus(p.loopStatus))
    w.writeBool(field: 5, p.shuffle)
    w.writeDouble(field: 6, p.rate)
    if let vol = p.volume {
        w.writeDouble(field: 7, vol, omitDefault: false)
    }
    w.writeInt64(field: 8, p.positionUs)
    w.writeUInt64(field: 9, p.observedAtUnixMs)

    var meta = ProtobufWriter()
    meta.writeString(field: 1, p.metadata.trackId)
    meta.writeString(field: 2, p.metadata.title)
    for a in p.metadata.artists {
        meta.writeString(field: 3, a, omitDefault: false)
    }
    meta.writeString(field: 4, p.metadata.album)
    meta.writeInt64(field: 5, p.metadata.lengthUs)
    meta.writeString(field: 6, p.metadata.artHash)
    meta.writeString(field: 7, p.metadata.url)
    w.writeMessage(field: 10, meta.data)

    var cap = ProtobufWriter()
    cap.writeBool(field: 1, p.capabilities.canControl)
    cap.writeBool(field: 2, p.capabilities.canPlay)
    cap.writeBool(field: 3, p.capabilities.canPause)
    cap.writeBool(field: 4, p.capabilities.canGoNext)
    cap.writeBool(field: 5, p.capabilities.canGoPrevious)
    cap.writeBool(field: 6, p.capabilities.canSeek)
    cap.writeBool(field: 7, p.capabilities.canRaise)
    cap.writeBool(field: 8, p.capabilities.canQuit)
    w.writeMessage(field: 11, cap.data)
    return w.data
}

private func decodeServerHello(_ data: Data) throws -> ServerHelloInfo {
    var r = ProtobufReader(data)
    var serverId = "", hostname = "", platform = "", version = ""
    var supportsAudio = false, supportsSpectrum = false
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: serverId = try r.readString()
        case 2: hostname = try r.readString()
        case 3: platform = try r.readString()
        case 4: version = try r.readString()
        case 5: supportsAudio = try r.readVarint() != 0
        case 6: supportsSpectrum = try r.readVarint() != 0
        default: try r.skipField(wireType: wt)
        }
    }
    return ServerHelloInfo(
        serverId: serverId,
        hostname: hostname,
        platform: platform,
        version: version,
        supportsAudioControl: supportsAudio,
        supportsSpectrum: supportsSpectrum
    )
}

private func decodeError(_ data: Data) throws -> WirePayload {
    var r = ProtobufReader(data)
    var code = "", message = ""
    var replyTo: UInt64 = 0
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: code = try r.readString()
        case 2: message = try r.readString()
        case 3: replyTo = try r.readVarint()
        default: try r.skipField(wireType: wt)
        }
    }
    return .error(code: code, message: message, inReplyToSeq: replyTo)
}

private func decodePairRequest(_ data: Data) throws -> WirePayload {
    var r = ProtobufReader(data)
    var deviceName = "", platform = ""
    var pubKey = Data(), nonce = Data()
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: deviceName = try r.readString()
        case 2: platform = try r.readString()
        case 3: pubKey = try r.readBytes()
        case 4: nonce = try r.readBytes()
        default: try r.skipField(wireType: wt)
        }
    }
    return .pairRequest(deviceName: deviceName, platform: platform, clientPublicKeyDer: pubKey, clientNonce: nonce)
}

private func decodePairPending(_ data: Data) throws -> WirePayload {
    var r = ProtobufReader(data)
    var requestId = ""
    var serverNonce = Data()
    var expiresAt: UInt64 = 0
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: requestId = try r.readString()
        case 2: serverNonce = try r.readBytes()
        case 3: expiresAt = try r.readVarint()
        default: try r.skipField(wireType: wt)
        }
    }
    return .pairPending(requestId: requestId, serverNonce: serverNonce, expiresAtUnix: expiresAt)
}

private func decodePairResult(_ data: Data) throws -> WirePayload {
    var r = ProtobufReader(data)
    var requestId = "", deviceId = "", reason = ""
    var decision: WirePairDecision = .unspecified
    var cert = Data()
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: requestId = try r.readString()
        case 2: decision = WirePairDecision(rawValue: Int32(truncatingIfNeeded: try r.readVarint())) ?? .unspecified
        case 3: deviceId = try r.readString()
        case 4: cert = try r.readBytes()
        case 5: reason = try r.readString()
        default: try r.skipField(wireType: wt)
        }
    }
    return .pairResult(requestId: requestId, decision: decision, deviceId: deviceId, signedClientCertDer: cert, reason: reason)
}

private func decodeTrackMetadata(_ data: Data) throws -> TrackMetadata {
    var r = ProtobufReader(data)
    var meta = TrackMetadata(title: "")
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: meta.trackId = try r.readString()
        case 2: meta.title = try r.readString()
        case 3: meta.artists.append(try r.readString())
        case 4: meta.album = try r.readString()
        case 5: meta.lengthUs = Int64(bitPattern: try r.readVarint())
        case 6: meta.artHash = try r.readString()
        case 7: meta.url = try r.readString()
        default: try r.skipField(wireType: wt)
        }
    }
    if meta.title.isEmpty {
        meta.title = "Nothing Playing"
    }
    return meta
}

private func decodeCapabilities(_ data: Data) throws -> PlayerCapabilities {
    var r = ProtobufReader(data)
    var cap = PlayerCapabilities(
        canControl: false,
        canPlay: false,
        canPause: false,
        canGoNext: false,
        canGoPrevious: false,
        canSeek: false,
        canRaise: false,
        canQuit: false
    )
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: cap.canControl = try r.readVarint() != 0
        case 2: cap.canPlay = try r.readVarint() != 0
        case 3: cap.canPause = try r.readVarint() != 0
        case 4: cap.canGoNext = try r.readVarint() != 0
        case 5: cap.canGoPrevious = try r.readVarint() != 0
        case 6: cap.canSeek = try r.readVarint() != 0
        case 7: cap.canRaise = try r.readVarint() != 0
        case 8: cap.canQuit = try r.readVarint() != 0
        default: try r.skipField(wireType: wt)
        }
    }
    return cap
}

private func decodePlayerState(_ data: Data) throws -> PlayerState {
    var r = ProtobufReader(data)
    var playerId = "", identity = ""
    var playback: PlaybackStatus = .stopped
    var loop: LoopStatus = .none
    var shuffle = false
    var rate = 1.0
    var volume: Double? = nil
    var positionUs: Int64 = 0
    var observedAt: UInt64 = 0
    var metadata = TrackMetadata()
    var capabilities = PlayerCapabilities()

    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: playerId = try r.readString()
        case 2: identity = try r.readString()
        case 3: playback = decodePlaybackStatus(Int32(truncatingIfNeeded: try r.readVarint()))
        case 4: loop = decodeLoopStatus(Int32(truncatingIfNeeded: try r.readVarint()))
        case 5: shuffle = try r.readVarint() != 0
        case 6: rate = try r.readDouble()
        case 7: volume = try r.readDouble()
        case 8: positionUs = Int64(bitPattern: try r.readVarint())
        case 9: observedAt = try r.readVarint()
        case 10: metadata = try decodeTrackMetadata(try r.readBytes())
        case 11: capabilities = try decodeCapabilities(try r.readBytes())
        default: try r.skipField(wireType: wt)
        }
    }

    return PlayerState(
        playerId: playerId,
        identity: identity,
        playbackStatus: playback,
        loopStatus: loop,
        shuffle: shuffle,
        rate: rate,
        volume: volume,
        positionUs: positionUs,
        observedAtUnixMs: observedAt,
        metadata: metadata,
        capabilities: capabilities
    )
}

private func decodePlayerSnapshot(_ data: Data) throws -> WirePayload {
    var r = ProtobufReader(data)
    var players: [PlayerState] = []
    var activeId = ""
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: players.append(try decodePlayerState(try r.readBytes()))
        case 2: activeId = try r.readString()
        default: try r.skipField(wireType: wt)
        }
    }
    return .playerSnapshot(players: players, activePlayerId: activeId)
}

private func decodePlayerUpdated(_ data: Data) throws -> WirePayload {
    var r = ProtobufReader(data)
    var player: PlayerState?
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: player = try decodePlayerState(try r.readBytes())
        default: try r.skipField(wireType: wt)
        }
    }
    guard let p = player else { throw WireError.unsupportedPayload }
    return .playerUpdated(p)
}

private func decodePlayerRemoved(_ data: Data) throws -> WirePayload {
    var r = ProtobufReader(data)
    var playerId = ""
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: playerId = try r.readString()
        default: try r.skipField(wireType: wt)
        }
    }
    return .playerRemoved(playerId: playerId)
}

private func decodeArtResponse(_ data: Data) throws -> WirePayload {
    var r = ProtobufReader(data)
    var hash = "", mime = ""
    var bytes = Data()
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: hash = try r.readString()
        case 2: mime = try r.readString()
        case 3: bytes = try r.readBytes()
        default: try r.skipField(wireType: wt)
        }
    }
    return .artResponse(artHash: hash, mimeType: mime, data: bytes)
}

private func encodeAudioSnapshot(_ snap: AudioSnapshot) -> Data {
    var w = ProtobufWriter()
    for s in snap.sinks {
        var sw = ProtobufWriter()
        sw.writeString(field: 1, s.sinkId)
        sw.writeString(field: 2, s.description)
        sw.writeString(field: 3, s.activePort)
        sw.writeString(field: 4, s.iconHint)
        sw.writeDouble(field: 5, s.volume)
        sw.writeBool(field: 6, s.muted)
        sw.writeBool(field: 7, s.isDefault)
        sw.writeBool(field: 8, s.available)
        w.writeMessage(field: 1, sw.data)
    }
    w.writeString(field: 2, snap.defaultSinkId)
    for st in snap.streams {
        var stw = ProtobufWriter()
        stw.writeUInt32(field: 1, st.streamId)
        stw.writeString(field: 2, st.appName)
        stw.writeString(field: 3, st.mediaName)
        stw.writeString(field: 4, st.sinkId)
        stw.writeDouble(field: 5, st.volume)
        stw.writeBool(field: 6, st.muted)
        w.writeMessage(field: 3, stw.data)
    }
    return w.data
}

private func decodeAudioSink(_ data: Data) throws -> AudioSink {
    var r = ProtobufReader(data)
    var sinkId = "", description = "", activePort = "", iconHint = "speakers"
    var volume = 0.0
    var muted = false, isDefault = false, available = true
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: sinkId = try r.readString()
        case 2: description = try r.readString()
        case 3: activePort = try r.readString()
        case 4: iconHint = try r.readString()
        case 5: volume = try r.readDouble()
        case 6: muted = try r.readVarint() != 0
        case 7: isDefault = try r.readVarint() != 0
        case 8: available = try r.readVarint() != 0
        default: try r.skipField(wireType: wt)
        }
    }
    return AudioSink(
        sinkId: sinkId,
        description: description,
        activePort: activePort,
        iconHint: iconHint,
        volume: volume,
        muted: muted,
        isDefault: isDefault,
        available: available
    )
}

private func decodeAudioStream(_ data: Data) throws -> AudioStream {
    var r = ProtobufReader(data)
    var streamId: UInt32 = 0
    var appName = "", mediaName = "", sinkId = ""
    var volume = 0.0
    var muted = false
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: streamId = UInt32(truncatingIfNeeded: try r.readVarint())
        case 2: appName = try r.readString()
        case 3: mediaName = try r.readString()
        case 4: sinkId = try r.readString()
        case 5: volume = try r.readDouble()
        case 6: muted = try r.readVarint() != 0
        default: try r.skipField(wireType: wt)
        }
    }
    return AudioStream(
        streamId: streamId,
        appName: appName,
        mediaName: mediaName,
        sinkId: sinkId,
        volume: volume,
        muted: muted
    )
}

private func decodeAudioSnapshot(_ data: Data) throws -> AudioSnapshot {
    var r = ProtobufReader(data)
    var sinks: [AudioSink] = []
    var defaultSinkId = ""
    var streams: [AudioStream] = []
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: sinks.append(try decodeAudioSink(try r.readBytes()))
        case 2: defaultSinkId = try r.readString()
        case 3: streams.append(try decodeAudioStream(try r.readBytes()))
        default: try r.skipField(wireType: wt)
        }
    }
    return AudioSnapshot(sinks: sinks, defaultSinkId: defaultSinkId, streams: streams)
}

private func decodeAudioUpdated(_ data: Data) throws -> WirePayload {
    var r = ProtobufReader(data)
    var snap = AudioSnapshot()
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: snap = try decodeAudioSnapshot(try r.readBytes())
        default: try r.skipField(wireType: wt)
        }
    }
    return .audioUpdated(snap)
}

private func decodeSpectrumFrame(_ data: Data) throws -> WirePayload {
    var r = ProtobufReader(data)
    var bands = Data()
    while r.hasMore {
        let (field, wt) = try r.readTag()
        switch field {
        case 1: bands = try r.readBytes()
        default: try r.skipField(wireType: wt)
        }
    }
    return .spectrumFrame(bands: Array(bands))
}
