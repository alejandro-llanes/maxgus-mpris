import AppKit
import Foundation
import Observation
import ServiceManagement

public struct ServerRuntimeState: Sendable {
    public var status: ConnectionStatus = .disconnected
    public var statusMessage: String? = nil
    public var hello: ServerHelloInfo? = nil
    public var players: [PlayerState] = []
    public var selectedPlayerId: String? = nil
    public var audio: AudioSnapshot = AudioSnapshot()
    public var spectrumBands: [Double] = Array(repeating: 0.05, count: 24)
    public var artworkByHash: [String: Data] = [:]

    public init() {}
}

@MainActor
@Observable
public final class AppState {
    private static let serversDefaultsKey = "maxgus.mpris.servers.v1"
    private static let visualizerPresetKey = "maxgus.mpris.visualizerPreset.v1"
    private static let visualizerColorThemeKey = "maxgus.mpris.visualizerColorTheme.v1"
    private static let visualizerBandsKey = "maxgus.mpris.visualizerBands.v1"
    private static let menuBarStyleKey = "maxgus.mpris.menuBarStyle.v1"

    public var servers: [ServerConfig] = [] {
        didSet { persistServers() }
    }
    public var selectedServerId: UUID? {
        didSet { syncSpectrumSubscriptions() }
    }
    public var runtimes: [UUID: ServerRuntimeState] = [:]
    public var discoveredServers: [DiscoveredServer] = []

    public var visualizerPreset: VisualizerPreset = .bars {
        didSet {
            UserDefaults.standard.set(visualizerPreset.rawValue, forKey: Self.visualizerPresetKey)
            syncSpectrumSubscriptions()
        }
    }
    public var visualizerColorTheme: VisualizerColorTheme = .neonCyber {
        didSet {
            UserDefaults.standard.set(visualizerColorTheme.rawValue, forKey: Self.visualizerColorThemeKey)
        }
    }
    public var visualizerBandCount: Int = 24 {
        didSet {
            UserDefaults.standard.set(visualizerBandCount, forKey: Self.visualizerBandsKey)
            syncSpectrumSubscriptions()
        }
    }
    public var menuBarStyle: MenuBarDisplayStyle = .icon {
        didSet {
            UserDefaults.standard.set(menuBarStyle.rawValue, forKey: Self.menuBarStyleKey)
            syncSpectrumSubscriptions()
        }
    }

    public var pairingProgress: PairingProgress = .idle
    public var isPopoverVisible: Bool = false {
        didSet { syncSpectrumSubscriptions() }
    }

    private var connections: [UUID: ServerConnectionActor] = [:]
    private var activePairingTask: Task<Void, Never>?
    private let bonjour = BonjourBrowser()
    private var wakeObserver: NSObjectProtocol?

    public init() {
        loadPreferences()
        loadServers()
        startBonjour()
        observeSystemWake()
    }

    // MARK: - Computed Selections

    public var selectedServer: ServerConfig? {
        servers.first { $0.id == selectedServerId } ?? servers.first
    }

    public var selectedRuntime: ServerRuntimeState {
        guard let id = selectedServer?.id else { return ServerRuntimeState() }
        return runtimes[id] ?? ServerRuntimeState()
    }

    public var activePlayer: PlayerState? {
        let rt = selectedRuntime
        if let sel = rt.selectedPlayerId, let match = rt.players.first(where: { $0.id == sel }) {
            return match
        }
        return rt.players.first(where: { $0.playbackStatus == .playing }) ?? rt.players.first
    }

    public var defaultSink: AudioSink? {
        let sinks = selectedRuntime.audio.sinks
        return sinks.first { $0.isDefault } ?? sinks.first
    }

    public var activeArtworkData: Data? {
        guard let hash = activePlayer?.metadata.artHash, !hash.isEmpty else { return nil }
        return selectedRuntime.artworkByHash[hash]
    }

    public func cycleVisualizerPreset() {
        visualizerPreset = visualizerPreset.nextActive
    }

    public func cycleVisualizerColorTheme() {
        visualizerColorTheme = visualizerColorTheme.next
    }

    public func status(for serverId: UUID) -> ConnectionStatus {
        runtimes[serverId]?.status ?? .disconnected
    }

    public func selectPlayer(_ playerId: String) {
        guard let serverId = selectedServer?.id else { return }
        var rt = runtimes[serverId] ?? ServerRuntimeState()
        rt.selectedPlayerId = playerId
        runtimes[serverId] = rt
    }

    // MARK: - Server Management & Pairing

    public func addOrUpdateServer(_ config: ServerConfig, autoConnectNow: Bool = true) {
        if let idx = servers.firstIndex(where: { $0.id == config.id }) {
            servers[idx] = config
            if let actor = connections[config.id] {
                Task {
                    await actor.updateConfig(config)
                    if autoConnectNow && config.isPaired {
                        await actor.connect()
                    }
                }
            }
        } else {
            servers.append(config)
            if selectedServerId == nil {
                selectedServerId = config.id
            }
            let actor = makeActor(for: config)
            connections[config.id] = actor
            runtimes[config.id] = ServerRuntimeState()
            if autoConnectNow && config.isPaired && config.autoConnect {
                Task { await actor.connect() }
            }
        }
    }

    public func removeServer(id: UUID) {
        servers.removeAll { $0.id == id }
        runtimes.removeValue(forKey: id)
        if selectedServerId == id {
            selectedServerId = servers.first?.id
        }
        if let actor = connections.removeValue(forKey: id) {
            Task {
                await actor.disconnect()
                await KeychainStore.shared.removeCredentials(for: id)
            }
        }
    }

    public func reconnectServer(id: UUID) {
        guard let actor = connections[id] else { return }
        Task { await actor.reconnectNow() }
    }

    public func startPairing(name: String, host: String, port: UInt16, existingServerId: UUID? = nil) {
        activePairingTask?.cancel()
        let serverId = existingServerId ?? UUID()
        let config = ServerConfig(
            id: serverId,
            name: name.isEmpty ? host : name,
            host: host,
            port: port
        )

        let actor = connections[serverId] ?? makeActor(for: config)
        connections[serverId] = actor
        if runtimes[serverId] == nil {
            runtimes[serverId] = ServerRuntimeState()
        }

        let deviceName = Host.current().localizedName ?? "Mac"
        pairingProgress = .connecting

        activePairingTask = Task { [weak self] in
            await actor.updateConfig(config)
            let result = await actor.runPairing(deviceName: deviceName) { progress in
                await MainActor.run {
                    self?.pairingProgress = progress
                }
            }
            guard let self, !Task.isCancelled else { return }
            if case let .success((deviceId, pinnedFP)) = result {
                var paired = config
                paired.deviceId = deviceId
                paired.pinnedFingerprint = pinnedFP
                self.addOrUpdateServer(paired, autoConnectNow: true)
                self.selectedServerId = paired.id
            }
        }
    }

    public func cancelPairing() {
        activePairingTask?.cancel()
        activePairingTask = nil
        pairingProgress = .idle
    }

    // MARK: - Media Commands

    public func sendPlayerCommand(_ action: WirePlayerCommandAction) {
        guard let serverId = selectedServer?.id,
              let playerId = activePlayer?.playerId,
              let actor = connections[serverId]
        else { return }

        Task {
            await actor.sendPlayerCommand(playerId: playerId, action: action)
        }
    }

    public func playPause() { sendPlayerCommand(.playPause) }
    public func nextTrack() { sendPlayerCommand(.next) }
    public func previousTrack() { sendPlayerCommand(.previous) }

    public func toggleShuffle() {
        guard let player = activePlayer else { return }
        sendPlayerCommand(.setShuffle(!player.shuffle))
    }

    public func cycleLoopStatus() {
        guard let player = activePlayer else { return }
        sendPlayerCommand(.setLoopStatus(player.loopStatus.next))
    }

    public func seek(toPositionUs positionUs: Int64) {
        guard let player = activePlayer else { return }
        let trackId = player.metadata.trackId.isEmpty ? "/org/mpris/MediaPlayer2/TrackList/NoTrack" : player.metadata.trackId
        sendPlayerCommand(.setPosition(trackId: trackId, positionUs: positionUs))
    }

    public func setPlayerVolume(_ volume: Double) {
        sendPlayerCommand(.setVolume(min(max(volume, 0.0), 1.0)))
    }

    // MARK: - System Audio Commands

    public func setSystemVolume(_ volume: Double, sinkId: String = "") {
        guard let serverId = selectedServer?.id, let actor = connections[serverId] else { return }
        // Optimistic update for responsive slider scrubbing.
        if var rt = runtimes[serverId] {
            let target = sinkId.isEmpty ? rt.audio.defaultSinkId : sinkId
            if let idx = rt.audio.sinks.firstIndex(where: { $0.sinkId == target || (target.isEmpty && $0.isDefault) }) {
                rt.audio.sinks[idx].volume = volume
                runtimes[serverId] = rt
            }
        }
        Task {
            await actor.sendAudioCommand(.setSinkVolume(sinkId: sinkId, volume: volume))
        }
    }

    public func toggleSystemMute(sinkId: String = "") {
        guard let serverId = selectedServer?.id,
              let actor = connections[serverId],
              let current = defaultSink
        else { return }
        let nextMuted = !current.muted
        Task {
            await actor.sendAudioCommand(.setSinkMute(sinkId: sinkId, muted: nextMuted))
        }
    }

    public func setDefaultSink(_ sinkId: String) {
        guard let serverId = selectedServer?.id, let actor = connections[serverId] else { return }
        Task {
            await actor.sendAudioCommand(.setDefaultSink(sinkId))
        }
    }

    public func setStreamVolume(streamId: UInt32, volume: Double) {
        guard let serverId = selectedServer?.id, let actor = connections[serverId] else { return }
        Task {
            await actor.sendAudioCommand(.setStreamVolume(streamId: streamId, volume: volume))
        }
    }

    public func toggleStreamMute(streamId: UInt32) {
        guard let serverId = selectedServer?.id,
              let actor = connections[serverId],
              let stream = selectedRuntime.audio.streams.first(where: { $0.streamId == streamId })
        else { return }
        Task {
            await actor.sendAudioCommand(.setStreamMute(streamId: streamId, muted: !stream.muted))
        }
    }

    public func moveStream(streamId: UInt32, toSinkId: String) {
        guard let serverId = selectedServer?.id, let actor = connections[serverId] else { return }
        Task {
            await actor.sendAudioCommand(.moveStreamToSink(streamId: streamId, targetSinkId: toSinkId))
        }
    }

    // MARK: - Launch at Login

    public var launchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Silently ignore when running unpackaged from `swift run`.
        }
    }

    // MARK: - Internal Event Handling

    private func makeActor(for config: ServerConfig) -> ServerConnectionActor {
        ServerConnectionActor(config: config) { [weak self] event in
            await MainActor.run {
                self?.handleConnectionEvent(event)
            }
        }
    }

    private func handleConnectionEvent(_ event: ServerConnectionEvent) {
        switch event {
        case let .statusChanged(id, status, message):
            var rt = runtimes[id] ?? ServerRuntimeState()
            rt.status = status
            rt.statusMessage = message
            runtimes[id] = rt
            if status == .connected {
                syncSpectrumSubscriptions()
            }

        case let .serverHello(id, hello):
            var rt = runtimes[id] ?? ServerRuntimeState()
            rt.hello = hello
            runtimes[id] = rt

        case let .playerSnapshot(id, players, activeId):
            var rt = runtimes[id] ?? ServerRuntimeState()
            rt.players = players
            if !activeId.isEmpty {
                rt.selectedPlayerId = activeId
            }
            runtimes[id] = rt
            requestMissingArtwork(for: players, on: id)

        case let .playerUpdated(id, player):
            var rt = runtimes[id] ?? ServerRuntimeState()
            if let idx = rt.players.firstIndex(where: { $0.playerId == player.playerId }) {
                rt.players[idx] = player
            } else {
                rt.players.append(player)
            }
            if rt.selectedPlayerId == nil || player.playbackStatus == .playing {
                rt.selectedPlayerId = player.playerId
            }
            runtimes[id] = rt
            requestMissingArtwork(for: [player], on: id)

        case let .playerRemoved(id, playerId):
            var rt = runtimes[id] ?? ServerRuntimeState()
            rt.players.removeAll { $0.playerId == playerId }
            if rt.selectedPlayerId == playerId {
                rt.selectedPlayerId = rt.players.first?.playerId
            }
            runtimes[id] = rt

        case let .audioSnapshot(id, snapshot):
            var rt = runtimes[id] ?? ServerRuntimeState()
            rt.audio = snapshot
            runtimes[id] = rt

        case let .artReceived(id, hash, data):
            var rt = runtimes[id] ?? ServerRuntimeState()
            rt.artworkByHash[hash] = data
            runtimes[id] = rt

        case let .spectrumReceived(id, bands):
            var rt = runtimes[id] ?? ServerRuntimeState()
            rt.spectrumBands = bands
            runtimes[id] = rt

        case let .serverError(id, code, message):
            var rt = runtimes[id] ?? ServerRuntimeState()
            rt.statusMessage = "\(code): \(message)"
            runtimes[id] = rt
        }
    }

    private func requestMissingArtwork(for players: [PlayerState], on serverId: UUID) {
        guard let actor = connections[serverId] else { return }
        let cache = runtimes[serverId]?.artworkByHash ?? [:]
        for p in players {
            let hash = p.metadata.artHash
            if !hash.isEmpty && cache[hash] == nil {
                Task { await actor.requestArtwork(artHash: hash, maxDimension: 512) }
            }
        }
    }

    private func syncSpectrumSubscriptions() {
        let activeId = selectedServer?.id
        let wantsSpectrum = (isPopoverVisible && visualizerPreset != .off)
            || menuBarStyle == .miniVisualizer
        let bands = UInt32(visualizerBandCount)

        for (id, actor) in connections {
            let enable = wantsSpectrum && (id == activeId)
            Task {
                await actor.setSpectrumSubscription(enabled: enable, bandCount: bands, targetFps: 30)
            }
        }
    }

    private func startBonjour() {
        bonjour.start { [weak self] found in
            Task { @MainActor in
                self?.discoveredServers = found
            }
        }
    }

    private func observeSystemWake() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                for (_, actor) in self.connections {
                    Task { await actor.reconnectNow() }
                }
            }
        }
    }

    private func loadPreferences() {
        if let rawPreset = UserDefaults.standard.string(forKey: Self.visualizerPresetKey),
           let preset = VisualizerPreset(rawValue: rawPreset)
        {
            visualizerPreset = preset
        }
        if let rawTheme = UserDefaults.standard.string(forKey: Self.visualizerColorThemeKey),
           let theme = VisualizerColorTheme(rawValue: rawTheme)
        {
            visualizerColorTheme = theme
        }
        let savedBands = UserDefaults.standard.integer(forKey: Self.visualizerBandsKey)
        if savedBands >= 8 && savedBands <= 64 {
            visualizerBandCount = savedBands
        }
        if let rawStyle = UserDefaults.standard.string(forKey: Self.menuBarStyleKey),
           let style = MenuBarDisplayStyle(rawValue: rawStyle)
        {
            menuBarStyle = style
        }
    }

    private func loadServers() {
        guard let data = UserDefaults.standard.data(forKey: Self.serversDefaultsKey),
              let decoded = try? JSONDecoder().decode([ServerConfig].self, from: data)
        else { return }

        servers = decoded
        selectedServerId = decoded.first?.id
        for config in decoded {
            let actor = makeActor(for: config)
            connections[config.id] = actor
            runtimes[config.id] = ServerRuntimeState()
            if config.isPaired && config.autoConnect {
                Task { await actor.connect() }
            }
        }
    }

    private func persistServers() {
        guard let data = try? JSONEncoder().encode(servers) else { return }
        UserDefaults.standard.set(data, forKey: Self.serversDefaultsKey)
    }
}
