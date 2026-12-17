import SwiftUI

@main
struct MaxgusMprisApp: App {
    @State private var appState = AppState()

    var body: some Scene {
        MenuBarExtra {
            NowPlayingPopoverView(state: appState)
        } label: {
            menuBarLabel
        }
        .menuBarExtraStyle(.window)

        Settings {
            PreferencesView(state: appState)
        }
    }

    @ViewBuilder
    private var menuBarLabel: some View {
        let isPlaying = appState.activePlayer?.playbackStatus == .playing
        switch appState.menuBarStyle {
        case .icon:
            Image(systemName: isPlaying ? "music.note.house.fill" : "music.note.house")
        case .ticker:
            HStack(spacing: 4) {
                Image(systemName: isPlaying ? "music.note" : "music.note.house")
                if let player = appState.activePlayer, isPlaying {
                    let ticker = "\(player.metadata.artistDisplay) — \(player.metadata.title)"
                    Text(ticker.count > 28 ? String(ticker.prefix(27)) + "…" : ticker)
                }
            }
        case .miniVisualizer:
            Image(systemName: isPlaying ? "waveform" : "music.note.house")
        }
    }
}
