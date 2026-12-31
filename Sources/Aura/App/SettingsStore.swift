import Foundation
import ServiceManagement
import Combine

enum VisualStyle: String, CaseIterable, Identifiable {
    case aurora = "Aurora"
    case albumBlur = "Album Blur"
    case minimal = "Minimal"

    var id: String { rawValue }
}

@MainActor
final class SettingsStore: ObservableObject {
    private enum Keys {
        static let visualStyle = "aura.visualStyle"
        static let miniModeEnabled = "aura.miniModeEnabled"
        static let allDisplaysEnabled = "aura.allDisplaysEnabled"
        static let openWhenMusicStarts = "aura.openWhenMusicStarts"
        static let screenSaverIdleMinutes = "aura.screenSaverIdleMinutes"
        static let screenSaverOnlyOnPowerAdapter = "aura.screenSaverOnlyOnPowerAdapter"
        static let miniPlayerOriginX = "aura.miniPlayerOriginX"
        static let miniPlayerOriginY = "aura.miniPlayerOriginY"
        static let hasMiniPlayerOrigin = "aura.hasMiniPlayerOrigin"
    }

    private let defaults: UserDefaults

    @Published var visualStyle: VisualStyle {
        didSet {
            defaults.set(visualStyle.rawValue, forKey: Keys.visualStyle)
        }
    }

    @Published var miniModeEnabled: Bool {
        didSet {
            defaults.set(miniModeEnabled, forKey: Keys.miniModeEnabled)
        }
    }

    // Never persisted between sessions: overlay always opens in default card view
    @Published var lyricsEnabled: Bool = false

    @Published var allDisplaysEnabled: Bool {
        didSet {
            defaults.set(allDisplaysEnabled, forKey: Keys.allDisplaysEnabled)
        }
    }

    @Published var openWhenMusicStarts: Bool {
        didSet {
            defaults.set(openWhenMusicStarts, forKey: Keys.openWhenMusicStarts)
        }
    }

    /// Idle threshold in minutes: 0 (Off), 1, 3, 5, 10
    @Published var screenSaverIdleMinutes: Int {
        didSet {
            defaults.set(screenSaverIdleMinutes, forKey: Keys.screenSaverIdleMinutes)
        }
    }

    @Published var screenSaverOnlyOnPowerAdapter: Bool {
        didSet {
            defaults.set(screenSaverOnlyOnPowerAdapter, forKey: Keys.screenSaverOnlyOnPowerAdapter)
        }
    }

    @Published var launchAtLogin: Bool

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let raw = defaults.string(forKey: Keys.visualStyle),
           let style = VisualStyle(rawValue: raw) {
            self.visualStyle = style
        } else {
            self.visualStyle = .aurora
        }
        self.miniModeEnabled = defaults.bool(forKey: Keys.miniModeEnabled)
        self.allDisplaysEnabled = defaults.bool(forKey: Keys.allDisplaysEnabled)
        self.openWhenMusicStarts = defaults.object(forKey: Keys.openWhenMusicStarts) == nil
            ? true
            : defaults.bool(forKey: Keys.openWhenMusicStarts)
        self.screenSaverIdleMinutes = defaults.object(forKey: Keys.screenSaverIdleMinutes) == nil
            ? 5
            : defaults.integer(forKey: Keys.screenSaverIdleMinutes)
        self.screenSaverOnlyOnPowerAdapter = defaults.object(forKey: Keys.screenSaverOnlyOnPowerAdapter) == nil
            ? true
            : defaults.bool(forKey: Keys.screenSaverOnlyOnPowerAdapter)
        self.launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func toggleLaunchAtLogin() {
        setLaunchAtLogin(!launchAtLogin)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                if SMAppService.mainApp.status == .enabled {
                    try SMAppService.mainApp.unregister()
                }
            }
            launchAtLogin = SMAppService.mainApp.status == .enabled
        } catch {
            NSLog("Aura: Failed to update Launch at Login: \(error.localizedDescription)")
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    func refreshLaunchAtLoginStatus() {
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    var savedMiniPlayerOrigin: CGPoint? {
        get {
            guard defaults.bool(forKey: Keys.hasMiniPlayerOrigin) else { return nil }
            return CGPoint(
                x: defaults.double(forKey: Keys.miniPlayerOriginX),
                y: defaults.double(forKey: Keys.miniPlayerOriginY)
            )
        }
        set {
            if let point = newValue {
                defaults.set(true, forKey: Keys.hasMiniPlayerOrigin)
                defaults.set(Double(point.x), forKey: Keys.miniPlayerOriginX)
                defaults.set(Double(point.y), forKey: Keys.miniPlayerOriginY)
            } else {
                defaults.set(false, forKey: Keys.hasMiniPlayerOrigin)
            }
        }
    }
}
