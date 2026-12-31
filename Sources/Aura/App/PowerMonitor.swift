import AppKit
import Combine
import Foundation
import IOKit.ps

@MainActor
final class PowerMonitor: ObservableObject {
    @Published private(set) var isOnBattery: Bool = false
    @Published private(set) var isLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published private(set) var isSystemSleepingOrLocked: Bool = false

    var shouldReduceMotion: Bool {
        isOnBattery || isLowPowerMode
    }

    private var observers: [NSObjectProtocol] = []
    private var distObservers: [NSObjectProtocol] = []
    private var powerSourceRunLoopSource: CFRunLoopSource?

    init() {
        refreshPowerState()
        installObservers()
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        for obs in distObservers {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        if let src = powerSourceRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .defaultMode)
        }
    }

    func refreshPowerState() {
        isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        isOnBattery = Self.checkOnBattery()
    }

    private static func checkOnBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeRetainedValue() as String? else {
            return false
        }
        return type == kIOPSBatteryPowerValue
    }

    private func installObservers() {
        let lowPowerObs = NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPowerState()
            }
        }
        observers.append(lowPowerObs)

        let wsCenter = NSWorkspace.shared.notificationCenter
        let sleepNames: [Notification.Name] = [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.willSleepNotification
        ]
        for name in sleepNames {
            let obs = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isSystemSleepingOrLocked = true
                }
            }
            observers.append(obs)
        }

        let wakeNames: [Notification.Name] = [
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.didWakeNotification
        ]
        for name in wakeNames {
            let obs = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isSystemSleepingOrLocked = false
                }
            }
            observers.append(obs)
        }

        let dCenter = DistributedNotificationCenter.default()
        let lockObs = dCenter.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isSystemSleepingOrLocked = true
            }
        }
        let unlockObs = dCenter.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isSystemSleepingOrLocked = false
            }
        }
        distObservers.append(lockObs)
        distObservers.append(unlockObs)

        // Battery plug/unplug notifications via IOKit
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let monitor = Unmanaged<PowerMonitor>.fromOpaque(ctx).takeUnretainedValue()
            Task { @MainActor in
                monitor.refreshPowerState()
            }
        }, context)?.takeRetainedValue() {
            powerSourceRunLoopSource = src
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        }
    }
}
