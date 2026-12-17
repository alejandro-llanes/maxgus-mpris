import AppKit
import Observation
import SwiftUI

/// Manages the macOS menu-bar `NSStatusItem` (left-click popover, right-click native context menu)
/// and the Preferences window for `LSUIElement` menu-bar execution.
@MainActor
public final class MenuBarController: NSObject, NSPopoverDelegate {
    public let appState: AppState

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var preferencesWindow: NSWindow?

    public init(appState: AppState) {
        self.appState = appState
        super.init()
    }

    public func start() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = item

        if let button = item.button {
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let hosting = NSHostingController(
            rootView: NowPlayingPopoverView(
                state: appState,
                onOpenPreferences: { [weak self] in
                    self?.openPreferencesWindow()
                },
                onQuit: {
                    NSApp.terminate(nil)
                }
            )
        )
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting

        updateStatusButtonAppearance()
        observeAppStateChanges()
    }

    // MARK: - Live Menu Bar Title / Icon Observation

    private func observeAppStateChanges() {
        withObservationTracking {
            _ = appState.menuBarStyle
            _ = appState.activePlayer?.playbackStatus
            _ = appState.activePlayer?.metadata.title
            _ = appState.activePlayer?.metadata.artists
            _ = appState.selectedServer?.id
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateStatusButtonAppearance()
                self.observeAppStateChanges()
            }
        }
    }

    private func updateStatusButtonAppearance() {
        guard let button = statusItem?.button else { return }

        let player = appState.activePlayer
        let isPlaying = player?.playbackStatus == .playing

        let symbolName: String
        switch appState.menuBarStyle {
        case .icon:
            symbolName = isPlaying ? "music.note.house.fill" : "music.note.house"
        case .ticker:
            symbolName = isPlaying ? "music.note" : "music.note.house"
        case .miniVisualizer:
            symbolName = isPlaying ? "waveform" : "music.note.house"
        }

        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Maxgus MPRIS")
        image?.isTemplate = true
        button.image = image
        button.imagePosition = .imageLeading

        if appState.menuBarStyle == .ticker, let player, isPlaying {
            let full = "\(player.metadata.artistDisplay) — \(player.metadata.title)"
            let truncated = full.count > 28 ? String(full.prefix(27)) + "…" : full
            button.title = " \(truncated)"
        } else {
            button.title = ""
        }
    }

    // MARK: - Left-Click Popover & Right-Click Context Menu

    @objc private func handleStatusItemClick(_ sender: AnyObject?) {
        guard let button = statusItem?.button else { return }

        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp
            || (event?.modifierFlags.contains(.control) == true)

        if isRightClick {
            if popover.isShown {
                popover.performClose(sender)
            }
            showContextMenu(from: button)
        } else {
            togglePopover(from: button)
        }
    }

    private func togglePopover(from button: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(nil)
            appState.isPopoverVisible = false
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            appState.isPopoverVisible = true
        }
    }

    public func popoverDidClose(_ notification: Notification) {
        appState.isPopoverVisible = false
    }

    private func showContextMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()
        menu.autoenablesItems = false

        // Track / Server summary header
        if let player = appState.activePlayer {
            let trackLabel = "\(player.metadata.title) — \(player.metadata.artistDisplay)"
            let headerItem = NSMenuItem(title: trackLabel, action: nil, keyEquivalent: "")
            headerItem.isEnabled = false
            menu.addItem(headerItem)

            if let serverName = appState.selectedServer?.name {
                let subItem = NSMenuItem(title: "\(player.identity) on \(serverName)", action: nil, keyEquivalent: "")
                subItem.isEnabled = false
                menu.addItem(subItem)
            }

            menu.addItem(.separator())

            let isPlaying = player.playbackStatus == .playing
            let playPauseItem = NSMenuItem(
                title: isPlaying ? "Pause" : "Play",
                action: #selector(menuPlayPause),
                keyEquivalent: ""
            )
            playPauseItem.target = self
            playPauseItem.image = NSImage(systemSymbolName: isPlaying ? "pause.fill" : "play.fill", accessibilityDescription: nil)
            playPauseItem.isEnabled = player.capabilities.canControl
            menu.addItem(playPauseItem)

            let nextItem = NSMenuItem(title: "Next Track", action: #selector(menuNextTrack), keyEquivalent: "")
            nextItem.target = self
            nextItem.image = NSImage(systemSymbolName: "forward.fill", accessibilityDescription: nil)
            nextItem.isEnabled = player.capabilities.canGoNext
            menu.addItem(nextItem)

            let prevItem = NSMenuItem(title: "Previous Track", action: #selector(menuPreviousTrack), keyEquivalent: "")
            prevItem.target = self
            prevItem.image = NSImage(systemSymbolName: "backward.fill", accessibilityDescription: nil)
            prevItem.isEnabled = player.capabilities.canGoPrevious
            menu.addItem(prevItem)

            menu.addItem(.separator())
        }

        if let sink = appState.defaultSink {
            let muteItem = NSMenuItem(
                title: sink.muted ? "Unmute \(sink.description)" : "Mute \(sink.description)",
                action: #selector(menuToggleMute),
                keyEquivalent: ""
            )
            muteItem.target = self
            muteItem.image = NSImage(
                systemSymbolName: sink.muted ? "speaker.wave.2.fill" : "speaker.slash.fill",
                accessibilityDescription: nil
            )
            menu.addItem(muteItem)
            menu.addItem(.separator())
        }

        let openPopoverItem = NSMenuItem(title: "Show Now Playing", action: #selector(menuShowPopover), keyEquivalent: "")
        openPopoverItem.target = self
        openPopoverItem.image = NSImage(systemSymbolName: "music.note.house", accessibilityDescription: nil)
        menu.addItem(openPopoverItem)

        let prefsItem = NSMenuItem(title: "Preferences…", action: #selector(menuOpenPreferences), keyEquivalent: ",")
        prefsItem.target = self
        prefsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(prefsItem)

        if !appState.servers.isEmpty {
            let reconnectItem = NSMenuItem(title: "Reconnect Servers", action: #selector(menuReconnectAll), keyEquivalent: "")
            reconnectItem.target = self
            reconnectItem.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
            menu.addItem(reconnectItem)
        }

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Maxgus MPRIS", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        quitItem.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        menu.addItem(quitItem)

        statusItem?.menu = menu
        button.performClick(nil)
        statusItem?.menu = nil
    }

    // MARK: - Context Menu Actions

    @objc private func menuPlayPause() {
        appState.playPause()
    }

    @objc private func menuNextTrack() {
        appState.nextTrack()
    }

    @objc private func menuPreviousTrack() {
        appState.previousTrack()
    }

    @objc private func menuToggleMute() {
        appState.toggleSystemMute()
    }

    @objc private func menuShowPopover() {
        guard let button = statusItem?.button else { return }
        if !popover.isShown {
            togglePopover(from: button)
        }
    }

    @objc private func menuOpenPreferences() {
        openPreferencesWindow()
    }

    @objc private func menuReconnectAll() {
        for server in appState.servers where server.isPaired {
            appState.reconnectServer(id: server.id)
        }
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }

    // MARK: - Preferences Window

    public func openPreferencesWindow() {
        if popover.isShown {
            popover.performClose(nil)
            appState.isPopoverVisible = false
        }

        if let existing = preferencesWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(rootView: PreferencesView(state: appState))
        let window = NSWindow(contentViewController: hosting)
        window.title = "Maxgus MPRIS Preferences"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()
        self.preferencesWindow = window

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
