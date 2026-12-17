import Foundation

public enum PlaybackStatus: String, Sendable, Codable, Equatable {
    case playing
    case paused
    case stopped
}

public enum LoopStatus: String, Sendable, Codable, CaseIterable, Equatable {
    case none
    case track
    case playlist

    public var next: LoopStatus {
        switch self {
        case .none: return .playlist
        case .playlist: return .track
        case .track: return .none
        }
    }

    public var sfSymbol: String {
        switch self {
        case .none: return "repeat"
        case .playlist: return "repeat"
        case .track: return "repeat.1"
        }
    }
}

public enum ConnectionStatus: String, Sendable, Equatable {
    case disconnected
    case connecting
    case pairing
    case connected
    case failed
}

public enum VisualizerPreset: String, Sendable, Codable, CaseIterable, Identifiable {
    case bars = "Classic Bars"
    case ledBlocks = "LED Meter"
    case mirrored = "Mirrored Wave"
    case ribbon = "Neon Ribbon"
    case glow = "Ambient Glow"
    case radial = "Arc Burst"
    case dots = "Particle Peaks"
    case off = "Off"

    public var id: String { rawValue }

    public var nextActive: VisualizerPreset {
        let active: [VisualizerPreset] = [.bars, .ledBlocks, .mirrored, .ribbon, .glow, .radial, .dots]
        guard let idx = active.firstIndex(of: self) else { return .bars }
        return active[(idx + 1) % active.count]
    }
}

public enum VisualizerColorTheme: String, Sendable, Codable, CaseIterable, Identifiable {
    case neonCyber = "Neon Cyber"
    case sunsetSynth = "Sunset Synth"
    case aurora = "Aurora"
    case studioVU = "Studio VU"
    case fire = "Fire & Ember"
    case oceanic = "Oceanic"
    case rainbow = "Rainbow Prism"
    case adaptive = "Adaptive (Album Art)"
    case accent = "System Accent"

    public var id: String { rawValue }

    public var next: VisualizerColorTheme {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .neonCyber }
        return all[(idx + 1) % all.count]
    }
}

public enum MenuBarDisplayStyle: String, Sendable, Codable, CaseIterable, Identifiable {
    case icon = "Icon Only"
    case ticker = "Icon + Track Ticker"
    case miniVisualizer = "Mini Visualizer"

    public var id: String { rawValue }
}

public struct ServerConfig: Identifiable, Hashable, Sendable, Codable {
    public let id: UUID
    public var name: String
    public var host: String
    public var port: UInt16
    public var pinnedFingerprint: String?
    public var deviceId: String?
    public var symbolName: String
    public var autoConnect: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        host: String,
        port: UInt16 = 9876,
        pinnedFingerprint: String? = nil,
        deviceId: String? = nil,
        symbolName: String = "desktopcomputer",
        autoConnect: Bool = true
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.pinnedFingerprint = pinnedFingerprint
        self.deviceId = deviceId
        self.symbolName = symbolName
        self.autoConnect = autoConnect
    }

    public var isPaired: Bool {
        pinnedFingerprint != nil && !(pinnedFingerprint?.isEmpty ?? true)
    }
}

public struct ServerHelloInfo: Sendable, Equatable {
    public let serverId: String
    public let hostname: String
    public let platform: String
    public let version: String
    public let supportsAudioControl: Bool
    public let supportsSpectrum: Bool

    public init(
        serverId: String,
        hostname: String,
        platform: String,
        version: String,
        supportsAudioControl: Bool,
        supportsSpectrum: Bool
    ) {
        self.serverId = serverId
        self.hostname = hostname
        self.platform = platform
        self.version = version
        self.supportsAudioControl = supportsAudioControl
        self.supportsSpectrum = supportsSpectrum
    }
}

public struct TrackMetadata: Sendable, Equatable {
    public var trackId: String
    public var title: String
    public var artists: [String]
    public var album: String
    public var lengthUs: Int64
    public var artHash: String
    public var url: String

    public init(
        trackId: String = "",
        title: String = "Nothing Playing",
        artists: [String] = [],
        album: String = "",
        lengthUs: Int64 = 0,
        artHash: String = "",
        url: String = ""
    ) {
        self.trackId = trackId
        self.title = title
        self.artists = artists
        self.album = album
        self.lengthUs = lengthUs
        self.artHash = artHash
        self.url = url
    }

    public var artistDisplay: String {
        artists.isEmpty ? "Unknown Artist" : artists.joined(separator: ", ")
    }
}

public struct PlayerCapabilities: Sendable, Equatable {
    public var canControl: Bool
    public var canPlay: Bool
    public var canPause: Bool
    public var canGoNext: Bool
    public var canGoPrevious: Bool
    public var canSeek: Bool
    public var canRaise: Bool
    public var canQuit: Bool

    public init(
        canControl: Bool = true,
        canPlay: Bool = true,
        canPause: Bool = true,
        canGoNext: Bool = true,
        canGoPrevious: Bool = true,
        canSeek: Bool = false,
        canRaise: Bool = false,
        canQuit: Bool = false
    ) {
        self.canControl = canControl
        self.canPlay = canPlay
        self.canPause = canPause
        self.canGoNext = canGoNext
        self.canGoPrevious = canGoPrevious
        self.canSeek = canSeek
        self.canRaise = canRaise
        self.canQuit = canQuit
    }
}

public struct PlayerState: Identifiable, Sendable, Equatable {
    public var id: String { playerId }
    public let playerId: String
    public var identity: String
    public var playbackStatus: PlaybackStatus
    public var loopStatus: LoopStatus
    public var shuffle: Bool
    public var rate: Double
    public var volume: Double?
    public var positionUs: Int64
    public var observedAtUnixMs: UInt64
    public var metadata: TrackMetadata
    public var capabilities: PlayerCapabilities

    public init(
        playerId: String,
        identity: String,
        playbackStatus: PlaybackStatus = .stopped,
        loopStatus: LoopStatus = .none,
        shuffle: Bool = false,
        rate: Double = 1.0,
        volume: Double? = nil,
        positionUs: Int64 = 0,
        observedAtUnixMs: UInt64 = 0,
        metadata: TrackMetadata = TrackMetadata(),
        capabilities: PlayerCapabilities = PlayerCapabilities()
    ) {
        self.playerId = playerId
        self.identity = identity
        self.playbackStatus = playbackStatus
        self.loopStatus = loopStatus
        self.shuffle = shuffle
        self.rate = rate
        self.volume = volume
        self.positionUs = positionUs
        self.observedAtUnixMs = observedAtUnixMs
        self.metadata = metadata
        self.capabilities = capabilities
    }

    /// Drift-free local playback position interpolation per `protocol/SPEC.md`.
    public func interpolatedPositionUs(at nowMs: UInt64) -> Int64 {
        guard playbackStatus == .playing, observedAtUnixMs > 0 else {
            return max(0, positionUs)
        }
        let deltaMs = nowMs >= observedAtUnixMs ? Double(nowMs - observedAtUnixMs) : 0
        let interpolated = Double(positionUs) + deltaMs * 1000.0 * rate
        if metadata.lengthUs > 0 {
            return Int64(min(max(interpolated, 0), Double(metadata.lengthUs)))
        }
        return Int64(max(interpolated, 0))
    }
}

public struct AudioSink: Identifiable, Sendable, Equatable {
    public var id: String { sinkId }
    public let sinkId: String
    public var description: String
    public var activePort: String
    public var iconHint: String
    public var volume: Double
    public var muted: Bool
    public var isDefault: Bool
    public var available: Bool

    public init(
        sinkId: String,
        description: String,
        activePort: String = "",
        iconHint: String = "speakers",
        volume: Double = 0.5,
        muted: Bool = false,
        isDefault: Bool = false,
        available: Bool = true
    ) {
        self.sinkId = sinkId
        self.description = description
        self.activePort = activePort
        self.iconHint = iconHint
        self.volume = volume
        self.muted = muted
        self.isDefault = isDefault
        self.available = available
    }

    public var sfSymbolName: String {
        switch iconHint.lowercased() {
        case "headphones": return "headphones"
        case "bluetooth": return "dot.radiowaves.left.and.right"
        case "hdmi": return "tv"
        default: return "hifispeaker"
        }
    }
}

public struct AudioStream: Identifiable, Sendable, Equatable {
    public var id: UInt32 { streamId }
    public let streamId: UInt32
    public var appName: String
    public var mediaName: String
    public var sinkId: String
    public var volume: Double
    public var muted: Bool

    public init(
        streamId: UInt32,
        appName: String,
        mediaName: String,
        sinkId: String,
        volume: Double,
        muted: Bool
    ) {
        self.streamId = streamId
        self.appName = appName
        self.mediaName = mediaName
        self.sinkId = sinkId
        self.volume = volume
        self.muted = muted
    }
}

public struct AudioSnapshot: Sendable, Equatable {
    public var sinks: [AudioSink]
    public var defaultSinkId: String
    public var streams: [AudioStream]

    public init(sinks: [AudioSink] = [], defaultSinkId: String = "", streams: [AudioStream] = []) {
        self.sinks = sinks
        self.defaultSinkId = defaultSinkId
        self.streams = streams
    }
}

public enum PairingProgress: Sendable, Equatable {
    case idle
    case connecting
    case awaitingApproval(requestId: String, sasCode: String, serverFingerprint: String, expiresAt: Date)
    case approved(deviceId: String, pinnedFingerprint: String)
    case failed(String)
}

public struct DiscoveredServer: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let host: String
    public let port: UInt16
    public let serverId: String?

    public init(id: String, name: String, host: String, port: UInt16, serverId: String? = nil) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.serverId = serverId
    }
}

public func formatDurationMicroseconds(_ us: Int64) -> String {
    let totalSeconds = max(0, Int(us / 1_000_000))
    let hours = totalSeconds / 3600
    let minutes = (totalSeconds % 3600) / 60
    let seconds = totalSeconds % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, seconds)
    }
    return String(format: "%d:%02d", minutes, seconds)
}
