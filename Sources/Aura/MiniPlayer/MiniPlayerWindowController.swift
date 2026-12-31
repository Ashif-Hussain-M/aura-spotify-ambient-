import AppKit
import SwiftUI

private final class FloatingMiniPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class MiniPlayerWindowController: NSObject, NSWindowDelegate {
    private let spotify: SpotifyService
    private let settings: SettingsStore
    private let onExpandAmbient: () -> Void

    private var panel: FloatingMiniPanel?
    private(set) var isVisible: Bool = false

    init(spotify: SpotifyService, settings: SettingsStore, onExpandAmbient: @escaping () -> Void) {
        self.spotify = spotify
        self.settings = settings
        self.onExpandAmbient = onExpandAmbient
        super.init()
    }

    func setVisible(_ visible: Bool) {
        if visible {
            show()
        } else {
            hide()
        }
    }

    func show() {
        guard !isVisible else { return }
        isVisible = true
        spotify.setConsumerVisibility(miniVisible: true)

        let panel = ensurePanel()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            panel.animator().alphaValue = 1.0
        }
    }

    func hide() {
        guard isVisible else { return }
        isVisible = false
        spotify.setConsumerVisibility(miniVisible: false)

        guard let panel else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.15
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isVisible else { return }
                self.panel?.orderOut(nil)
            }
        })
    }

    func windowDidMove(_ notification: Notification) {
        guard let panel else { return }
        settings.savedMiniPlayerOrigin = panel.frame.origin
    }

    private func ensurePanel() -> FloatingMiniPanel {
        if let existing = panel {
            return existing
        }

        let size = NSSize(width: 320, height: 108)
        let origin = resolvedInitialOrigin(for: size)
        let rect = NSRect(origin: origin, size: size)

        let newPanel = FloatingMiniPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = .floating
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = true
        newPanel.isMovableByWindowBackground = true
        newPanel.isReleasedWhenClosed = false
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        newPanel.delegate = self

        let view = MiniPlayerView(
            spotify: spotify,
            onExpandAmbient: { [weak self] in
                self?.onExpandAmbient()
            },
            onCloseMiniMode: { [weak self] in
                self?.settings.miniModeEnabled = false
                self?.hide()
            }
        )
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        newPanel.contentView = hosting
        self.panel = newPanel
        return newPanel
    }

    private func resolvedInitialOrigin(for size: NSSize) -> NSPoint {
        if let saved = settings.savedMiniPlayerOrigin {
            // Ensure saved origin is still on an attached screen
            let rect = NSRect(origin: saved, size: size)
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(rect) }) {
                return saved
            }
        }
        let frame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        return NSPoint(x: frame.maxX - size.width - 24, y: frame.minY + 24)
    }
}
