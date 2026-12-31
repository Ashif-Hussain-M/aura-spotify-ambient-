import AppKit
import Combine
import Foundation

@MainActor
final class AutoBehaviorCoordinator {
    struct Timings {
        var pauseRequiredForAutoOpen: TimeInterval = 3.0
        var autoOpenDelay: TimeInterval = 1.5
        var autoCloseOnPause: TimeInterval = 10.0
        var manualCooldownClearOnStop: TimeInterval = 10.0
        var idleCheckInterval: TimeInterval = 10.0
    }

    private let spotify: SpotifyService
    private let settings: SettingsStore
    private let powerMonitor: PowerMonitor
    private let ambientController: AmbientWindowController
    private let timings: Timings
    private let idleProvider: () -> TimeInterval

    private var cancellables = Set<AnyCancellable>()

    private var wasSpotifyRunning: Bool
    private var lastPlaybackState: PlaybackState
    private var pausedOrStoppedSince: Date?
    private var justLaunchedWindowUntil: Date?
    private var manualDismissCooldownActive: Bool = false

    private var autoOpenDelayTimer: Timer?
    private var autoCloseOnPauseTimer: Timer?
    private var cooldownClearTimer: Timer?
    private var idleCheckTimer: Timer?

    init(
        spotify: SpotifyService,
        settings: SettingsStore,
        powerMonitor: PowerMonitor,
        ambientController: AmbientWindowController,
        timings: Timings = Timings(),
        idleProvider: @escaping () -> TimeInterval = { SuppressionChecker.secondsSinceLastInput() }
    ) {
        self.spotify = spotify
        self.settings = settings
        self.powerMonitor = powerMonitor
        self.ambientController = ambientController
        self.timings = timings
        self.idleProvider = idleProvider

        self.wasSpotifyRunning = spotify.isSpotifyRunning
        self.lastPlaybackState = spotify.playbackState
        if !spotify.isSpotifyRunning || spotify.playbackState != .playing {
            self.pausedOrStoppedSince = Date()
        }

        setupCallbacks()
        setupObservers()
        updateIdleCheckTimer()
    }

    deinit {
        autoOpenDelayTimer?.invalidate()
        autoCloseOnPauseTimer?.invalidate()
        cooldownClearTimer?.invalidate()
        idleCheckTimer?.invalidate()
    }

    var isManualCooldownActive: Bool {
        manualDismissCooldownActive
    }

    private func setupCallbacks() {
        ambientController.onWillShow = { [weak self] _ in
            self?.cancelAutoOpenDelayTimer()
            self?.cancelAutoCloseTimer()
            self?.updateIdleCheckTimer()
        }

        ambientController.onDismissed = { [weak self] mode, reason in
            guard let self else { return }
            switch reason {
            case .manual, .autoInput:
                // Stay suppressed until music stops/pauses for 10+ seconds and then starts again
                self.manualDismissCooldownActive = true
                if !self.spotify.isSpotifyRunning || self.spotify.playbackState != .playing {
                    self.scheduleCooldownClearTimerIfNeeded()
                }
            case .screenSaverInput:
                // User woke from idle screen saver; do not re-trigger auto-open during continuous playback
                if mode == .screenSaver {
                    self.manualDismissCooldownActive = true
                    if !self.spotify.isSpotifyRunning || self.spotify.playbackState != .playing {
                        self.scheduleCooldownClearTimerIfNeeded()
                    }
                }
            case .pauseTimeout, .spotifyQuit, .systemSleep:
                break
            }
            self.updateIdleCheckTimer()
        }
    }

    private func setupObservers() {
        spotify.$isSpotifyRunning
            .combineLatest(spotify.$playbackState)
            .receive(on: RunLoop.main)
            .sink { [weak self] isRunning, state in
                self?.handleSpotifyStateChange(isRunning: isRunning, state: state)
            }
            .store(in: &cancellables)

        settings.$openWhenMusicStarts
            .receive(on: RunLoop.main)
            .sink { [weak self] enabled in
                if !enabled {
                    self?.cancelAutoOpenDelayTimer()
                }
            }
            .store(in: &cancellables)

        settings.$screenSaverIdleMinutes
            .combineLatest(settings.$screenSaverOnlyOnPowerAdapter)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in
                self?.updateIdleCheckTimer()
            }
            .store(in: &cancellables)

        powerMonitor.$isOnBattery
            .combineLatest(powerMonitor.$isSystemSleepingOrLocked)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in
                self?.updateIdleCheckTimer()
            }
            .store(in: &cancellables)

        ambientController.$isVisible
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateIdleCheckTimer()
            }
            .store(in: &cancellables)
    }

    private func handleSpotifyStateChange(isRunning: Bool, state: PlaybackState) {
        let prevRunning = wasSpotifyRunning
        let prevState = lastPlaybackState
        wasSpotifyRunning = isRunning
        lastPlaybackState = state

        // 1. Spotify quit
        if !isRunning {
            cancelAutoOpenDelayTimer()
            cancelAutoCloseTimer()
            cancelCooldownClearTimer()
            manualDismissCooldownActive = false
            pausedOrStoppedSince = Date()
            justLaunchedWindowUntil = nil

            if ambientController.isVisible && ambientController.launchMode != .manual {
                ambientController.hide(fadeDuration: 0.35, reason: .spotifyQuit)
            }
            updateIdleCheckTimer()
            return
        }

        // 2. Spotify just launched
        if !prevRunning && isRunning {
            justLaunchedWindowUntil = Date().addingTimeInterval(15.0)
            manualDismissCooldownActive = false
            if state != .playing {
                pausedOrStoppedSince = Date()
            }
        }

        // 3. Playback state transitions
        if state == .playing {
            // Resumed within 10s keeps auto-opened / screen-saver overlay open
            cancelAutoCloseTimer()
            cancelCooldownClearTimer()

            if prevState != .playing || (!prevRunning && isRunning) {
                let pausedEnough = pausedOrStoppedSince.map { Date().timeIntervalSince($0) >= timings.pauseRequiredForAutoOpen } ?? false
                let justLaunched = justLaunchedWindowUntil.map { Date() <= $0 } ?? false

                if settings.openWhenMusicStarts,
                   !manualDismissCooldownActive,
                   !ambientController.isVisible,
                   (pausedEnough || justLaunched) {
                    scheduleAutoOpenDelayTimer()
                }
            }

            // Track changes during continuous playback do nothing because prevState == .playing
            pausedOrStoppedSince = nil
            justLaunchedWindowUntil = nil
        } else {
            // Paused or stopped
            cancelAutoOpenDelayTimer()
            if prevState == .playing || pausedOrStoppedSince == nil {
                pausedOrStoppedSince = Date()
            }
            if manualDismissCooldownActive {
                scheduleCooldownClearTimerIfNeeded()
            }

            if ambientController.isVisible && ambientController.launchMode != .manual {
                scheduleAutoCloseTimerIfNeeded()
            }
        }

        updateIdleCheckTimer()
    }

    // MARK: - Auto-Open & Auto-Close Timers

    private func scheduleAutoOpenDelayTimer() {
        cancelAutoOpenDelayTimer()
        let timer = Timer.scheduledTimer(withTimeInterval: timings.autoOpenDelay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.autoOpenDelayTimer = nil
                guard self.settings.openWhenMusicStarts,
                      !self.manualDismissCooldownActive,
                      !self.ambientController.isVisible,
                      self.spotify.isSpotifyRunning,
                      self.spotify.playbackState == .playing else {
                    return
                }
                guard !SuppressionChecker.shouldSuppressAutoOpen(
                    isSystemSleepingOrLocked: self.powerMonitor.isSystemSleepingOrLocked
                ) else {
                    return
                }
                self.ambientController.show(mode: .autoMusic, fadeDuration: 0.40)
            }
        }
        timer.tolerance = min(0.2, timings.autoOpenDelay * 0.1)
        RunLoop.main.add(timer, forMode: .common)
        autoOpenDelayTimer = timer
    }

    private func cancelAutoOpenDelayTimer() {
        autoOpenDelayTimer?.invalidate()
        autoOpenDelayTimer = nil
    }

    private func scheduleAutoCloseTimerIfNeeded() {
        guard autoCloseOnPauseTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: timings.autoCloseOnPause, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.autoCloseOnPauseTimer = nil
                guard self.ambientController.isVisible,
                      self.ambientController.launchMode != .manual,
                      (!self.spotify.isSpotifyRunning || self.spotify.playbackState != .playing) else {
                    return
                }
                self.ambientController.hide(fadeDuration: 0.40, reason: .pauseTimeout)
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        autoCloseOnPauseTimer = timer
    }

    private func cancelAutoCloseTimer() {
        autoCloseOnPauseTimer?.invalidate()
        autoCloseOnPauseTimer = nil
    }

    private func scheduleCooldownClearTimerIfNeeded() {
        guard manualDismissCooldownActive, cooldownClearTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: timings.manualCooldownClearOnStop, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cooldownClearTimer = nil
                if !self.spotify.isSpotifyRunning || self.spotify.playbackState != .playing {
                    self.manualDismissCooldownActive = false
                }
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        cooldownClearTimer = timer
    }

    private func cancelCooldownClearTimer() {
        cooldownClearTimer?.invalidate()
        cooldownClearTimer = nil
    }

    // MARK: - Screen Saver After Idle (10s timer only when enabled & playing)

    private func updateIdleCheckTimer() {
        let shouldMonitorIdle = settings.screenSaverIdleMinutes > 0
            && spotify.isSpotifyRunning
            && spotify.playbackState == .playing
            && !ambientController.isVisible
            && (!settings.screenSaverOnlyOnPowerAdapter || !powerMonitor.isOnBattery)
            && !powerMonitor.isSystemSleepingOrLocked

        if shouldMonitorIdle {
            if idleCheckTimer == nil {
                let timer = Timer.scheduledTimer(withTimeInterval: timings.idleCheckInterval, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.checkIdleForScreenSaver()
                    }
                }
                timer.tolerance = 2.0
                RunLoop.main.add(timer, forMode: .common)
                idleCheckTimer = timer
            }
        } else {
            idleCheckTimer?.invalidate()
            idleCheckTimer = nil
        }
    }

    private func checkIdleForScreenSaver() {
        guard settings.screenSaverIdleMinutes > 0,
              spotify.isSpotifyRunning,
              spotify.playbackState == .playing,
              !ambientController.isVisible,
              (!settings.screenSaverOnlyOnPowerAdapter || !powerMonitor.isOnBattery),
              !powerMonitor.isSystemSleepingOrLocked else {
            updateIdleCheckTimer()
            return
        }

        let thresholdSeconds = TimeInterval(settings.screenSaverIdleMinutes * 60)
        let idleSeconds = idleProvider()
        guard idleSeconds >= thresholdSeconds else { return }

        guard !SuppressionChecker.shouldSuppressAutoOpen(
            isSystemSleepingOrLocked: powerMonitor.isSystemSleepingOrLocked
        ) else {
            return
        }

        ambientController.show(mode: .screenSaver, fadeDuration: 0.40)
    }
}
