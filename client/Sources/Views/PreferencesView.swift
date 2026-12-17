import AppKit
import SwiftUI

public struct PreferencesView: View {
    @Bindable var state: AppState
    @State private var newServerName: String = ""
    @State private var newServerHost: String = ""
    @State private var newServerPort: String = "9876"
    @State private var showingPairingSheet: Bool = false
    @State private var launchAtLogin: Bool = false

    public init(state: AppState) {
        self.state = state
    }

    public var body: some View {
        TabView {
            serversTab
                .tabItem {
                    Label("Servers", systemImage: "server.rack")
                }

            appearanceTab
                .tabItem {
                    Label("Appearance", systemImage: "waveform")
                }

            generalTab
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }
        }
        .frame(width: 540, height: 450)
        .padding()
        .onAppear {
            launchAtLogin = state.launchAtLoginEnabled
        }
        .sheet(isPresented: $showingPairingSheet, onDismiss: {
            state.cancelPairing()
        }) {
            PairingWizardSheet(state: state) {
                showingPairingSheet = false
            }
        }
    }

    // MARK: - Servers Tab

    private var serversTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Paired & Configured Servers")
                .font(.headline)

            List {
                if state.servers.isEmpty {
                    Text("No servers added yet. Pick a discovered server below or enter a host/IP.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(state.servers) { server in
                    HStack(spacing: 10) {
                        Circle()
                            .fill(dotColor(state.status(for: server.id)))
                            .frame(width: 8, height: 8)
                        Image(systemName: server.symbolName)
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(server.name)
                                .font(.body.weight(.medium))
                            Text("\(server.host):\(server.port)\(server.isPaired ? " · Paired" : " · Unpaired")")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()

                        if !server.isPaired {
                            Button("Pair") {
                                beginPairing(name: server.name, host: server.host, port: server.port, existingId: server.id)
                            }
                            .controlSize(.small)
                        } else {
                            Button("Reconnect") {
                                state.reconnectServer(id: server.id)
                            }
                            .controlSize(.small)
                        }

                        Button(role: .destructive) {
                            state.removeServer(id: server.id)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("Remove & Unpair")
                    }
                }
            }
            .frame(minHeight: 110)

            // Auto-discovered Bonjour LAN servers
            if !state.discoveredServers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Discovered on Local Network (Bonjour)")
                        .font(.subheadline.weight(.medium))
                    ForEach(state.discoveredServers) { found in
                        HStack {
                            Image(systemName: "bonjour")
                                .foregroundStyle(.blue)
                            Text(found.name)
                            Text("(\(found.host):\(found.port))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Pair") {
                                beginPairing(name: found.name, host: found.host, port: found.port)
                            }
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }

            Divider()

            Text("Add Server Manually (LAN / Tailscale / WireGuard)")
                .font(.subheadline.weight(.medium))

            HStack {
                TextField("Nickname", text: $newServerName)
                TextField("Host or IP", text: $newServerHost)
                TextField("Port", text: $newServerPort)
                    .frame(width: 64)
                Button("Pair Server…") {
                    let port = UInt16(newServerPort) ?? 9876
                    let trimmedHost = newServerHost.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedHost.isEmpty else { return }
                    let name = newServerName.trimmingCharacters(in: .whitespacesAndNewlines)
                    beginPairing(name: name.isEmpty ? trimmedHost : name, host: trimmedHost, port: port)
                    newServerName = ""
                    newServerHost = ""
                }
                .buttonStyle(.borderedProminent)
                .disabled(newServerHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    // MARK: - Appearance Tab

    private var appearanceTab: some View {
        Form {
            Section("Menu Bar") {
                Picker("Display style", selection: $state.menuBarStyle) {
                    ForEach(MenuBarDisplayStyle.allCases) { style in
                        Text(style.rawValue).tag(style)
                    }
                }
            }

            Section("Audio Visualizer") {
                Picker("Visualization", selection: $state.visualizerPreset) {
                    ForEach(VisualizerPreset.allCases) { preset in
                        Text(preset.rawValue).tag(preset)
                    }
                }

                Picker("Color palette", selection: $state.visualizerColorTheme) {
                    ForEach(VisualizerColorTheme.allCases) { theme in
                        Text(theme.rawValue).tag(theme)
                    }
                }

                Picker("Frequency bands", selection: $state.visualizerBandCount) {
                    Text("16 bars").tag(16)
                    Text("24 bars").tag(24)
                    Text("32 bars").tag(32)
                }

                if state.visualizerPreset != .off {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                        let t = context.date.timeIntervalSinceReferenceDate
                        let count = state.visualizerBandCount
                        let sampleBands: [Double] = (0..<count).map { i in
                            let x = Double(i) / Double(max(count - 1, 1))
                            let envelope = 0.35 + 0.55 * sin(x * .pi)
                            let wave = 0.45
                                + 0.30 * sin(t * 3.2 + x * 6.0)
                                + 0.20 * cos(t * 5.1 - x * 10.0)
                            return min(max(wave * envelope, 0.08), 0.95)
                        }
                        SpectrumCanvasView(
                            bands: sampleBands,
                            preset: state.visualizerPreset,
                            colorTheme: state.visualizerColorTheme,
                            artworkData: state.activeArtworkData,
                            height: 54
                        )
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - General Tab

    private var generalTab: some View {
        Form {
            Section("Startup") {
                Toggle("Launch Maxgus MPRIS at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, enabled in
                        state.setLaunchAtLogin(enabled)
                    }
            }

            Section("Client Identity") {
                LabeledContent("Device Name", value: Host.current().localizedName ?? "Mac")
                LabeledContent("Transport Security", value: "TLS 1.3 + Mutual TLS (ECDSA P-256)")
            }
        }
        .formStyle(.grouped)
    }

    private func beginPairing(name: String, host: String, port: UInt16, existingId: UUID? = nil) {
        showingPairingSheet = true
        state.startPairing(name: name, host: host, port: port, existingServerId: existingId)
    }

    private func dotColor(_ status: ConnectionStatus) -> Color {
        switch status {
        case .connected: return .green
        case .connecting, .pairing: return .orange
        case .failed: return .red
        case .disconnected: return .gray
        }
    }
}

// MARK: - Guided SAS Pairing Wizard Sheet

private struct PairingWizardSheet: View {
    @Bindable var state: AppState
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield")
                .font(.system(size: 34))
                .foregroundStyle(.tint)

            Text("Pair Remote Server")
                .font(.title3.bold())

            switch state.pairingProgress {
            case .idle, .connecting:
                ProgressView("Establishing TLS 1.3 handshake…")
                    .padding(.vertical, 12)

            case let .awaitingApproval(requestId, sasCode, serverFP, _):
                VStack(spacing: 10) {
                    Text("Verify this 6-digit code matches `maxgus-mpris-ctl pair list` on your server:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Text(sasCode)
                        .font(.system(size: 36, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Run on server to approve:")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        HStack {
                            Text("maxgus-mpris-ctl pair approve \(requestId)")
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                            Spacer()
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(
                                    "maxgus-mpris-ctl pair approve \(requestId)",
                                    forType: .string
                                )
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                            .buttonStyle(.borderless)
                            .help("Copy approve command")
                        }
                        .padding(8)
                        .background(.black.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    }

                    Text("Server SHA-256: \(serverFP.prefix(35))…")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)

                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Waiting for approval…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

            case let .approved(deviceId, _):
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.green)
                    Text("Paired Successfully!")
                        .font(.headline)
                    Text("Assigned device ID: \(deviceId). Client certificate and pinned server fingerprint saved to Keychain.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

            case let .failed(message):
                VStack(spacing: 8) {
                    Image(systemName: "xmark.octagon.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.red)
                    Text("Pairing Failed")
                        .font(.headline)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }

            Spacer(minLength: 4)

            HStack {
                Spacer()
                Button(isDone ? "Done" : "Cancel") {
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 440, height: 340)
    }

    private var isDone: Bool {
        switch state.pairingProgress {
        case .approved, .failed: return true
        default: return false
        }
    }
}
