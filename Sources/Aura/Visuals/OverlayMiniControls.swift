import AppKit
import QuartzCore

// MARK: - Lightweight AppKit Scrubber Bar

@MainActor
final class OverlayScrubberView: NSView {
    private let trackLayer = CALayer()
    private let fillLayer = CALayer()
    private let knobLayer = CALayer()

    private var progress: Double = 0
    private var isEnabled: Bool = true
    private var isDragging: Bool = false
    private var isHovered: Bool = false
    private var trackingArea: NSTrackingArea?

    var onScrubChanged: ((Double) -> Void)?
    var onScrubEnded: ((Double) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        trackLayer.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
        fillLayer.backgroundColor = NSColor.white.withAlphaComponent(0.92).cgColor
        knobLayer.backgroundColor = NSColor.white.cgColor
        knobLayer.opacity = 0.0

        layer?.addSublayer(trackLayer)
        layer?.addSublayer(fillLayer)
        layer?.addSublayer(knobLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()
        layoutBar(animated: false)
    }

    func setProgress(_ value: Double, enabled: Bool) {
        guard !isDragging else { return }
        progress = min(1.0, max(0.0, value))
        isEnabled = enabled
        layoutBar(animated: false)
    }

    private func layoutBar(animated: Bool) {
        let h: CGFloat = (isHovered || isDragging) ? 5.0 : 3.5
        let w = max(1.0, bounds.width)
        let y = round((bounds.height - h) * 0.5)
        let fillW = max(h, w * CGFloat(progress))

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        trackLayer.frame = CGRect(x: 0, y: y, width: w, height: h)
        trackLayer.cornerRadius = h * 0.5

        fillLayer.frame = CGRect(x: 0, y: y, width: fillW, height: h)
        fillLayer.cornerRadius = h * 0.5

        let knobSize: CGFloat = 10
        let knobX = max(0, min(w - knobSize, w * CGFloat(progress) - knobSize * 0.5))
        knobLayer.frame = CGRect(x: knobX, y: (bounds.height - knobSize) * 0.5, width: knobSize, height: knobSize)
        knobLayer.cornerRadius = knobSize * 0.5
        knobLayer.opacity = (isEnabled && (isHovered || isDragging)) ? 1.0 : 0.0
        CATransaction.commit()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        layoutBar(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        layoutBar(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isDragging = true
        let ratio = ratioForEvent(event)
        progress = ratio
        layoutBar(animated: false)
        onScrubChanged?(ratio)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, isDragging else { return }
        let ratio = ratioForEvent(event)
        progress = ratio
        layoutBar(animated: false)
        onScrubChanged?(ratio)
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled, isDragging else { return }
        isDragging = false
        let ratio = ratioForEvent(event)
        progress = ratio
        layoutBar(animated: true)
        onScrubEnded?(ratio)
    }

    private func ratioForEvent(_ event: NSEvent) -> Double {
        let pt = convert(event.locationInWindow, from: nil)
        let w = max(1.0, bounds.width)
        return min(1.0, max(0.0, Double(pt.x / w)))
    }
}

// MARK: - Lightweight Icon Button

@MainActor
private final class OverlaySymbolButton: NSButton {
    init(symbolName: String, pointSize: CGFloat, target: AnyObject?, action: Selector?) {
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        wantsLayer = true
        self.target = target
        self.action = action
        setSymbol(symbolName, pointSize: pointSize)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSymbol(_ name: String, pointSize: CGFloat, alpha: CGFloat = 0.92, highlightedPill: Bool = false) {
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        if let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
            img.isTemplate = true
            image = img
        }
        contentTintColor = NSColor.white.withAlphaComponent(alpha)
        layer?.cornerRadius = min(bounds.width, bounds.height) * 0.5
        layer?.backgroundColor = highlightedPill ? NSColor.white.withAlphaComponent(0.22).cgColor : nil
    }
}

// MARK: - Hover Mini-Player (Kinetic Mode Bottom Bar, fades in on mouse move for 3s)

@MainActor
final class HoverMiniPlayerView: NSView {
    private let thumbView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let artistLabel = NSTextField(labelWithString: "")
    private let prevButton: OverlaySymbolButton
    private let playButton: OverlaySymbolButton
    private let nextButton: OverlaySymbolButton
    private let lyricsButton: OverlaySymbolButton
    private let scrubber = OverlayScrubberView()

    private var onPrev: (() -> Void)?
    private var onPlayPause: (() -> Void)?
    private var onNext: (() -> Void)?
    private var onSeek: ((TimeInterval) -> Void)?
    private var onToggleLyrics: (() -> Void)?
    private var onActivity: (() -> Void)?

    private var currentDuration: TimeInterval = 0
    private var progressTimer: Timer?
    private var positionProvider: () -> TimeInterval = { 0 }
    private var isPlaying: Bool = false

    override init(frame frameRect: NSRect) {
        self.prevButton = OverlaySymbolButton(symbolName: "backward.fill", pointSize: 12, target: nil, action: nil)
        self.playButton = OverlaySymbolButton(symbolName: "play.fill", pointSize: 15, target: nil, action: nil)
        self.nextButton = OverlaySymbolButton(symbolName: "forward.fill", pointSize: 12, target: nil, action: nil)
        self.lyricsButton = OverlaySymbolButton(symbolName: "quote.bubble.fill", pointSize: 12.5, target: nil, action: nil)
        super.init(frame: frameRect)

        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.backgroundColor = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.78).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        layer?.borderWidth = 1.0
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.42
        layer?.shadowRadius = 18
        layer?.shadowOffset = CGSize(width: 0, height: -6)

        setupSubviews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        progressTimer?.invalidate()
    }

    func configure(
        positionProvider: @escaping () -> TimeInterval,
        onPrev: @escaping () -> Void,
        onPlayPause: @escaping () -> Void,
        onNext: @escaping () -> Void,
        onSeek: @escaping (TimeInterval) -> Void,
        onToggleLyrics: @escaping () -> Void,
        onActivity: @escaping () -> Void
    ) {
        self.positionProvider = positionProvider
        self.onPrev = onPrev
        self.onPlayPause = onPlayPause
        self.onNext = onNext
        self.onSeek = onSeek
        self.onToggleLyrics = onToggleLyrics
        self.onActivity = onActivity

        scrubber.onScrubChanged = { [weak self] _ in
            self?.onActivity?()
        }
        scrubber.onScrubEnded = { [weak self] ratio in
            guard let self else { return }
            self.onActivity?()
            self.onSeek?(ratio * self.currentDuration)
        }
    }

    private func setupSubviews() {
        prevButton.target = self
        prevButton.action = #selector(prevAction)
        playButton.target = self
        playButton.action = #selector(playAction)
        nextButton.target = self
        nextButton.action = #selector(nextAction)
        lyricsButton.target = self
        lyricsButton.action = #selector(lyricsAction)
        lyricsButton.toolTip = "Return to Card View (L)"

        thumbView.wantsLayer = true
        thumbView.imageScaling = .scaleProportionallyUpOrDown
        thumbView.layer?.cornerRadius = 7
        thumbView.layer?.masksToBounds = true
        thumbView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor

        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.isBezeled = false
        titleLabel.drawsBackground = false
        titleLabel.isEditable = false
        titleLabel.isSelectable = false

        artistLabel.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        artistLabel.textColor = NSColor.white.withAlphaComponent(0.65)
        artistLabel.lineBreakMode = .byTruncatingTail
        artistLabel.maximumNumberOfLines = 1
        artistLabel.isBezeled = false
        artistLabel.drawsBackground = false
        artistLabel.isEditable = false
        artistLabel.isSelectable = false

        addSubview(thumbView)
        addSubview(titleLabel)
        addSubview(artistLabel)
        addSubview(prevButton)
        addSubview(playButton)
        addSubview(nextButton)
        addSubview(lyricsButton)
        addSubview(scrubber)
    }

    override func layout() {
        super.layout()
        let padX: CGFloat = 14
        let thumbSize: CGFloat = 34
        thumbView.frame = NSRect(x: padX, y: bounds.height - 10 - thumbSize, width: thumbSize, height: thumbSize)

        let controlsW: CGFloat = 118
        let textX = padX + thumbSize + 10
        let textW = max(60, bounds.width - textX - controlsW - padX - 8)
        titleLabel.frame = NSRect(x: textX, y: bounds.height - 25, width: textW, height: 16)
        artistLabel.frame = NSRect(x: textX, y: bounds.height - 40, width: textW, height: 14)

        let btnY = bounds.height - 38
        let rightX = bounds.width - padX
        lyricsButton.frame = NSRect(x: rightX - 26, y: btnY - 1, width: 26, height: 26)
        lyricsButton.setSymbol("quote.bubble.fill", pointSize: 12.5, alpha: 1.0, highlightedPill: true)
        nextButton.frame = NSRect(x: rightX - 54, y: btnY, width: 24, height: 24)
        playButton.frame = NSRect(x: rightX - 84, y: btnY - 2, width: 28, height: 28)
        prevButton.frame = NSRect(x: rightX - 110, y: btnY, width: 24, height: 24)

        scrubber.frame = NSRect(x: padX, y: 6, width: bounds.width - padX * 2, height: 12)
    }

    func update(track: TrackInfo?, artwork: NSImage?, playbackState: PlaybackState) {
        currentDuration = track?.duration ?? 0
        isPlaying = (playbackState == .playing)
        titleLabel.stringValue = track?.displayTitle ?? "Nothing Playing"
        artistLabel.stringValue = track?.shortArtist ?? "Spotify"
        thumbView.image = artwork
        playButton.setSymbol(isPlaying ? "pause.fill" : "play.fill", pointSize: 15)
        lyricsButton.setSymbol("quote.bubble.fill", pointSize: 12.5, alpha: 1.0, highlightedPill: true)
        refreshProgress()
        updateProgressTimer()
    }

    func setHoverVisible(_ visible: Bool) {
        if visible {
            refreshProgress()
        }
        updateProgressTimer(forceVisible: visible)
    }

    private func updateProgressTimer(forceVisible: Bool? = nil) {
        let showing = forceVisible ?? (!isHidden && alphaValue > 0.05)
        let shouldTick = showing && isPlaying && currentDuration > 0
        if shouldTick {
            if progressTimer == nil {
                let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.refreshProgress()
                    }
                }
                timer.tolerance = 0.2
                RunLoop.main.add(timer, forMode: .common)
                progressTimer = timer
            }
        } else {
            progressTimer?.invalidate()
            progressTimer = nil
        }
    }

    private func refreshProgress() {
        let pos = positionProvider()
        let ratio = currentDuration > 0 ? (pos / currentDuration) : 0
        scrubber.setProgress(ratio, enabled: currentDuration > 0)
    }

    override func mouseDown(with event: NSEvent) {
        onActivity?()
    }

    @objc private func prevAction() { onActivity?(); onPrev?() }
    @objc private func playAction() { onActivity?(); onPlayPause?() }
    @objc private func nextAction() { onActivity?(); onNext?() }
    @objc private func lyricsAction() { onActivity?(); onToggleLyrics?() }
}

// MARK: - Default Card + Glass Mini-Player View

@MainActor
final class FallbackPlayerView: NSView {
    private let cardContainer = NSView()
    private let cardImageView = NSImageView()
    private let cardFallbackGlyph = NSImageView()
    private let cardStatusLabel = NSTextField(labelWithString: "")
    private let openSpotifyButton = NSButton(title: "Open Spotify", target: nil, action: nil)
    private let permissionButton = NSButton(title: "Allow Spotify access", target: nil, action: nil)

    private let miniCard = NSView()
    private let miniThumb = NSImageView()
    private let miniTitle = NSTextField(labelWithString: "")
    private let miniArtist = NSTextField(labelWithString: "")
    private let elapsedLabel = NSTextField(labelWithString: "0:00")
    private let remainingLabel = NSTextField(labelWithString: "--:--")
    private let scrubber = OverlayScrubberView()
    private let prevButton: OverlaySymbolButton
    private let playButton: OverlaySymbolButton
    private let nextButton: OverlaySymbolButton
    private let lyricsButton: OverlaySymbolButton

    private var currentDuration: TimeInterval = 0
    private var isPlaying: Bool = false
    private var isActiveView: Bool = false
    private var hasSyncedLyrics: Bool = false
    private var isLyricsHighlighted: Bool = false
    private var progressTimer: Timer?
    private var positionProvider: () -> TimeInterval = { 0 }
    private var baseCardFrame: NSRect = .zero
    private var parallaxOffset: CGPoint = .zero

    var onPrev: (() -> Void)?
    var onPlayPause: (() -> Void)?
    var onNext: (() -> Void)?
    var onSeek: ((TimeInterval) -> Void)?
    var onToggleLyrics: (() -> Void)?
    var onOpenSpotify: (() -> Void)?
    var onOpenAutomationSettings: (() -> Void)?

    override init(frame frameRect: NSRect) {
        self.prevButton = OverlaySymbolButton(symbolName: "backward.fill", pointSize: 13, target: nil, action: nil)
        self.playButton = OverlaySymbolButton(symbolName: "play.fill", pointSize: 17, target: nil, action: nil)
        self.nextButton = OverlaySymbolButton(symbolName: "forward.fill", pointSize: 13, target: nil, action: nil)
        self.lyricsButton = OverlaySymbolButton(symbolName: "quote.bubble", pointSize: 13.5, target: nil, action: nil)
        super.init(frame: frameRect)
        wantsLayer = true
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        progressTimer?.invalidate()
    }

    func configure(positionProvider: @escaping () -> TimeInterval) {
        self.positionProvider = positionProvider
    }

    func setParallaxOffset(_ normalized: CGPoint) {
        parallaxOffset = normalized
        guard !isHidden, baseCardFrame.width > 0 else { return }
        let dx = normalized.x * 7.0
        let dy = normalized.y * 7.0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            cardContainer.animator().frame = baseCardFrame.offsetBy(dx: dx, dy: dy)
        }
    }

    private func setupViews() {
        cardContainer.wantsLayer = true
        cardContainer.layer?.cornerRadius = 20
        cardContainer.layer?.backgroundColor = NSColor(srgbRed: 0.12, green: 0.13, blue: 0.18, alpha: 0.85).cgColor
        cardContainer.layer?.borderColor = NSColor.white.withAlphaComponent(0.28).cgColor
        cardContainer.layer?.borderWidth = 1.0
        cardContainer.layer?.shadowColor = NSColor.black.cgColor
        cardContainer.layer?.shadowOpacity = 0.45
        cardContainer.layer?.shadowRadius = 26
        cardContainer.layer?.shadowOffset = CGSize(width: 0, height: -12)

        cardImageView.wantsLayer = true
        cardImageView.imageScaling = .scaleProportionallyUpOrDown
        cardImageView.layer?.cornerRadius = 20
        cardImageView.layer?.masksToBounds = true

        cardFallbackGlyph.wantsLayer = true
        let cfg = NSImage.SymbolConfiguration(pointSize: 44, weight: .ultraLight)
        cardFallbackGlyph.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        cardFallbackGlyph.contentTintColor = NSColor.white.withAlphaComponent(0.85)

        cardStatusLabel.alignment = .center
        cardStatusLabel.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        cardStatusLabel.textColor = NSColor.white.withAlphaComponent(0.84)
        cardStatusLabel.isBezeled = false
        cardStatusLabel.drawsBackground = false
        cardStatusLabel.isEditable = false
        cardStatusLabel.isSelectable = false

        openSpotifyButton.bezelStyle = .rounded
        openSpotifyButton.target = self
        openSpotifyButton.action = #selector(openSpotifyAction)

        permissionButton.bezelStyle = .rounded
        permissionButton.target = self
        permissionButton.action = #selector(openAutomationAction)

        cardContainer.addSubview(cardImageView)
        cardContainer.addSubview(cardFallbackGlyph)
        cardContainer.addSubview(cardStatusLabel)
        cardContainer.addSubview(openSpotifyButton)
        cardContainer.addSubview(permissionButton)
        addSubview(cardContainer)

        miniCard.wantsLayer = true
        miniCard.layer?.cornerRadius = 18
        miniCard.layer?.backgroundColor = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.72).cgColor
        miniCard.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        miniCard.layer?.borderWidth = 1.0
        miniCard.layer?.shadowColor = NSColor.black.cgColor
        miniCard.layer?.shadowOpacity = 0.36
        miniCard.layer?.shadowRadius = 20
        miniCard.layer?.shadowOffset = CGSize(width: 0, height: -8)

        miniThumb.wantsLayer = true
        miniThumb.imageScaling = .scaleProportionallyUpOrDown
        miniThumb.layer?.cornerRadius = 8
        miniThumb.layer?.masksToBounds = true
        miniThumb.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor

        miniTitle.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        miniTitle.textColor = NSColor.white.withAlphaComponent(0.95)
        miniTitle.lineBreakMode = .byTruncatingTail
        miniTitle.maximumNumberOfLines = 1
        miniTitle.isBezeled = false
        miniTitle.drawsBackground = false
        miniTitle.isEditable = false
        miniTitle.isSelectable = false

        miniArtist.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        miniArtist.textColor = NSColor.white.withAlphaComponent(0.68)
        miniArtist.lineBreakMode = .byTruncatingTail
        miniArtist.maximumNumberOfLines = 1
        miniArtist.isBezeled = false
        miniArtist.drawsBackground = false
        miniArtist.isEditable = false
        miniArtist.isSelectable = false

        for lbl in [elapsedLabel, remainingLabel] {
            lbl.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
            lbl.textColor = NSColor.white.withAlphaComponent(0.64)
            lbl.isBezeled = false
            lbl.drawsBackground = false
            lbl.isEditable = false
            lbl.isSelectable = false
        }
        remainingLabel.alignment = .right

        prevButton.target = self
        prevButton.action = #selector(prevAction)
        playButton.target = self
        playButton.action = #selector(playAction)
        nextButton.target = self
        nextButton.action = #selector(nextAction)
        lyricsButton.target = self
        lyricsButton.action = #selector(lyricsAction)
        lyricsButton.toolTip = "Toggle Kinetic Lyrics (L)"

        scrubber.onScrubChanged = { [weak self] ratio in
            guard let self else { return }
            self.updateTimeLabels(pos: ratio * self.currentDuration)
        }
        scrubber.onScrubEnded = { [weak self] ratio in
            guard let self else { return }
            self.onSeek?(ratio * self.currentDuration)
        }

        miniCard.addSubview(miniThumb)
        miniCard.addSubview(miniTitle)
        miniCard.addSubview(miniArtist)
        miniCard.addSubview(scrubber)
        miniCard.addSubview(elapsedLabel)
        miniCard.addSubview(remainingLabel)
        miniCard.addSubview(prevButton)
        miniCard.addSubview(playButton)
        miniCard.addSubview(nextButton)
        miniCard.addSubview(lyricsButton)
        addSubview(miniCard)
    }

    override func layout() {
        super.layout()
        let cardSize = min(280, max(180, round(bounds.height * 0.22)))
        let miniW = min(340, max(280, cardSize + 72))
        let miniH: CGFloat = 122
        let gap: CGFloat = 18

        let totalH = cardSize + gap + miniH
        let topY = round(bounds.height * 0.56 + totalH * 0.5) - 40
        let cardY = max(miniH + gap + 48, topY - cardSize)

        baseCardFrame = NSRect(x: round((bounds.width - cardSize) * 0.5), y: cardY, width: cardSize, height: cardSize)
        cardContainer.frame = baseCardFrame.offsetBy(dx: parallaxOffset.x * 7.0, dy: parallaxOffset.y * 7.0)
        cardImageView.frame = cardContainer.bounds
        cardFallbackGlyph.frame = NSRect(x: round((cardSize - 64) * 0.5), y: round(cardSize * 0.46), width: 64, height: 64)
        cardStatusLabel.frame = NSRect(x: 16, y: round(cardSize * 0.28), width: cardSize - 32, height: 22)
        openSpotifyButton.sizeToFit()
        openSpotifyButton.frame = NSRect(x: round((cardSize - openSpotifyButton.frame.width) * 0.5), y: 20, width: openSpotifyButton.frame.width, height: 28)
        permissionButton.sizeToFit()
        permissionButton.frame = NSRect(x: round((cardSize - permissionButton.frame.width) * 0.5), y: 20, width: permissionButton.frame.width, height: 28)

        let miniX = round((bounds.width - miniW) * 0.5)
        let miniY = cardY - gap - miniH
        miniCard.frame = NSRect(x: miniX, y: miniY, width: miniW, height: miniH)

        let padX: CGFloat = 16
        miniThumb.frame = NSRect(x: padX, y: miniH - 14 - 38, width: 38, height: 38)
        let textX = padX + 38 + 11
        let textW = miniW - textX - padX
        miniTitle.frame = NSRect(x: textX, y: miniH - 32, width: textW, height: 18)
        miniArtist.frame = NSRect(x: textX, y: miniH - 49, width: textW, height: 15)

        scrubber.frame = NSRect(x: padX, y: 52, width: miniW - padX * 2, height: 14)
        elapsedLabel.frame = NSRect(x: padX, y: 37, width: 60, height: 14)
        remainingLabel.frame = NSRect(x: miniW - padX - 60, y: 37, width: 60, height: 14)

        let btnY: CGFloat = 10
        let centerX = miniW * 0.5
        playButton.frame = NSRect(x: round(centerX - 16), y: btnY - 2, width: 32, height: 32)
        prevButton.frame = NSRect(x: round(centerX - 16 - 46), y: btnY, width: 28, height: 28)
        nextButton.frame = NSRect(x: round(centerX + 16 + 18), y: btnY, width: 28, height: 28)

        // Lyrics button on the right side of the mini-player controls
        lyricsButton.frame = NSRect(x: miniW - padX - 28, y: btnY, width: 28, height: 28)
        applyLyricsButtonAppearance()
    }

    func update(
        isVisible: Bool,
        isSpotifyRunning: Bool,
        track: TrackInfo?,
        artwork: NSImage?,
        playbackState: PlaybackState,
        hasSyncedLyrics: Bool,
        isLyricsActive: Bool,
        automationDenied: Bool
    ) {
        isActiveView = isVisible
        currentDuration = track?.duration ?? 0
        isPlaying = isSpotifyRunning && (playbackState == .playing)
        self.hasSyncedLyrics = hasSyncedLyrics
        self.isLyricsHighlighted = isLyricsActive

        let hasActiveTrack = isSpotifyRunning && track != nil && (track?.hasMeaningfulMetadata ?? false) && playbackState != .stopped

        cardImageView.isHidden = (artwork == nil || !hasActiveTrack)
        cardImageView.image = artwork
        cardFallbackGlyph.isHidden = !cardImageView.isHidden
        openSpotifyButton.isHidden = isSpotifyRunning
        permissionButton.isHidden = !automationDenied

        if automationDenied {
            cardStatusLabel.isHidden = false
            cardStatusLabel.stringValue = "Allow Spotify access"
        } else if !isSpotifyRunning {
            cardStatusLabel.isHidden = false
            cardStatusLabel.stringValue = "Spotify is not open"
        } else if !hasActiveTrack {
            cardStatusLabel.isHidden = false
            cardStatusLabel.stringValue = "Nothing playing"
        } else {
            cardStatusLabel.isHidden = true
        }

        miniCard.isHidden = !hasActiveTrack
        if let track, hasActiveTrack {
            miniTitle.stringValue = track.displayTitle
            miniArtist.stringValue = track.shortArtist
            miniThumb.image = artwork
            playButton.setSymbol(playbackState == .playing ? "pause.fill" : "play.fill", pointSize: 17)
            applyLyricsButtonAppearance()
            refreshProgress()
        }

        updateProgressTimer()
        needsLayout = true
    }

    private func applyLyricsButtonAppearance() {
        lyricsButton.isEnabled = hasSyncedLyrics
        if !hasSyncedLyrics {
            lyricsButton.setSymbol("quote.bubble", pointSize: 13.5, alpha: 0.28, highlightedPill: false)
            lyricsButton.toolTip = "No synced lyrics for this track"
        } else if isLyricsHighlighted {
            lyricsButton.setSymbol("quote.bubble.fill", pointSize: 13.5, alpha: 1.0, highlightedPill: true)
            lyricsButton.toolTip = "Hide Kinetic Lyrics (L)"
        } else {
            lyricsButton.setSymbol("quote.bubble", pointSize: 13.5, alpha: 0.88, highlightedPill: false)
            lyricsButton.toolTip = "Show Kinetic Lyrics (L)"
        }
    }

    func stopTimer() {
        isActiveView = false
        progressTimer?.invalidate()
        progressTimer = nil
    }

    private func updateProgressTimer() {
        let shouldTick = isActiveView && isPlaying && !miniCard.isHidden && currentDuration > 0
        if shouldTick {
            if progressTimer == nil {
                let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.refreshProgress()
                    }
                }
                timer.tolerance = 0.25
                RunLoop.main.add(timer, forMode: .common)
                progressTimer = timer
            }
        } else {
            progressTimer?.invalidate()
            progressTimer = nil
        }
    }

    private func refreshProgress() {
        let pos = positionProvider()
        let ratio = currentDuration > 0 ? (pos / currentDuration) : 0
        scrubber.setProgress(ratio, enabled: currentDuration > 0)
        updateTimeLabels(pos: pos)
    }

    private func updateTimeLabels(pos: TimeInterval) {
        let clamped = max(0, min(currentDuration, pos))
        elapsedLabel.stringValue = TrackInfo.formatDuration(clamped)
        if currentDuration > 0 {
            remainingLabel.stringValue = "-\(TrackInfo.formatDuration(max(0, currentDuration - clamped)))"
        } else {
            remainingLabel.stringValue = "--:--"
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if hit == self { return nil }
        return hit
    }

    @objc private func prevAction() { onPrev?() }
    @objc private func playAction() { onPlayPause?() }
    @objc private func nextAction() { onNext?() }
    @objc private func lyricsAction() { guard hasSyncedLyrics else { return }; onToggleLyrics?() }
    @objc private func openSpotifyAction() { onOpenSpotify?() }
    @objc private func openAutomationAction() { onOpenAutomationSettings?() }
}
