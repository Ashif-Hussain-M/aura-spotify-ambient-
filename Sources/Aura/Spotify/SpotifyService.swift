import AppKit
import Combine
import Foundation
import os

@MainActor
final class SpotifyService: ObservableObject {
    nonisolated static let spotifyBundleID = "com.spotify.client"
    private static let playbackNotificationName = Notification.Name("com.spotify.client.PlaybackStateChanged")
    private nonisolated static let logger = Logger(subsystem: "com.aura.nowplaying", category: "Spotify")

    @Published private(set) var isSpotifyRunning: Bool = false
    @Published private(set) var playbackState: PlaybackState = .stopped
    @Published private(set) var currentTrack: TrackInfo?
    @Published private(set) var elapsedTime: TimeInterval = 0
    @Published private(set) var currentArtwork: NSImage?
    @Published private(set) var currentPalette: ArtworkPalette = .idleAmbient
    @Published private(set) var artworkMatchesCurrentTrack: Bool = false
    @Published private(set) var trackChangeSequence: Int = 0
    @Published private(set) var positionSyncSequence: Int = 0
    @Published private(set) var automationPermissionDenied: Bool = false

    let lyrics = LyricsService()

    private var positionAnchorTime: TimeInterval = 0
    private var positionAnchorTimestamp: CFTimeInterval = CACurrentMediaTime()

    private var isAmbientVisible: Bool = false
    private var isMiniVisible: Bool = false
    private var positionTimer: Timer?
    private var lastArtworkURL: String = ""
    private var pendingArtworkTask: Task<Void, Never>?
    private var isPollingPosition: Bool = false
    private var lastSeekTimestamp: Date = .distantPast
    private var stateEpoch: Int = 0

    // Serial queue exclusively owns NSAppleScript instances (NSAppleScript is not thread-safe across threads)
    private let scriptQueue = DispatchQueue(label: "com.aura.spotify.applescript", qos: .userInitiated)
    private nonisolated(unsafe) var fullStateScript: NSAppleScript?
    private nonisolated(unsafe) var positionScript: NSAppleScript?

    private var distributedObserver: NSObjectProtocol?
    private var launchObserver: NSObjectProtocol?
    private var terminateObserver: NSObjectProtocol?

    init() {
        setupObservers()
        refreshInitialState()
    }

    deinit {
        positionTimer?.invalidate()
        if let distributedObserver {
            DistributedNotificationCenter.default().removeObserver(distributedObserver)
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        if let launchObserver { wsCenter.removeObserver(launchObserver) }
        if let terminateObserver { wsCenter.removeObserver(terminateObserver) }
    }

    var hasActiveConsumer: Bool {
        isAmbientVisible || isMiniVisible
    }

    func interpolatedElapsedTime(at now: CFTimeInterval = CACurrentMediaTime()) -> TimeInterval {
        let duration = currentTrack?.duration ?? 0
        guard isSpotifyRunning, playbackState == .playing else {
            return duration > 0 ? min(duration, max(0, positionAnchorTime)) : max(0, positionAnchorTime)
        }
        let delta = max(0, now - positionAnchorTimestamp)
        let predicted = positionAnchorTime + delta
        return duration > 0 ? min(duration, max(0, predicted)) : max(0, predicted)
    }

    private func setAnchoredPosition(_ position: TimeInterval) {
        let clamped = max(0, position)
        elapsedTime = clamped
        positionAnchorTime = clamped
        positionAnchorTimestamp = CACurrentMediaTime()
        positionSyncSequence += 1
    }

    func setConsumerVisibility(ambientVisible: Bool? = nil, miniVisible: Bool? = nil) {
        if let ambientVisible { isAmbientVisible = ambientVisible }
        if let miniVisible { isMiniVisible = miniVisible }

        if hasActiveConsumer && checkSpotifyRunning() {
            refreshFullStateFromAppleScript()
        }
        updatePositionPolling()
    }

    // MARK: - Playback Controls

    func togglePlayPause() {
        guard checkSpotifyRunning() else { return }
        // Freeze or resume anchor immediately so lyrics highlight freezes cleanly on pause
        if playbackState == .playing {
            setAnchoredPosition(interpolatedElapsedTime())
            playbackState = .paused
        } else if playbackState == .paused {
            positionAnchorTimestamp = CACurrentMediaTime()
            playbackState = .playing
        }
        updatePositionPolling()
        runControlScript("tell application id \"\(Self.spotifyBundleID)\" to playpause")
    }

    func nextTrack() {
        guard checkSpotifyRunning() else { return }
        stateEpoch += 1
        runControlScript("tell application id \"\(Self.spotifyBundleID)\" to next track")
    }

    func previousTrack() {
        guard checkSpotifyRunning() else { return }
        stateEpoch += 1
        runControlScript("tell application id \"\(Self.spotifyBundleID)\" to previous track")
    }

    func seek(to seconds: TimeInterval) {
        guard checkSpotifyRunning(), let track = currentTrack, track.duration > 0 else { return }
        let clamped = max(0, min(track.duration, seconds))
        setAnchoredPosition(clamped)
        lastSeekTimestamp = Date()
        let formatted = String(format: "%.3f", clamped)
        runControlScript("tell application id \"\(Self.spotifyBundleID)\" to set player position to \(formatted)")
        // Re-anchor once after Spotify finishes seeking its audio decoder (~250ms)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 260_000_000)
            self?.pollPositionOnly(forceReanchor: true)
        }
    }

    func openSpotify() {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.spotifyBundleID) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: config)
        }
    }

    func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Observers

    private func setupObservers() {
        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.playbackNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let userInfo = notification.userInfo
            Task { @MainActor [weak self] in
                self?.handlePlaybackNotification(userInfo: userInfo)
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        launchObserver = wsCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Self.spotifyBundleID else { return }
            Task { @MainActor [weak self] in
                self?.handleSpotifyLaunched()
            }
        }

        terminateObserver = wsCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Self.spotifyBundleID else { return }
            Task { @MainActor [weak self] in
                self?.handleSpotifyTerminated()
            }
        }
    }

    private func refreshInitialState() {
        isSpotifyRunning = checkSpotifyRunning()
        if isSpotifyRunning {
            refreshFullStateFromAppleScript()
        } else {
            applyIdleState()
        }
    }

    private func handleSpotifyLaunched() {
        isSpotifyRunning = true
        // Give Spotify a tiny moment to initialize its AppleScript bridge
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let self, self.checkSpotifyRunning() else { return }
            self.refreshFullStateFromAppleScript()
            self.updatePositionPolling()
        }
    }

    private func handleSpotifyTerminated() {
        stateEpoch += 1
        isSpotifyRunning = false
        applyIdleState()
        updatePositionPolling()
    }

    private func handlePlaybackNotification(userInfo: [AnyHashable: Any]?) {
        guard checkSpotifyRunning() else {
            handleSpotifyTerminated()
            return
        }
        stateEpoch += 1
        isSpotifyRunning = true

        if let userInfo {
            let notifState = (userInfo["Player State"] as? String) ?? "?"
            let notifName = (userInfo["Name"] as? String) ?? ""
            let notifArtist = (userInfo["Artist"] as? String) ?? ""
            let notifTrackID = (userInfo["Track ID"] as? String) ?? ""
            Self.logger.info("PlaybackStateChanged: state=\(notifState, privacy: .public) track=\(notifName, privacy: .public) artist=\(notifArtist, privacy: .public) id=\(notifTrackID, privacy: .public)")

            if let stateString = userInfo["Player State"] as? String {
                let nextState = PlaybackState(spotifyValue: stateString)
                if nextState != playbackState && nextState == .paused {
                    setAnchoredPosition(interpolatedElapsedTime())
                } else if nextState != playbackState && nextState == .playing {
                    positionAnchorTimestamp = CACurrentMediaTime()
                }
                playbackState = nextState
            }
            if let pos = userInfo["Playback Position"] as? Double {
                if Date().timeIntervalSince(lastSeekTimestamp) > 0.35 {
                    setAnchoredPosition(pos)
                }
            }
            if let name = userInfo["Name"] as? String, !name.isEmpty {
                let trackID = (userInfo["Track ID"] as? String) ?? currentTrack?.id ?? ""
                let artist = (userInfo["Artist"] as? String) ?? ""
                let album = (userInfo["Album"] as? String) ?? ""
                let rawDuration = (userInfo["Duration"] as? NSNumber)?.doubleValue ?? 0
                let durationSec = normalizeSpotifyDuration(rawDuration)

                let sameTrack = (currentTrack?.id == trackID && !trackID.isEmpty)
                    || (currentTrack?.name == name && currentTrack?.artist == artist)

                let artworkURL = sameTrack ? (currentTrack?.artworkURL ?? "") : ""
                let kind = TrackKind.classify(trackID: trackID, artworkURL: artworkURL, artist: artist, name: name)
                let quickTrack = TrackInfo(
                    id: trackID.isEmpty ? "\(name)|\(artist)" : trackID,
                    name: name,
                    artist: artist,
                    album: album,
                    artworkURL: artworkURL,
                    duration: durationSec > 0 ? durationSec : (currentTrack?.duration ?? 0),
                    kind: kind
                )
                if !sameTrack {
                    artworkMatchesCurrentTrack = false
                    currentTrack = quickTrack
                    trackChangeSequence += 1
                    lyrics.prefetch(for: quickTrack)
                    lyrics.updateTrack(quickTrack)
                } else {
                    currentTrack = quickTrack
                }
            } else if playbackState == .stopped {
                currentTrack = nil
                currentArtwork = nil
                artworkMatchesCurrentTrack = false
                lastArtworkURL = ""
                currentPalette = .idleAmbient
                lyrics.updateTrack(nil)
            }
        }

        updatePositionPolling()
        // Immediately fetch full metadata including artwork URL from Spotify
        refreshFullStateFromAppleScript()
    }

    // MARK: - AppleScript Queries

    private func checkSpotifyRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: Self.spotifyBundleID).isEmpty
    }

    private func refreshFullStateFromAppleScript() {
        guard checkSpotifyRunning() else {
            handleSpotifyTerminated()
            return
        }

        let requestEpoch = stateEpoch
        scriptQueue.async { [weak self] in
            guard let self else { return }
            let script = self.getOrCompileFullStateScript()
            var errorDict: NSDictionary?
            let descriptor = script.executeAndReturnError(&errorDict)

            if let errorDict {
                let errNum = (errorDict[NSAppleScript.errorNumber] as? Int) ?? 0
                let errMsg = (errorDict[NSAppleScript.errorMessage] as? String) ?? "unknown"
                Self.logger.error("AppleScript error \(errNum): \(errMsg, privacy: .public)")
                Task { @MainActor [weak self] in
                    if errNum == -1743 {
                        self?.automationPermissionDenied = true
                    }
                }
                return
            }

            let stateStr = descriptor.atIndex(1)?.stringValue ?? "stopped"
            let pos = descriptor.atIndex(2)?.doubleValue ?? 0
            let name = descriptor.atIndex(3)?.stringValue ?? ""
            let artist = descriptor.atIndex(4)?.stringValue ?? ""
            let album = descriptor.atIndex(5)?.stringValue ?? ""
            let artworkURL = descriptor.atIndex(6)?.stringValue ?? ""
            let rawDuration = descriptor.atIndex(7)?.doubleValue ?? 0
            let trackID = descriptor.atIndex(8)?.stringValue ?? ""
            Self.logger.info("AppleScript state=\(stateStr, privacy: .public) track=\(name, privacy: .public) artworkURL=\(artworkURL, privacy: .public)")

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.automationPermissionDenied = false
                // Discard stale snapshot if a newer track change or notification superseded it
                guard self.stateEpoch == requestEpoch else { return }
                guard self.checkSpotifyRunning() else {
                    self.handleSpotifyTerminated()
                    return
                }
                self.isSpotifyRunning = true
                self.applyFullSnapshot(
                    state: PlaybackState(spotifyValue: stateStr),
                    position: pos,
                    name: name,
                    artist: artist,
                    album: album,
                    artworkURL: artworkURL,
                    rawDuration: rawDuration,
                    trackID: trackID
                )
            }
        }
    }

    private func pollPositionOnly(forceReanchor: Bool = false) {
        guard hasActiveConsumer, playbackState == .playing, checkSpotifyRunning(), !isPollingPosition else {
            if !checkSpotifyRunning() {
                handleSpotifyTerminated()
            }
            return
        }
        isPollingPosition = true

        scriptQueue.async { [weak self] in
            guard let self else { return }
            let script = self.getOrCompilePositionScript()
            var errorDict: NSDictionary?
            let descriptor = script.executeAndReturnError(&errorDict)

            if let errorDict {
                let errNum = (errorDict[NSAppleScript.errorNumber] as? Int) ?? 0
                Task { @MainActor [weak self] in
                    self?.isPollingPosition = false
                    if errNum == -1743 {
                        self?.automationPermissionDenied = true
                    }
                }
                return
            }

            let stateStr = descriptor.atIndex(1)?.stringValue ?? "stopped"
            let pos = descriptor.atIndex(2)?.doubleValue ?? 0

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isPollingPosition = false
                let newState = PlaybackState(spotifyValue: stateStr)
                if newState != self.playbackState {
                    self.playbackState = newState
                    self.updatePositionPolling()
                    self.refreshFullStateFromAppleScript()
                    return
                }
                if forceReanchor || Date().timeIntervalSince(self.lastSeekTimestamp) > 0.35 {
                    let predicted = self.interpolatedElapsedTime()
                    // Re-anchor if forced after seek or if drift exceeds 120ms
                    if forceReanchor || abs(pos - predicted) > 0.12 {
                        self.setAnchoredPosition(pos)
                    } else {
                        self.elapsedTime = pos
                    }
                }
            }
        }
    }

    private func runControlScript(_ source: String) {
        scriptQueue.async { [weak self] in
            var errorDict: NSDictionary?
            let script = NSAppleScript(source: source)
            script?.executeAndReturnError(&errorDict)
            if let errorDict, let errNum = errorDict[NSAppleScript.errorNumber] as? Int, errNum == -1743 {
                Task { @MainActor [weak self] in
                    self?.automationPermissionDenied = true
                }
            }
        }
    }

    private nonisolated func getOrCompileFullStateScript() -> NSAppleScript {
        if let existing = fullStateScript { return existing }
        let source = """
        if application id "\(Self.spotifyBundleID)" is running then
            tell application id "\(Self.spotifyBundleID)"
                set pState to player state as string
                set pPos to player position
                try
                    set tName to name of current track
                    set tArtist to artist of current track
                    set tAlbum to album of current track
                    set tArt to artwork url of current track
                    set tDur to duration of current track
                    set tId to id of current track
                    return {pState, pPos, tName, tArtist, tAlbum, tArt, tDur, tId}
                on error
                    return {pState, pPos, "", "", "", "", 0, ""}
                end try
            end tell
        else
            return {"stopped", 0, "", "", "", "", 0, ""}
        end if
        """
        let script = NSAppleScript(source: source)!
        script.compileAndReturnError(nil)
        fullStateScript = script
        return script
    }

    private nonisolated func getOrCompilePositionScript() -> NSAppleScript {
        if let existing = positionScript { return existing }
        let source = """
        if application id "\(Self.spotifyBundleID)" is running then
            tell application id "\(Self.spotifyBundleID)"
                return {player state as string, player position}
            end tell
        else
            return {"stopped", 0}
        end if
        """
        let script = NSAppleScript(source: source)!
        script.compileAndReturnError(nil)
        positionScript = script
        return script
    }

    // MARK: - State Application & Artwork Loading

    private func applyIdleState() {
        playbackState = .stopped
        currentTrack = nil
        setAnchoredPosition(0)
        lastArtworkURL = ""
        pendingArtworkTask?.cancel()
        currentArtwork = nil
        artworkMatchesCurrentTrack = false
        currentPalette = .idleAmbient
        lyrics.updateTrack(nil)
    }

    private func applyFullSnapshot(
        state: PlaybackState,
        position: Double,
        name: String,
        artist: String,
        album: String,
        artworkURL: String,
        rawDuration: Double,
        trackID: String
    ) {
        playbackState = state
        if Date().timeIntervalSince(lastSeekTimestamp) > 0.35 {
            setAnchoredPosition(position)
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if state == .stopped && trimmedName.isEmpty {
            applyIdleState()
            updatePositionPolling()
            return
        }

        let duration = normalizeSpotifyDuration(rawDuration)
        let resolvedID = trackID.isEmpty ? "\(trimmedName)|\(artist)" : trackID
        let kind = TrackKind.classify(trackID: resolvedID, artworkURL: artworkURL, artist: artist, name: trimmedName)

        let newTrack = TrackInfo(
            id: resolvedID,
            name: trimmedName,
            artist: artist,
            album: album,
            artworkURL: artworkURL,
            duration: duration,
            kind: kind
        )

        let trackChanged = currentTrack?.id != newTrack.id || currentTrack?.name != newTrack.name
        currentTrack = newTrack
        if trackChanged {
            trackChangeSequence += 1
        }
        lyrics.prefetch(for: newTrack)
        lyrics.updateTrack(newTrack)

        loadArtworkIfNeeded(artworkURL: artworkURL, trackKind: kind)
        updatePositionPolling()
    }

    private func loadArtworkIfNeeded(artworkURL: String, trackKind: TrackKind) {
        if artworkURL.isEmpty || trackKind == .ad || trackKind == .local {
            pendingArtworkTask?.cancel()
            lastArtworkURL = ""
            currentArtwork = nil
            artworkMatchesCurrentTrack = true
            currentPalette = .defaultAmbient
            return
        }

        if artworkURL == lastArtworkURL && currentArtwork != nil {
            artworkMatchesCurrentTrack = true
            return
        }
        lastArtworkURL = artworkURL
        pendingArtworkTask?.cancel()

        pendingArtworkTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let hit = await ArtworkCache.shared.cachedInMemory(for: artworkURL) {
                guard !Task.isCancelled, self.lastArtworkURL == artworkURL else { return }
                self.currentArtwork = hit.0
                self.currentPalette = hit.1
                self.artworkMatchesCurrentTrack = true
                return
            }

            if let loaded = await ArtworkCache.shared.fetch(urlString: artworkURL) {
                guard !Task.isCancelled, self.lastArtworkURL == artworkURL else { return }
                self.currentArtwork = loaded.0
                self.currentPalette = loaded.1
                self.artworkMatchesCurrentTrack = true
            } else if !Task.isCancelled, self.lastArtworkURL == artworkURL {
                self.currentArtwork = nil
                self.currentPalette = .defaultAmbient
                self.artworkMatchesCurrentTrack = true
            }
        }
    }

    private func updatePositionPolling() {
        let shouldPoll = hasActiveConsumer && isSpotifyRunning && playbackState == .playing
        if shouldPoll {
            if positionTimer == nil {
                // Zero-polling architecture: only one lightweight 5.0s drift correction check while visible & playing
                let timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.pollPositionOnly()
                    }
                }
                timer.tolerance = 0.5
                RunLoop.main.add(timer, forMode: .common)
                positionTimer = timer
            }
        } else {
            positionTimer?.invalidate()
            positionTimer = nil
        }
    }

    private func normalizeSpotifyDuration(_ raw: Double) -> TimeInterval {
        guard raw > 0 else { return 0 }
        // Spotify AppleScript returns duration in milliseconds (e.g. 151500 for 2:31.5)
        // whereas some edge notifications or podcasts could theoretically be in seconds if < 1000.
        return raw > 1000 ? (raw / 1000.0) : raw
    }
}
