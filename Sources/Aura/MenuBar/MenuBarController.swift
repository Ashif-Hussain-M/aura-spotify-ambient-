import AppKit

@MainActor
final class MenuBarController: NSObject {
    private let statusItem: NSStatusItem
    private let spotify: SpotifyService
    private let settings: SettingsStore
    private let ambientController: AmbientWindowController
    private let miniController: MiniPlayerWindowController

    init(
        spotify: SpotifyService,
        settings: SettingsStore,
        ambientController: AmbientWindowController,
        miniController: MiniPlayerWindowController
    ) {
        self.spotify = spotify
        self.settings = settings
        self.ambientController = ambientController
        self.miniController = miniController
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        configureStatusButton()
    }

    private func configureStatusButton() {
        guard let button = statusItem.button else { return }
        if let image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Aura") {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
            let configured = image.withSymbolConfiguration(config) ?? image
            configured.isTemplate = true
            button.image = configured
        } else {
            button.title = "Aura"
        }
        button.toolTip = "Aura — Click to toggle Ambient (⌥Space) • Right-click for menu"
        button.target = self
        button.action = #selector(handleStatusButtonClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    @objc private func handleStatusButtonClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            ambientController.toggle()
            return
        }

        let isRightClick = event.type == .rightMouseUp || event.modifierFlags.contains(.control)
        if isRightClick {
            showContextMenu()
        } else {
            ambientController.toggle()
        }
    }

    private func showContextMenu() {
        settings.refreshLaunchAtLoginStatus()

        let menu = NSMenu()
        menu.autoenablesItems = false

        if spotify.automationPermissionDenied {
            let permItem = NSMenuItem(title: "Allow Spotify Access…", action: #selector(openAutomationSettingsAction), keyEquivalent: "")
            permItem.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Permission Required")
            permItem.target = self
            menu.addItem(permItem)
            menu.addItem(.separator())
        }

        let toggleTitle = ambientController.isVisible ? "Hide Ambient" : "Show Ambient"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(toggleAmbientAction), keyEquivalent: " ")
        toggleItem.keyEquivalentModifierMask = [.option]
        toggleItem.target = self
        menu.addItem(toggleItem)

        let miniItem = NSMenuItem(title: "Mini Mode", action: #selector(toggleMiniModeAction), keyEquivalent: "m")
        miniItem.keyEquivalentModifierMask = [.option]
        miniItem.state = settings.miniModeEnabled ? .on : .off
        miniItem.target = self
        menu.addItem(miniItem)

        let lyricsItem = NSMenuItem(title: "Kinetic Lyrics", action: #selector(toggleLyricsAction), keyEquivalent: "")
        lyricsItem.state = (ambientController.isVisible && settings.lyricsEnabled) ? .on : .off
        lyricsItem.isEnabled = ambientController.isVisible && !spotify.lyrics.kineticTimeline.isEmpty
        lyricsItem.target = self
        menu.addItem(lyricsItem)

        let allDisplaysItem = NSMenuItem(title: "All Displays", action: #selector(toggleAllDisplaysAction), keyEquivalent: "")
        allDisplaysItem.state = settings.allDisplaysEnabled ? .on : .off
        allDisplaysItem.target = self
        menu.addItem(allDisplaysItem)

        menu.addItem(.separator())

        let autoOpenItem = NSMenuItem(title: "Open when music starts", action: #selector(toggleOpenWhenMusicStartsAction), keyEquivalent: "")
        autoOpenItem.state = settings.openWhenMusicStarts ? .on : .off
        autoOpenItem.target = self
        menu.addItem(autoOpenItem)

        let saverParent = NSMenuItem(title: "Screen saver after idle", action: nil, keyEquivalent: "")
        let saverSubmenu = NSMenu()
        let options: [(String, Int)] = [
            ("Off", 0),
            ("1 min", 1),
            ("3 min", 3),
            ("5 min", 5),
            ("10 min", 10)
        ]
        for (label, minutes) in options {
            let item = NSMenuItem(title: label, action: #selector(selectScreenSaverIdleAction(_:)), keyEquivalent: "")
            item.tag = minutes
            item.state = (settings.screenSaverIdleMinutes == minutes) ? .on : .off
            item.target = self
            saverSubmenu.addItem(item)
        }
        saverParent.submenu = saverSubmenu
        menu.addItem(saverParent)

        let powerAdapterItem = NSMenuItem(title: "Only on power adapter", action: #selector(toggleOnlyOnPowerAdapterAction), keyEquivalent: "")
        powerAdapterItem.state = settings.screenSaverOnlyOnPowerAdapter ? .on : .off
        powerAdapterItem.target = self
        menu.addItem(powerAdapterItem)

        menu.addItem(.separator())

        let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLoginAction), keyEquivalent: "")
        loginItem.state = settings.launchAtLogin ? .on : .off
        loginItem.target = self
        menu.addItem(loginItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Aura", action: #selector(quitAction), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func openAutomationSettingsAction() {
        spotify.openAutomationSettings()
    }

    @objc private func toggleAmbientAction() {
        ambientController.toggle()
    }

    @objc private func toggleMiniModeAction() {
        settings.miniModeEnabled.toggle()
        miniController.setVisible(settings.miniModeEnabled)
    }

    @objc private func toggleLyricsAction() {
        ambientController.toggleLyricsMode()
    }

    @objc private func toggleAllDisplaysAction() {
        settings.allDisplaysEnabled.toggle()
    }

    @objc private func toggleOpenWhenMusicStartsAction() {
        settings.openWhenMusicStarts.toggle()
    }

    @objc private func selectScreenSaverIdleAction(_ sender: NSMenuItem) {
        settings.screenSaverIdleMinutes = sender.tag
    }

    @objc private func toggleOnlyOnPowerAdapterAction() {
        settings.screenSaverOnlyOnPowerAdapter.toggle()
    }

    @objc private func toggleLaunchAtLoginAction() {
        settings.toggleLaunchAtLogin()
    }

    @objc private func quitAction() {
        NSApp.terminate(nil)
    }
}
