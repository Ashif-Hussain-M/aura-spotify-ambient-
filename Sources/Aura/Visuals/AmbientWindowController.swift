import AppKit
import Combine
import QuartzCore

enum OverlayLaunchMode: Equatable {
    case manual
    case autoMusic
    case screenSaver
}

enum OverlayDismissReason: Equatable {
    case manual
    case autoInput
    case screenSaverInput
    case pauseTimeout
    case spotifyQuit
    case systemSleep
}

private final class AmbientOverlayPanel: NSPanel {
    var allowsKeyFocus: Bool = true
    var onEscapePressed: (() -> Void)?
    var onToggleLyrics: (() -> Void)?
    var onAnyKeyInScreenSaver: (() -> Void)?

    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if let onAnyKeyInScreenSaver {
            onAnyKeyInScreenSaver()
            return
        }
        if event.keyCode == 53 { // Esc
            onEscapePressed?()
            return
        }
        if event.charactersIgnoringModifiers?.lowercased() == "l",
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            onToggleLyrics?()
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        onEscapePressed?()
    }
}

private final class AmbientRootContainerView: NSView {
    var onBackgroundMouseDown: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onBackgroundMouseDown?()
    }
}

@MainActor
final class AmbientWindowController: ObservableObject {
    @Published private(set) var isVisible: Bool = false
    @Published private(set) var launchMode: OverlayLaunchMode = .manual

    var onDismissed: ((OverlayLaunchMode, OverlayDismissReason) -> Void)?
    var onWillShow: ((OverlayLaunchMode) -> Void)?

    private let spotify: SpotifyService
    private let settings: SettingsStore
    private let powerMonitor: PowerMonitor

    @MainActor
    private final class WindowEntry: @unchecked Sendable {
        let window: AmbientOverlayPanel
        let rootView: AmbientRootContainerView
        let backgroundView: OverlayBackgroundView
        let clockView: OverlayClockView?
        let kineticView: KineticLyricsView?
        let fallbackView: FallbackPlayerView?
        let hoverMiniPlayer: HoverMiniPlayerView?
        let isPrimary: Bool
        var isShowingLyrics: Bool = false
        var transitionGeneration: Int = 0

        init(
            window: AmbientOverlayPanel,
            rootView: AmbientRootContainerView,
            backgroundView: OverlayBackgroundView,
            clockView: OverlayClockView?,
            kineticView: KineticLyricsView?,
            fallbackView: FallbackPlayerView?,
            hoverMiniPlayer: HoverMiniPlayerView?,
            isPrimary: Bool
        ) {
            self.window = window
            self.rootView = rootView
            self.backgroundView = backgroundView
            self.clockView = clockView
            self.kineticView = kineticView
            self.fallbackView = fallbackView
            self.hoverMiniPlayer = hoverMiniPlayer
            self.isPrimary = isPrimary
        }
    }

    private var entries: [WindowEntry] = []
    private var primaryDisplayID: CGDirectDisplayID?
    private weak var previousFrontmostApp: NSRunningApplication?

    private var observers: [NSObjectProtocol] = []
    private var stateCancellables = Set<AnyCancellable>()
    private var mouseMonitor: Any?
    private var keyMonitor: Any?
    private var cursorHideTimer: Timer?
    private var hoverHideTimer: Timer?
    private var autoInputPollTimer: Timer?
    private var autoShownAt: Date = .distantPast
    private var isCursorHidden: Bool = false
    private var isHoverMiniVisible: Bool = false
    private var isOccluded: Bool = false
    private var hideGeneration: Int = 0

    init(spotify: SpotifyService, settings: SettingsStore, powerMonitor: PowerMonitor? = nil) {
        self.spotify = spotify
        self.settings = settings
        self.powerMonitor = powerMonitor ?? PowerMonitor()

        let screenObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible else { return }
                self.rebuildWindows(animated: false, fadeDuration: 0.0)
                self.syncAllLayersAndTimers(forceResync: true, updateBackground: true, crossfadeBackground: false, animateModeSwap: false)
            }
        }
        observers.append(screenObs)

        setupObservers()
    }

    deinit {
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        cursorHideTimer?.invalidate()
        hoverHideTimer?.invalidate()
        autoInputPollTimer?.invalidate()
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if isCursorHidden { NSCursor.unhide() }
    }

    func toggle() {
        if isVisible {
            hide(fadeDuration: 0.18, reason: .manual)
        } else {
            show(mode: .manual, fadeDuration: 0.12)
        }
    }

    func show(mode: OverlayLaunchMode = .manual, fadeDuration: TimeInterval? = nil) {
        guard !isVisible else { return }
        hideGeneration += 1
        powerMonitor.refreshPowerState()

        // Always open on the default card view (never remember lyrics state across sessions)
        settings.lyricsEnabled = false
        launchMode = mode
        onWillShow?(mode)

        let front = NSWorkspace.shared.frontmostApplication
        if front?.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousFrontmostApp = front
        } else if mode == .autoMusic {
            previousFrontmostApp = nil
        }

        isVisible = true
        isOccluded = false
        isHoverMiniVisible = false
        autoShownAt = Date()
        spotify.setConsumerVisibility(ambientVisible: true)

        let mouseLocation = NSEvent.mouseLocation
        let targetScreen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        primaryDisplayID = targetScreen.flatMap { Self.displayID(for: $0) }

        let resolvedFade = fadeDuration ?? (mode == .manual ? 0.12 : 0.40)

        if mode != .autoMusic {
            NSApp.activate(ignoringOtherApps: true)
        }

        rebuildWindows(animated: true, fadeDuration: resolvedFade)
        installInteractionMonitors(for: mode)

        switch mode {
        case .manual:
            scheduleCursorHide()
        case .autoMusic:
            // Non-intrusive: do not hide cursor in user's active app; poll input after 2s grace
            startAutoInputMonitor(graceSeconds: 2.0, reason: .autoInput)
        case .screenSaver:
            // Hide cursor immediately and dismiss on any key/mouse input
            hideCursorIfNeeded()
            startAutoInputMonitor(graceSeconds: 0.5, reason: .screenSaverInput)
        }

        syncAllLayersAndTimers(forceResync: true, updateBackground: true, crossfadeBackground: false, animateModeSwap: false)
    }

    func hide(fadeDuration: TimeInterval = 0.18, reason: OverlayDismissReason = .manual) {
        guard isVisible else { return }
        let dismissedMode = launchMode
        isVisible = false
        settings.lyricsEnabled = false
        hideGeneration += 1
        let currentGen = hideGeneration

        spotify.setConsumerVisibility(ambientVisible: false)
        removeInteractionMonitors()
        unhideCursorIfNeeded()
        isHoverMiniVisible = false

        let closingEntries = entries
        for entry in closingEntries {
            entry.clockView?.setActive(false)
            entry.kineticView?.stopAllTimersAndAnimations()
            entry.fallbackView?.stopTimer()
            entry.hoverMiniPlayer?.setHoverVisible(false)
            entry.backgroundView.setMotionActive(false)
        }

        let appToRestore = (dismissedMode != .autoMusic) ? previousFrontmostApp : nil
        previousFrontmostApp = nil

        onDismissed?(dismissedMode, reason)

        if fadeDuration <= 0.01 {
            for entry in closingEntries {
                entry.backgroundView.releaseResources()
                entry.window.orderOut(nil)
                entry.window.contentView = nil
            }
            entries.removeAll()
            appToRestore?.activate()
            return
        }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = fadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            for entry in closingEntries {
                entry.window.animator().alphaValue = 0.0
            }
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.hideGeneration == currentGen, !self.isVisible else { return }
                for entry in closingEntries {
                    entry.backgroundView.releaseResources()
                    entry.window.orderOut(nil)
                    entry.window.contentView = nil
                }
                self.entries.removeAll()
                appToRestore?.activate()
            }
        })
    }

    /// Captures the primary AppKit/CALayer overlay window directly to PNG for visual verification.
    func capturePrimarySnapshotPNG(to url: URL) -> Bool {
        guard let primary = entries.first(where: { $0.isPrimary }) ?? entries.first else {
            return false
        }
        primary.rootView.layoutSubtreeIfNeeded()
        let size = primary.rootView.bounds.size
        guard size.width > 0, size.height > 0, let layer = primary.rootView.layer else {
            return false
        }

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width),
            pixelsHigh: Int(size.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else {
            return false
        }

        layer.render(in: ctx)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            return false
        }
        do {
            try png.write(to: url)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Observers & State Sync

    private func setupObservers() {
        Publishers.CombineLatest4(
            spotify.$currentPalette,
            spotify.$currentArtwork,
            spotify.$playbackState,
            spotify.$artworkMatchesCurrentTrack
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _, _, _ in
            guard let self, self.isVisible else { return }
            self.syncAllLayersAndTimers(forceResync: true, updateBackground: true, crossfadeBackground: true, animateModeSwap: false)
        }
        .store(in: &stateCancellables)

        spotify.lyrics.$content
            .receive(on: RunLoop.main)
            .sink { [weak self] content in
                guard let self, self.isVisible else { return }
                if self.settings.lyricsEnabled {
                    switch content {
                    case .notFound, .plain, .instrumental, .idle:
                        self.settings.lyricsEnabled = false
                    case .loading, .synced:
                        break
                    }
                }
                self.syncAllLayersAndTimers(forceResync: true, updateBackground: false, crossfadeBackground: false, animateModeSwap: true)
            }
            .store(in: &stateCancellables)

        spotify.$positionSyncSequence
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isVisible else { return }
                for entry in self.entries where entry.isPrimary && entry.isShowingLyrics {
                    entry.kineticView?.resyncNow()
                }
            }
            .store(in: &stateCancellables)

        settings.$lyricsEnabled
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isVisible else { return }
                self.syncAllLayersAndTimers(forceResync: true, updateBackground: false, crossfadeBackground: false, animateModeSwap: true)
            }
            .store(in: &stateCancellables)

        settings.$allDisplaysEnabled
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isVisible else { return }
                self.rebuildWindows(animated: false, fadeDuration: 0.0)
                self.syncAllLayersAndTimers(forceResync: true, updateBackground: true, crossfadeBackground: false, animateModeSwap: false)
            }
            .store(in: &stateCancellables)

        powerMonitor.$isOnBattery
            .combineLatest(powerMonitor.$isLowPowerMode, powerMonitor.$isSystemSleepingOrLocked)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, sleepingOrLocked in
                guard let self, self.isVisible else { return }
                if sleepingOrLocked && self.launchMode != .manual {
                    self.hide(fadeDuration: 0.0, reason: .systemSleep)
                    return
                }
                self.syncAllLayersAndTimers(forceResync: true, updateBackground: false, crossfadeBackground: false, animateModeSwap: false)
            }
            .store(in: &stateCancellables)
    }

    private func syncAllLayersAndTimers(
        forceResync: Bool,
        updateBackground: Bool,
        crossfadeBackground: Bool,
        animateModeSwap: Bool
    ) {
        let effectivelyActive = isVisible && !isOccluded && !powerMonitor.isSystemSleepingOrLocked
        let isPlaying = spotify.isSpotifyRunning && spotify.playbackState == .playing
        let shouldAnimateBackground = effectivelyActive && isPlaying && !powerMonitor.shouldReduceMotion

        let artworkKey: String?
        if let track = spotify.currentTrack, track.hasMeaningfulMetadata, spotify.isSpotifyRunning {
            if spotify.artworkMatchesCurrentTrack {
                artworkKey = track.artworkURL.isEmpty ? "noart-\(track.id)" : track.artworkURL
            } else {
                artworkKey = nil
            }
        } else {
            artworkKey = "idle"
        }

        let hasActiveTrack = spotify.isSpotifyRunning
            && (spotify.currentTrack?.hasMeaningfulMetadata ?? false)
            && spotify.playbackState != .stopped
        let hasSyncedLyrics = !spotify.lyrics.kineticTimeline.isEmpty
        let isTrackSupportedForLyrics = hasActiveTrack
            && !spotify.automationPermissionDenied
            && spotify.currentTrack?.kind != .ad
            && spotify.currentTrack?.kind != .local
        let isLyricsLoading = (spotify.lyrics.content == .loading)

        let wantLyricsMode = effectivelyActive
            && settings.lyricsEnabled
            && isTrackSupportedForLyrics
            && (hasSyncedLyrics || isLyricsLoading)

        for entry in entries {
            if updateBackground, let artworkKey {
                entry.backgroundView.updateContent(
                    artwork: spotify.currentArtwork,
                    palette: spotify.currentPalette,
                    artworkKey: artworkKey,
                    animatedCrossfade: crossfadeBackground
                )
            }
            entry.backgroundView.setMotionActive(shouldAnimateBackground)

            guard entry.isPrimary else { continue }
            entry.clockView?.setActive(effectivelyActive)

            let modeChanged = (wantLyricsMode != entry.isShowingLyrics)
            entry.isShowingLyrics = wantLyricsMode

            if wantLyricsMode {
                entry.fallbackView?.stopTimer()
                entry.kineticView?.update(
                    timeline: spotify.lyrics.kineticTimeline,
                    isVisible: effectivelyActive,
                    isPlaying: isPlaying,
                    forceResync: forceResync
                )
                entry.hoverMiniPlayer?.update(
                    track: spotify.currentTrack,
                    artwork: spotify.currentArtwork,
                    playbackState: spotify.playbackState
                )
                if !effectivelyActive {
                    hideHoverMiniPlayer(immediate: true)
                }
            } else {
                entry.kineticView?.stopAllTimersAndAnimations()
                hideHoverMiniPlayer(immediate: true)
                entry.fallbackView?.update(
                    isVisible: effectivelyActive,
                    isSpotifyRunning: spotify.isSpotifyRunning,
                    track: spotify.currentTrack,
                    artwork: spotify.currentArtwork,
                    playbackState: spotify.playbackState,
                    hasSyncedLyrics: isTrackSupportedForLyrics && hasSyncedLyrics,
                    isLyricsActive: false,
                    automationDenied: spotify.automationPermissionDenied
                )
            }

            if modeChanged {
                applyForegroundModeSwap(entry: entry, toLyrics: wantLyricsMode, animated: animateModeSwap)
            }
        }
    }

    private func applyForegroundModeSwap(entry: WindowEntry, toLyrics: Bool, animated: Bool) {
        entry.transitionGeneration += 1
        let gen = entry.transitionGeneration

        guard let kinetic = entry.kineticView, let fallback = entry.fallbackView else { return }

        if !animated {
            kinetic.layer?.removeAllAnimations()
            fallback.layer?.removeAllAnimations()
            fallback.layer?.transform = CATransform3DIdentity
            kinetic.alphaValue = toLyrics ? 1.0 : 0.0
            kinetic.isHidden = !toLyrics
            fallback.alphaValue = toLyrics ? 0.0 : 1.0
            fallback.isHidden = toLyrics
            return
        }

        let duration: CFTimeInterval = 0.30
        let timing = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        if toLyrics {
            kinetic.isHidden = false
            kinetic.alphaValue = 0.0

            if let fbLayer = fallback.layer {
                fbLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
                fbLayer.position = CGPoint(x: fallback.bounds.midX, y: fallback.bounds.midY)
                let scaleOut = CABasicAnimation(keyPath: "transform.scale")
                scaleOut.fromValue = 1.0
                scaleOut.toValue = 0.94
                scaleOut.duration = duration
                scaleOut.timingFunction = timing
                fbLayer.add(scaleOut, forKey: "swapScaleOut")
            }

            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = duration
                ctx.timingFunction = timing
                fallback.animator().alphaValue = 0.0
                kinetic.animator().alphaValue = 1.0
            }, completionHandler: { [weak entry] in
                Task { @MainActor in
                    guard let entry, entry.transitionGeneration == gen, entry.isShowingLyrics else { return }
                    fallback.isHidden = true
                    fallback.layer?.transform = CATransform3DIdentity
                }
            })
        } else {
            fallback.isHidden = false
            fallback.alphaValue = 0.0

            if let fbLayer = fallback.layer {
                fbLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
                fbLayer.position = CGPoint(x: fallback.bounds.midX, y: fallback.bounds.midY)
                let scaleIn = CABasicAnimation(keyPath: "transform.scale")
                scaleIn.fromValue = 0.95
                scaleIn.toValue = 1.0
                scaleIn.duration = duration
                scaleIn.timingFunction = timing
                fbLayer.add(scaleIn, forKey: "swapScaleIn")
            }

            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = duration
                ctx.timingFunction = timing
                kinetic.animator().alphaValue = 0.0
                fallback.animator().alphaValue = 1.0
            }, completionHandler: { [weak entry] in
                Task { @MainActor in
                    guard let entry, entry.transitionGeneration == gen, !entry.isShowingLyrics else { return }
                    kinetic.isHidden = true
                    kinetic.stopAllTimersAndAnimations()
                }
            })
        }
    }

    // MARK: - Window Creation

    private func rebuildWindows(animated: Bool, fadeDuration: TimeInterval) {
        for entry in entries {
            entry.clockView?.setActive(false)
            entry.kineticView?.stopAllTimersAndAnimations()
            entry.fallbackView?.stopTimer()
            entry.backgroundView.releaseResources()
            entry.window.orderOut(nil)
            entry.window.contentView = nil
        }
        entries.removeAll()

        let allScreens = NSScreen.screens
        guard !allScreens.isEmpty else { return }
        let primaryIndex = allScreens.firstIndex(where: { Self.displayID(for: $0) == primaryDisplayID }) ?? 0
        let targetScreens: [(screen: NSScreen, isPrimary: Bool)]
        if settings.allDisplaysEnabled {
            targetScreens = allScreens.enumerated().map { ($0.element, $0.offset == primaryIndex) }
        } else {
            targetScreens = [(allScreens[primaryIndex], true)]
        }

        let isAutoMusic = (launchMode == .autoMusic)
        let isScreenSaver = (launchMode == .screenSaver)

        for (screen, isPrimary) in targetScreens {
            let styleMask: NSWindow.StyleMask = isAutoMusic
                ? [.borderless, .nonactivatingPanel]
                : [.borderless]

            let window = AmbientOverlayPanel(
                contentRect: screen.frame,
                styleMask: styleMask,
                backing: .buffered,
                defer: false,
                screen: screen
            )
            window.setFrame(screen.frame, display: true)
            window.level = .screenSaver
            window.isOpaque = true
            window.backgroundColor = .black
            window.hasShadow = false
            window.allowsKeyFocus = !isAutoMusic
            window.ignoresMouseEvents = isAutoMusic
            window.acceptsMouseMovedEvents = !isAutoMusic
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            window.onEscapePressed = { [weak self] in self?.hide(fadeDuration: 0.18, reason: .manual) }
            window.onToggleLyrics = { [weak self] in self?.toggleLyricsMode() }
            if isScreenSaver {
                window.onAnyKeyInScreenSaver = { [weak self] in
                    self?.hide(fadeDuration: 0.18, reason: .screenSaverInput)
                }
            }

            let root = AmbientRootContainerView(frame: NSRect(origin: .zero, size: screen.frame.size))
            root.wantsLayer = true
            root.autoresizingMask = [.width, .height]
            root.onBackgroundMouseDown = { [weak self] in
                guard let self else { return }
                let reason: OverlayDismissReason = (self.launchMode == .screenSaver) ? .screenSaverInput : .manual
                self.hide(fadeDuration: 0.18, reason: reason)
            }

            let bgView = OverlayBackgroundView(frame: root.bounds)
            bgView.autoresizingMask = [.width, .height]
            root.addSubview(bgView)

            var clockView: OverlayClockView?
            var kineticView: KineticLyricsView?
            var fallbackView: FallbackPlayerView?
            var hoverMini: HoverMiniPlayerView?

            if isPrimary {
                let clock = OverlayClockView(frame: root.bounds)
                clock.autoresizingMask = [.width, .height]
                root.addSubview(clock)
                clockView = clock

                let kinetic = KineticLyricsView(frame: root.bounds)
                kinetic.autoresizingMask = [.width, .height]
                kinetic.configure { [weak self] in
                    self?.spotify.interpolatedElapsedTime() ?? 0
                }
                kinetic.alphaValue = 0.0
                kinetic.isHidden = true
                root.addSubview(kinetic)
                kineticView = kinetic

                let fallback = FallbackPlayerView(frame: root.bounds)
                fallback.autoresizingMask = [.width, .height]
                fallback.configure { [weak self] in
                    self?.spotify.interpolatedElapsedTime() ?? 0
                }
                fallback.onPrev = { [weak self] in self?.spotify.previousTrack() }
                fallback.onPlayPause = { [weak self] in self?.spotify.togglePlayPause() }
                fallback.onNext = { [weak self] in self?.spotify.nextTrack() }
                fallback.onSeek = { [weak self] target in self?.spotify.seek(to: target) }
                fallback.onToggleLyrics = { [weak self] in self?.toggleLyricsMode() }
                fallback.onOpenSpotify = { [weak self] in self?.spotify.openSpotify() }
                fallback.onOpenAutomationSettings = { [weak self] in self?.spotify.openAutomationSettings() }
                fallback.isHidden = false
                fallback.alphaValue = 1.0
                root.addSubview(fallback)
                fallbackView = fallback

                let miniW: CGFloat = min(400, max(310, root.bounds.width * 0.26))
                let miniH: CGFloat = 62
                let mini = HoverMiniPlayerView(frame: NSRect(
                    x: round((root.bounds.width - miniW) * 0.5),
                    y: 34,
                    width: miniW,
                    height: miniH
                ))
                mini.autoresizingMask = [.minXMargin, .maxXMargin, .maxYMargin]
                mini.configure(
                    positionProvider: { [weak self] in
                        self?.spotify.interpolatedElapsedTime() ?? 0
                    },
                    onPrev: { [weak self] in self?.spotify.previousTrack() },
                    onPlayPause: { [weak self] in self?.spotify.togglePlayPause() },
                    onNext: { [weak self] in self?.spotify.nextTrack() },
                    onSeek: { [weak self] target in self?.spotify.seek(to: target) },
                    onToggleLyrics: { [weak self] in self?.toggleLyricsMode() },
                    onActivity: { [weak self] in self?.scheduleHoverHide() }
                )
                mini.alphaValue = 0.0
                mini.isHidden = true
                root.addSubview(mini)
                hoverMini = mini
            }

            window.contentView = root
            window.alphaValue = animated ? 0.0 : 1.0

            let occObs = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                Task { @MainActor [weak self, weak window] in
                    guard let self, let window, self.isVisible else { return }
                    let nowOccluded = !window.occlusionState.contains(.visible)
                    if nowOccluded != self.isOccluded {
                        self.isOccluded = nowOccluded
                        self.syncAllLayersAndTimers(forceResync: true, updateBackground: false, crossfadeBackground: false, animateModeSwap: false)
                    }
                }
            }
            observers.append(occObs)

            if isPrimary && !isAutoMusic {
                window.makeKeyAndOrderFront(nil)
            } else {
                window.orderFrontRegardless()
            }

            entries.append(WindowEntry(
                window: window,
                rootView: root,
                backgroundView: bgView,
                clockView: clockView,
                kineticView: kineticView,
                fallbackView: fallbackView,
                hoverMiniPlayer: hoverMini,
                isPrimary: isPrimary
            ))
        }

        if animated && fadeDuration > 0.01 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = fadeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for entry in entries {
                    entry.window.animator().alphaValue = 1.0
                }
            }
        }
    }

    func toggleLyricsMode() {
        let hasActiveTrack = spotify.isSpotifyRunning
            && (spotify.currentTrack?.hasMeaningfulMetadata ?? false)
            && spotify.playbackState != .stopped
        let hasSynced = !spotify.lyrics.kineticTimeline.isEmpty
        if !settings.lyricsEnabled {
            guard hasActiveTrack && hasSynced else { return }
            settings.lyricsEnabled = true
        } else {
            settings.lyricsEnabled = false
        }
    }

    // MARK: - Interaction Monitors & Non-Intrusive Input Polling

    private func installInteractionMonitors(for mode: OverlayLaunchMode) {
        removeInteractionMonitors()

        switch mode {
        case .manual:
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
                self?.handleManualPointerActivity()
                return event
            }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
                if event.keyCode == 53 {
                    self?.hide(fadeDuration: 0.18, reason: .manual)
                    return nil
                }
                if event.charactersIgnoringModifiers?.lowercased() == "l",
                   event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
                    self?.toggleLyricsMode()
                    return nil
                }
                return event
            }

        case .screenSaver:
            // Dismiss immediately on any mouse move, click, scroll, or key press
            mouseMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
            ) { [weak self] event in
                if let self, Date().timeIntervalSince(self.autoShownAt) > 0.35 {
                    self.hide(fadeDuration: 0.18, reason: .screenSaverInput)
                }
                return event
            }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] _ in
                self?.hide(fadeDuration: 0.18, reason: .screenSaverInput)
                return nil
            }

        case .autoMusic:
            // Non-activating + ignoresMouseEvents=true: no local monitors needed; 1s CGEventSource poll handles dismiss
            break
        }
    }

    private func removeInteractionMonitors() {
        cursorHideTimer?.invalidate()
        cursorHideTimer = nil
        hoverHideTimer?.invalidate()
        hoverHideTimer = nil
        autoInputPollTimer?.invalidate()
        autoInputPollTimer = nil
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func startAutoInputMonitor(graceSeconds: TimeInterval, reason: OverlayDismissReason) {
        autoInputPollTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible else { return }
                let now = Date()
                let elapsed = now.timeIntervalSince(self.autoShownAt)
                guard elapsed >= graceSeconds else { return }
                let idle = SuppressionChecker.secondsSinceLastInput()
                let lastInputDate = now.addingTimeInterval(-idle)
                let graceEnd = self.autoShownAt.addingTimeInterval(graceSeconds)
                if lastInputDate > graceEnd && idle < 1.25 {
                    self.hide(fadeDuration: 0.20, reason: reason)
                }
            }
        }
        timer.tolerance = 0.15
        RunLoop.main.add(timer, forMode: .common)
        autoInputPollTimer = timer
    }

    private func handleManualPointerActivity() {
        unhideCursorIfNeeded()
        scheduleCursorHide()

        let inLyrics = entries.contains(where: { $0.isPrimary && $0.isShowingLyrics })
        if inLyrics {
            showHoverMiniPlayerIfNeeded()
            scheduleHoverHide()
        } else if let frame = primaryScreenFrame(), frame.width > 0, frame.height > 0 {
            let loc = NSEvent.mouseLocation
            let nx = max(-1.0, min(1.0, (loc.x - frame.midX) / (frame.width * 0.5)))
            let ny = max(-1.0, min(1.0, (loc.y - frame.midY) / (frame.height * 0.5)))
            for entry in entries where entry.isPrimary {
                entry.fallbackView?.setParallaxOffset(CGPoint(x: nx, y: ny))
            }
        }
    }

    private func showHoverMiniPlayerIfNeeded() {
        guard !isHoverMiniVisible else { return }
        isHoverMiniVisible = true
        for entry in entries where entry.isPrimary {
            guard let mini = entry.hoverMiniPlayer else { continue }
            mini.isHidden = false
            mini.setHoverVisible(true)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                mini.animator().alphaValue = 1.0
            }
        }
    }

    private func hideHoverMiniPlayer(immediate: Bool) {
        hoverHideTimer?.invalidate()
        hoverHideTimer = nil
        guard isHoverMiniVisible || immediate else { return }
        isHoverMiniVisible = false

        for entry in entries where entry.isPrimary {
            guard let mini = entry.hoverMiniPlayer else { continue }
            mini.setHoverVisible(false)
            if immediate {
                mini.alphaValue = 0.0
                mini.isHidden = true
            } else {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.30
                    mini.animator().alphaValue = 0.0
                }, completionHandler: { [weak self, weak mini] in
                    Task { @MainActor [weak self, weak mini] in
                        guard let self, !self.isHoverMiniVisible else { return }
                        mini?.isHidden = true
                    }
                })
            }
        }
    }

    private func scheduleHoverHide() {
        hoverHideTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hideHoverMiniPlayer(immediate: false)
            }
        }
        timer.tolerance = 0.25
        RunLoop.main.add(timer, forMode: .common)
        hoverHideTimer = timer
    }

    private func scheduleCursorHide() {
        cursorHideTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isVisible else { return }
                self.hideCursorIfNeeded()
            }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        cursorHideTimer = timer
    }

    private func hideCursorIfNeeded() {
        if !isCursorHidden {
            NSCursor.hide()
            isCursorHidden = true
        }
    }

    private func unhideCursorIfNeeded() {
        if isCursorHidden {
            NSCursor.unhide()
            isCursorHidden = false
        }
    }

    private func primaryScreenFrame() -> NSRect? {
        if let primaryDisplayID,
           let screen = NSScreen.screens.first(where: { Self.displayID(for: $0) == primaryDisplayID }) {
            return screen.frame
        }
        return NSScreen.screens.first?.frame
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
