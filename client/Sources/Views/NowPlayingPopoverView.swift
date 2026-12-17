import AppKit
import SwiftUI

private struct PopoverContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 320
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

public struct NowPlayingPopoverView: View {
    @Bindable var state: AppState
    @Environment(\.openSettings) private var openSettings
    private let onOpenPreferences: (() -> Void)?
    private let onQuit: (() -> Void)?

    @State private var isDraggingScrubber = false
    @State private var scrubPositionFraction: Double = 0.0
    @State private var showAppMixer = false
    @State private var measuredContentHeight: CGFloat = 340
    @State private var isVisualizerHovered = false

    private let maxPopoverHeight: CGFloat = 560

    public init(
        state: AppState,
        onOpenPreferences: (() -> Void)? = nil,
        onQuit: (() -> Void)? = nil
    ) {
        self.state = state
        self.onOpenPreferences = onOpenPreferences
        self.onQuit = onQuit
    }

    public var body: some View {
        ScrollView(.vertical, showsIndicators: measuredContentHeight > maxPopoverHeight) {
            VStack(alignment: .leading, spacing: 12) {
                headerBar

                if let server = state.selectedServer {
                    serverConnectionBanner(for: server)
                }

                if let player = state.activePlayer {
                    nowPlayingSection(player: player)
                } else {
                    emptyStateSection
                }

                if state.visualizerPreset != .off && state.selectedRuntime.status == .connected {
                    visualizerSection
                }

                if !state.selectedRuntime.audio.sinks.isEmpty || state.selectedRuntime.status == .connected {
                    Divider()
                    systemAudioSection
                }
            }
            .padding(14)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: PopoverContentHeightKey.self, value: proxy.size.height)
                }
            )
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 356, height: min(max(measuredContentHeight, 180), maxPopoverHeight))
        .onPreferenceChange(PopoverContentHeightKey.self) { height in
            if abs(height - measuredContentHeight) > 1 {
                measuredContentHeight = height
            }
        }
        .onAppear {
            state.isPopoverVisible = true
        }
        .onDisappear {
            state.isPopoverVisible = false
        }
    }

    // MARK: - Header (Multi-Server & Multi-Player)

    private var headerBar: some View {
        HStack(spacing: 8) {
            if state.servers.isEmpty {
                Label("No Servers Paired", systemImage: "network.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor(state.selectedRuntime.status))
                        .frame(width: 7, height: 7)

                    Menu {
                        ForEach(state.servers) { server in
                            Button {
                                state.selectedServerId = server.id
                            } label: {
                                Label(
                                    server.name,
                                    systemImage: server.id == state.selectedServer?.id ? "checkmark" : server.symbolName
                                )
                            }
                        }
                    } label: {
                        Text(state.selectedServer?.name ?? "Server")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(.quaternary.opacity(0.65), in: Capsule())
            }

            // Player switcher if multiple players exist on the selected server
            let players = state.selectedRuntime.players
            if players.count > 1, let active = state.activePlayer {
                Menu {
                    ForEach(players) { p in
                        Button {
                            state.selectPlayer(p.playerId)
                        } label: {
                            Label(
                                p.identity,
                                systemImage: p.playerId == active.playerId ? "checkmark" : "music.note"
                            )
                        }
                    }
                } label: {
                    Text(active.identity)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            Spacer()

            if let server = state.selectedServer, state.selectedRuntime.status == .failed {
                HoverIconButton(
                    systemName: "arrow.clockwise",
                    size: 26,
                    fontSize: 12,
                    helpText: "Reconnect"
                ) {
                    state.reconnectServer(id: server.id)
                }
            }

            HoverIconButton(
                systemName: "gearshape",
                size: 26,
                fontSize: 13,
                helpText: "Preferences (⌘,)"
            ) {
                triggerOpenPreferences()
            }

            HoverIconButton(
                systemName: "power",
                size: 26,
                fontSize: 13,
                hoverTint: .red,
                helpText: "Quit Maxgus MPRIS (⌘Q)"
            ) {
                if let onQuit {
                    onQuit()
                } else {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    @ViewBuilder
    private func serverConnectionBanner(for server: ServerConfig) -> some View {
        let rt = state.selectedRuntime
        if !server.isPaired {
            HStack(spacing: 6) {
                Image(systemName: "lock.trianglebadge.exclamationmark")
                    .foregroundStyle(.orange)
                Text("Not paired yet. Open Preferences to pair.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(6)
            .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
        } else if rt.status == .connecting {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Connecting to \(server.host)…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        } else if rt.status == .failed, let msg = rt.statusMessage {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(msg)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
            }
        }
    }

    // MARK: - Now Playing & Scrubber

    private func nowPlayingSection(player: PlayerState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                artworkView
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(player.metadata.title)
                        .font(.headline)
                        .lineLimit(1)
                    Text(player.metadata.artistDisplay)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Text(player.identity)
                        if !player.metadata.album.isEmpty {
                            Text("·")
                            Text(player.metadata.album)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
            }

            // Drift-free interpolated progress scrubber
            if player.metadata.lengthUs > 0 {
                TimelineView(.periodic(from: .now, by: 0.25)) { context in
                    let nowMs = UInt64(context.date.timeIntervalSince1970 * 1000)
                    let liveUs = player.interpolatedPositionUs(at: nowMs)
                    let totalUs = max(player.metadata.lengthUs, 1)
                    let fraction = isDraggingScrubber
                        ? scrubPositionFraction
                        : min(max(Double(liveUs) / Double(totalUs), 0.0), 1.0)
                    let displayUs = isDraggingScrubber
                        ? Int64(scrubPositionFraction * Double(totalUs))
                        : liveUs

                    VStack(spacing: 3) {
                        Slider(
                            value: Binding(
                                get: { fraction },
                                set: { newVal in
                                    scrubPositionFraction = newVal
                                }
                            ),
                            in: 0...1,
                            onEditingChanged: { editing in
                                isDraggingScrubber = editing
                                if !editing {
                                    let targetUs = Int64(scrubPositionFraction * Double(totalUs))
                                    state.seek(toPositionUs: targetUs)
                                }
                            }
                        )
                        .controlSize(.mini)
                        .disabled(!player.capabilities.canSeek)

                        HStack {
                            Text(formatDurationMicroseconds(displayUs))
                            Spacer()
                            Text(formatDurationMicroseconds(player.metadata.lengthUs))
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                }
            }

            // Transport Controls
            HStack(spacing: 12) {
                HoverIconButton(
                    systemName: "shuffle",
                    size: 28,
                    fontSize: 12,
                    isActive: player.shuffle,
                    activeTint: .accentColor,
                    isDisabled: !player.capabilities.canControl,
                    helpText: player.shuffle ? "Shuffle: On" : "Shuffle: Off"
                ) {
                    state.toggleShuffle()
                }

                Spacer()

                HoverIconButton(
                    systemName: "backward.fill",
                    size: 34,
                    fontSize: 15,
                    isDisabled: !player.capabilities.canGoPrevious,
                    helpText: "Previous Track"
                ) {
                    state.previousTrack()
                }

                HoverPlayPauseButton(
                    isPlaying: player.playbackStatus == .playing,
                    isDisabled: !player.capabilities.canControl
                ) {
                    state.playPause()
                }

                HoverIconButton(
                    systemName: "forward.fill",
                    size: 34,
                    fontSize: 15,
                    isDisabled: !player.capabilities.canGoNext,
                    helpText: "Next Track"
                ) {
                    state.nextTrack()
                }

                Spacer()

                HoverIconButton(
                    systemName: player.loopStatus.sfSymbol,
                    size: 28,
                    fontSize: 12,
                    isActive: player.loopStatus != .none,
                    activeTint: .accentColor,
                    isDisabled: !player.capabilities.canControl,
                    helpText: "Loop: \(player.loopStatus.rawValue.capitalized)"
                ) {
                    state.cycleLoopStatus()
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - Visualizer with Quick Preset & Color Theme Switchers

    private var visualizerSection: some View {
        VStack(spacing: 6) {
            SpectrumCanvasView(
                bands: state.selectedRuntime.spectrumBands,
                preset: state.visualizerPreset,
                colorTheme: state.visualizerColorTheme,
                artworkData: state.activeArtworkData,
                height: 58
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.white.opacity(isVisualizerHovered ? 0.24 : 0.0), lineWidth: 1)
            )
            .scaleEffect(isVisualizerHovered ? 1.01 : 1.0)
            .animation(.easeOut(duration: 0.16), value: isVisualizerHovered)
            .contentShape(Rectangle())
            .onHover { hovering in
                isVisualizerHovered = hovering
            }
            .onTapGesture {
                state.cycleVisualizerPreset()
            }
            .help("Click to cycle visualizer style")

            HStack(spacing: 8) {
                Menu {
                    ForEach(VisualizerPreset.allCases) { preset in
                        Button {
                            state.visualizerPreset = preset
                        } label: {
                            Label(
                                preset.rawValue,
                                systemImage: preset == state.visualizerPreset ? "checkmark" : "waveform"
                            )
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "waveform")
                        Text(state.visualizerPreset.rawValue)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Spacer()

                Menu {
                    ForEach(VisualizerColorTheme.allCases) { theme in
                        Button {
                            state.visualizerColorTheme = theme
                        } label: {
                            Label(
                                theme.rawValue,
                                systemImage: theme == state.visualizerColorTheme ? "checkmark" : "paintpalette"
                            )
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "paintpalette.fill")
                        Text(state.visualizerColorTheme.rawValue)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .padding(.horizontal, 2)
        }
    }

    @ViewBuilder
    private var artworkView: some View {
        if let data = state.activeArtworkData, let nsImage = NSImage(data: data) {
            Image(nsImage: nsImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.quaternary)
                Image(systemName: "music.note")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var emptyStateSection: some View {
        VStack(spacing: 8) {
            Image(systemName: "hifispeaker.2")
                .font(.title2)
                .foregroundStyle(.secondary)
            if state.servers.isEmpty {
                Text("Open Preferences to discover and pair a remote Linux server.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Open Preferences") {
                    triggerOpenPreferences()
                }
                .controlSize(.small)
            } else {
                Text("No active MPRIS media players detected on this server.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    // MARK: - System Audio (Volume, Mute, Sink Picker, Scrollable App Mixer)

    private var systemAudioSection: some View {
        let sinks = state.selectedRuntime.audio.sinks
        let streams = state.selectedRuntime.audio.streams

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HoverIconButton(
                    systemName: volumeIcon(volume: state.defaultSink?.volume ?? 0.5, muted: state.defaultSink?.muted ?? false),
                    size: 26,
                    fontSize: 12,
                    isActive: state.defaultSink?.muted == true,
                    activeTint: .red,
                    hoverTint: state.defaultSink?.muted == true ? .red : .primary,
                    isDisabled: state.defaultSink == nil,
                    helpText: state.defaultSink?.muted == true ? "Unmute" : "Mute"
                ) {
                    state.toggleSystemMute()
                }

                Slider(
                    value: Binding(
                        get: { state.defaultSink?.volume ?? 0.5 },
                        set: { state.setSystemVolume($0) }
                    ),
                    in: 0...1.0
                )
                .controlSize(.small)
                .disabled(state.defaultSink == nil)

                Text("\(Int(((state.defaultSink?.volume ?? 0) * 100).rounded()))%")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 32, alignment: .trailing)
            }

            if !sinks.isEmpty {
                HStack(spacing: 6) {
                    Menu {
                        ForEach(sinks) { sink in
                            Button {
                                state.setDefaultSink(sink.sinkId)
                            } label: {
                                Label(
                                    sink.description,
                                    systemImage: sink.isDefault ? "checkmark" : sink.sfSymbolName
                                )
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: state.defaultSink?.sfSymbolName ?? "hifispeaker")
                                .foregroundStyle(.secondary)
                            Text(state.defaultSink?.description ?? "Select Output Sink")
                                .lineLimit(1)
                            Spacer()
                        }
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .menuStyle(.borderlessButton)

                    if !streams.isEmpty {
                        HoverIconButton(
                            systemName: "slider.horizontal.3",
                            size: 28,
                            fontSize: 13,
                            isActive: showAppMixer,
                            activeTint: .accentColor,
                            helpText: showAppMixer ? "Hide Per-Application Mixer" : "Show Per-Application Mixer (\(streams.count))"
                        ) {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                showAppMixer.toggle()
                            }
                        }
                    }
                }
            }

            if showAppMixer && !streams.isEmpty {
                let mixerHeight = min(CGFloat(streams.count) * 58.0, 190.0)
                ScrollView(.vertical, showsIndicators: streams.count > 3) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(streams) { stream in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(stream.appName)
                                        .font(.caption2.weight(.medium))
                                    if !stream.mediaName.isEmpty {
                                        Text("· \(stream.mediaName)")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Menu {
                                        ForEach(sinks) { sink in
                                            Button {
                                                state.moveStream(streamId: stream.streamId, toSinkId: sink.sinkId)
                                            } label: {
                                                Label(
                                                    sink.description,
                                                    systemImage: sink.sinkId == stream.sinkId ? "checkmark" : sink.sfSymbolName
                                                )
                                            }
                                        }
                                    } label: {
                                        Image(systemName: "arrow.triangle.branch")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    .menuStyle(.borderlessButton)
                                    .fixedSize()
                                    .help("Move stream to output sink")
                                }

                                HStack(spacing: 6) {
                                    HoverIconButton(
                                        systemName: stream.muted ? "speaker.slash.fill" : "speaker.wave.1.fill",
                                        size: 22,
                                        fontSize: 10,
                                        isActive: stream.muted,
                                        activeTint: .red,
                                        helpText: stream.muted ? "Unmute \(stream.appName)" : "Mute \(stream.appName)"
                                    ) {
                                        state.toggleStreamMute(streamId: stream.streamId)
                                    }

                                    Slider(
                                        value: Binding(
                                            get: { stream.volume },
                                            set: { state.setStreamVolume(streamId: stream.streamId, volume: $0) }
                                        ),
                                        in: 0...1.0
                                    )
                                    .controlSize(.mini)

                                    Text("\(Int((stream.volume * 100).rounded()))%")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 28, alignment: .trailing)
                                }
                            }
                            .padding(6)
                            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                    .padding(.trailing, streams.count > 3 ? 6 : 0)
                }
                .frame(height: mixerHeight)
            }
        }
    }

    private func triggerOpenPreferences() {
        if let onOpenPreferences {
            onOpenPreferences()
        } else {
            openSettings()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func statusColor(_ status: ConnectionStatus) -> Color {
        switch status {
        case .connected: return .green
        case .connecting, .pairing: return .orange
        case .failed: return .red
        case .disconnected: return .gray
        }
    }

    private func volumeIcon(volume: Double, muted: Bool) -> String {
        if muted || volume <= 0.001 { return "speaker.slash.fill" }
        if volume < 0.35 { return "speaker.wave.1.fill" }
        if volume < 0.7 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }
}

// MARK: - Tactile Hover & Press Control Buttons

private struct TactileButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.90

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1.0)
            .brightness(configuration.isPressed ? 0.06 : 0.0)
            .animation(.spring(response: 0.18, dampingFraction: 0.68), value: configuration.isPressed)
    }
}

private struct HoverIconButton: View {
    let systemName: String
    var size: CGFloat = 28
    var fontSize: CGFloat = 13
    var isActive: Bool = false
    var activeTint: Color = .accentColor
    var hoverTint: Color? = nil
    var isDisabled: Bool = false
    var helpText: String = ""
    let action: () -> Void

    @State private var isHovered = false

    private var iconColor: Color {
        if isDisabled {
            return Color.secondary.opacity(0.4)
        }
        if isHovered, let hoverTint {
            return hoverTint
        }
        if isActive {
            return activeTint
        }
        return isHovered ? Color.primary : Color.primary.opacity(0.78)
    }

    private var fillColor: Color {
        if isDisabled { return .clear }
        if isHovered {
            if let hoverTint, hoverTint != .primary {
                return hoverTint.opacity(0.20)
            }
            return isActive ? activeTint.opacity(0.26) : Color.white.opacity(0.14)
        }
        return isActive ? activeTint.opacity(0.14) : .clear
    }

    private var borderColor: Color {
        if isDisabled { return .clear }
        if isHovered {
            if let hoverTint, hoverTint != .primary {
                return hoverTint.opacity(0.45)
            }
            return isActive ? activeTint.opacity(0.45) : Color.white.opacity(0.22)
        }
        return isActive ? activeTint.opacity(0.25) : .clear
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(fillColor)
                    .overlay(
                        Circle()
                            .strokeBorder(borderColor, lineWidth: 0.85)
                    )

                Image(systemName: systemName)
                    .font(.system(size: fontSize, weight: .medium))
                    .foregroundStyle(iconColor)
            }
            .frame(width: size, height: size)
            .scaleEffect(isHovered && !isDisabled ? 1.09 : 1.0)
            .shadow(
                color: (isHovered && !isDisabled)
                    ? (isActive ? activeTint.opacity(0.35) : Color.white.opacity(0.15))
                    : .clear,
                radius: 6
            )
            .animation(.spring(response: 0.22, dampingFraction: 0.72), value: isHovered)
            .animation(.easeOut(duration: 0.16), value: isActive)
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.88))
        .disabled(isDisabled)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(helpText)
    }
}

private struct HoverPlayPauseButton: View {
    let isPlaying: Bool
    var isDisabled: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(
                        isDisabled
                            ? Color.white.opacity(0.25)
                            : (isHovered ? Color.white : Color.white.opacity(0.88))
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(
                                isHovered && !isDisabled ? Color.accentColor.opacity(0.55) : Color.white.opacity(0.25),
                                lineWidth: isHovered ? 1.5 : 0.75
                            )
                    )

                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(Color.black.opacity(isDisabled ? 0.45 : 0.88))
                    .offset(x: isPlaying ? 0 : 1.5)
                    .contentTransition(.symbolEffect(.replace))
            }
            .frame(width: 40, height: 40)
            .scaleEffect(isHovered && !isDisabled ? 1.10 : 1.0)
            .shadow(
                color: isHovered && !isDisabled
                    ? Color.accentColor.opacity(0.50)
                    : Color.black.opacity(0.25),
                radius: isHovered ? 10 : 4,
                y: isHovered ? 2 : 1
            )
            .animation(.spring(response: 0.22, dampingFraction: 0.68), value: isHovered)
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.91))
        .disabled(isDisabled)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(isPlaying ? "Pause" : "Play")
    }
}
