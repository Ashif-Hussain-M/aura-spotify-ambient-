import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var settings: SettingsStore!
    private var powerMonitor: PowerMonitor!
    private var spotify: SpotifyService!
    private var ambientController: AmbientWindowController!
    private var autoCoordinator: AutoBehaviorCoordinator!
    private var miniController: MiniPlayerWindowController!
    private var menuBarController: MenuBarController!
    private var hotKeyManager: HotKeyManager!

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        settings = SettingsStore()
        powerMonitor = PowerMonitor()
        spotify = SpotifyService()
        ambientController = AmbientWindowController(
            spotify: spotify,
            settings: settings,
            powerMonitor: powerMonitor
        )
        autoCoordinator = AutoBehaviorCoordinator(
            spotify: spotify,
            settings: settings,
            powerMonitor: powerMonitor,
            ambientController: ambientController
        )
        miniController = MiniPlayerWindowController(
            spotify: spotify,
            settings: settings,
            onExpandAmbient: { [weak self] in
                self?.ambientController.show(mode: .manual)
            }
        )
        menuBarController = MenuBarController(
            spotify: spotify,
            settings: settings,
            ambientController: ambientController,
            miniController: miniController
        )
        hotKeyManager = HotKeyManager { [weak self] in
            self?.ambientController.toggle()
        }

        if settings.miniModeEnabled {
            miniController.show()
        }

        if CommandLine.arguments.contains("--show-ambient") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.ambientController.show(mode: .manual)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        ambientController?.hide(fadeDuration: 0.0, reason: .manual)
    }
}
