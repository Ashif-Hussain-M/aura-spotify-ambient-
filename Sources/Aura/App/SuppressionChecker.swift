import AppKit
import CoreGraphics
import Foundation
import IOKit.pwr_mgt

enum SuppressionChecker {
    private static let anyInputEventType = CGEventType(rawValue: ~0)!

    static func secondsSinceLastInput() -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInputEventType)
    }

    static func isScreenLocked(cachedLockedFlag: Bool) -> Bool {
        if cachedLockedFlag { return true }
        if let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
           let locked = dict["CGSSessionScreenIsLocked"] as? Bool,
           locked {
            return true
        }
        return false
    }

    static func shouldSuppressAutoOpen(
        isSystemSleepingOrLocked: Bool,
        spotifyBundleID: String = "com.spotify.client"
    ) -> Bool {
        // 1. Screen locked or sleeping
        if isScreenLocked(cachedLockedFlag: isSystemSleepingOrLocked) {
            return true
        }

        // 2. Another app holding PreventUserIdleDisplaySleep / NoDisplaySleepAssertion (video call, video playback, screen recording, presentation)
        if hasOtherProcessDisplaySleepAssertion(spotifyBundleID: spotifyBundleID) {
            return true
        }

        // 3. Full-screen app in front and user is active
        if isFullscreenOtherAppActive(spotifyBundleID: spotifyBundleID) {
            return true
        }

        return false
    }

    private static func hasOtherProcessDisplaySleepAssertion(spotifyBundleID: String) -> Bool {
        var unmanaged: Unmanaged<CFDictionary>?
        let status = IOPMCopyAssertionsByProcess(&unmanaged)
        guard status == kIOReturnSuccess,
              let byPID = unmanaged?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else {
            return false
        }

        let ownBundleID = Bundle.main.bundleIdentifier
        let ownPID = ProcessInfo.processInfo.processIdentifier

        for (pidNum, assertions) in byPID {
            let pid = pidNum.int32Value
            if pid == ownPID { continue }

            let appBundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
            if appBundleID == spotifyBundleID || (ownBundleID != nil && appBundleID == ownBundleID) {
                continue
            }

            for item in assertions {
                let type = (item[kIOPMAssertionTypeKey as String] as? String) ?? ""
                let level = (item[kIOPMAssertionLevelKey as String] as? Int) ?? 255
                guard level > 0 else { continue }

                if type == "PreventUserIdleDisplaySleep" || type == "NoDisplaySleepAssertion" {
                    return true
                }
            }
        }
        return false
    }

    private static func isFullscreenOtherAppActive(spotifyBundleID: String) -> Bool {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else { return false }
        let ownBundleID = Bundle.main.bundleIdentifier
        if frontApp.bundleIdentifier == spotifyBundleID || (ownBundleID != nil && frontApp.bundleIdentifier == ownBundleID) {
            return false
        }
        // Only suppress when the user is actively interacting with that fullscreen app
        guard secondsSinceLastInput() < 30.0 else { return false }

        let frontPID = frontApp.processIdentifier
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }

        let screenSizes = NSScreen.screens.map { $0.frame.size }
        for info in windowList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? Int32,
                  ownerPID == frontPID,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }

            for screenSize in screenSizes {
                if bounds.width >= screenSize.width - 2 && bounds.height >= screenSize.height - 2 {
                    return true
                }
            }
        }
        return false
    }
}
