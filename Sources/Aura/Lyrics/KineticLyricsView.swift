import AppKit
import Foundation
import QuartzCore

@MainActor
final class KineticLyricsView: NSView {
    private enum Constants {
        static let leadSeconds: TimeInterval = 0.120
        static let fastWordThreshold: TimeInterval = 0.250
        static let enterDuration: TimeInterval = 0.220
        static let lineDrawDuration: TimeInterval = 0.190
        static let dimDuration: TimeInterval = 0.240
        static let fadeOutDuration: TimeInterval = 0.260

        static let maxPoolSize: Int = 28
        static let activeStarSize: CGFloat = 28.0
        static let inactiveStarScale: CGFloat = 0.44
        static let activeGlowSize: CGFloat = 78.0

        static let activeAccent = NSColor(srgbRed: 1.0, green: 0.44, blue: 0.24, alpha: 1.0).cgColor
        static let activeTextColor = NSColor(srgbRed: 1.0, green: 0.94, blue: 0.90, alpha: 1.0).cgColor
        static let visitedStarColor = NSColor(white: 1.0, alpha: 0.80).cgColor
        static let visitedTextColor = NSColor(white: 1.0, alpha: 0.55).cgColor
        static let edgeColor = NSColor(white: 1.0, alpha: 0.36).cgColor
        static let scrimColor = NSColor.clear.cgColor
    }

    private final class StarNode {
        let root = CALayer()
        let glowLayer = CALayer()
        let starLayer = CAShapeLayer()
        let labelLayer = CATextLayer()
        var wordIndex: Int = -1
        var point: CGPoint = .zero
        var labelAbove: Bool = false
        var baseFontSize: CGFloat = 34.0
        var activeScale: CGFloat = 1.0

        init(starPath: CGPath, glowImage: CGImage?, contentsScale: CGFloat) {
            root.masksToBounds = false
            root.isHidden = true
            root.opacity = 0

            glowLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            glowLayer.bounds = CGRect(x: 0, y: 0, width: Constants.activeGlowSize, height: Constants.activeGlowSize)
            glowLayer.contents = glowImage
            glowLayer.contentsGravity = .resizeAspect
            glowLayer.opacity = 0
            root.addSublayer(glowLayer)

            starLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            starLayer.bounds = CGRect(x: 0, y: 0, width: Constants.activeStarSize, height: Constants.activeStarSize)
            starLayer.path = starPath
            starLayer.fillColor = Constants.activeAccent
            starLayer.strokeColor = nil
            root.addSublayer(starLayer)

            labelLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            labelLayer.alignmentMode = .center
            labelLayer.truncationMode = .none
            labelLayer.isWrapped = false
            labelLayer.contentsScale = contentsScale
            labelLayer.foregroundColor = Constants.activeTextColor
            root.addSublayer(labelLayer)
        }

        func reset() {
            root.removeAllAnimations()
            glowLayer.removeAllAnimations()
            starLayer.removeAllAnimations()
            labelLayer.removeAllAnimations()
            root.isHidden = true
            root.opacity = 0
            glowLayer.opacity = 0
            starLayer.transform = CATransform3DIdentity
            labelLayer.transform = CATransform3DIdentity
            wordIndex = -1
        }
    }

    private let scrimLayer = CALayer()
    private let constellationLayer = CALayer()
    private let edgesContainer = CALayer()
    private let nodesContainer = CALayer()

    private let starPath: CGPath
    private let glowImage: CGImage?

    private var nodePool: [StarNode] = []
    private var edgePool: [CAShapeLayer] = []
    private var activeNodes: [StarNode] = []
    private var activeEdges: [CAShapeLayer] = []

    // Previous phrase anchor node for seamless cross-phrase handoff (matches reference)
    private var currentLinePositions: [CGPoint] = []
    private var currentLineIndex: Int = -1
    private var currentWordIndex: Int = -1
    private var lastRenderedState: KineticDisplayState = .gap
    private var lastLayoutSize: CGSize = .zero

    private var timeline: KineticTimeline = KineticTimeline(lines: [], lineEndTimes: [], flatWords: [])
    private var wordTimer: DispatchSourceTimer?
    private var isActiveAndVisible: Bool = false
    private var isPlaying: Bool = false
    private var positionProvider: () -> TimeInterval = { 0 }
    private var animationGeneration: UInt64 = 0

    override init(frame frameRect: NSRect) {
        self.starPath = Self.makeFourPointStarPath(size: Constants.activeStarSize)
        self.glowImage = Self.makeRadialGlowImage(size: 96)
        super.init(frame: frameRect)
        setupLayers()
    }

    required init?(coder: NSCoder) {
        self.starPath = Self.makeFourPointStarPath(size: Constants.activeStarSize)
        self.glowImage = Self.makeRadialGlowImage(size: 96)
        super.init(coder: coder)
        setupLayers()
    }

    private func setupLayers() {
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.backgroundColor = NSColor.clear.cgColor

        scrimLayer.backgroundColor = Constants.scrimColor
        scrimLayer.frame = bounds
        layer?.addSublayer(scrimLayer)

        constellationLayer.masksToBounds = false
        constellationLayer.frame = bounds
        layer?.addSublayer(constellationLayer)

        edgesContainer.masksToBounds = false
        edgesContainer.frame = bounds
        edgesContainer.zPosition = 1
        constellationLayer.addSublayer(edgesContainer)

        nodesContainer.masksToBounds = false
        nodesContainer.frame = bounds
        nodesContainer.zPosition = 2
        constellationLayer.addSublayer(nodesContainer)

        let scale = backingScale()
        for _ in 0..<Constants.maxPoolSize {
            let node = StarNode(starPath: starPath, glowImage: glowImage, contentsScale: scale)
            nodesContainer.addSublayer(node.root)
            nodePool.append(node)

            let edge = CAShapeLayer()
            edge.fillColor = nil
            edge.strokeColor = Constants.edgeColor
            edge.lineWidth = 1.15
            edge.lineCap = .round
            edge.isHidden = true
            edge.opacity = 0
            edgesContainer.addSublayer(edge)
            edgePool.append(edge)
        }
    }

    override func layout() {
        super.layout()
        let scale = backingScale()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrimLayer.frame = bounds
        constellationLayer.frame = bounds
        edgesContainer.frame = bounds
        nodesContainer.frame = bounds
        for node in nodePool {
            node.labelLayer.contentsScale = scale
        }
        CATransaction.commit()

        if abs(bounds.width - lastLayoutSize.width) > 2 || abs(bounds.height - lastLayoutSize.height) > 2 {
            lastLayoutSize = bounds.size
            if case .active = lastRenderedState {
                renderAtCurrentTime(animate: false, hardReset: true)
            }
        }
    }

    func configure(positionProvider: @escaping () -> TimeInterval) {
        self.positionProvider = positionProvider
    }

    func update(timeline: KineticTimeline, isVisible: Bool, isPlaying: Bool, forceResync: Bool = false) {
        let timelineChanged = (self.timeline != timeline)
        let visibilityRestored = (!self.isActiveAndVisible && isVisible)
        let becamePaused = (self.isPlaying && !isPlaying)

        self.timeline = timeline
        self.isActiveAndVisible = isVisible
        self.isPlaying = isPlaying

        if timelineChanged {
            clearConstellation()
        }

        guard isVisible, bounds.width > 20, bounds.height > 20, !timeline.isEmpty else {
            cancelTimer()
            if !isVisible {
                clearConstellation()
            } else {
                freezeAnimations()
            }
            return
        }

        if becamePaused && !timelineChanged {
            cancelTimer()
            freezeAnimations()
            return
        }

        if timelineChanged || forceResync || visibilityRestored {
            let hardReset = timelineChanged || visibilityRestored || (forceResync && isSeekJump())
            renderAtCurrentTime(animate: !hardReset && isPlaying, hardReset: hardReset)
        } else {
            scheduleNextWordTimer()
        }
    }

    func resyncNow() {
        guard isActiveAndVisible else { return }
        let hardReset = isSeekJump()
        renderAtCurrentTime(animate: !hardReset && isPlaying, hardReset: hardReset)
    }

    func stopAllTimersAndAnimations() {
        cancelTimer()
        animationGeneration &+= 1
        freezeAnimations()
        if isHidden || !isActiveAndVisible {
            clearConstellation()
        }
    }

    // MARK: - Scheduling & State Synchronization

    private func cancelTimer() {
        wordTimer?.cancel()
        wordTimer = nil
    }

    private func currentWord(in state: KineticDisplayState) -> KineticWord? {
        guard case let .active(_, wordIndex, wordsInLine) = state,
              wordIndex >= 0, wordIndex < wordsInLine.count else {
            return nil
        }
        return wordsInLine[wordIndex]
    }

    private func isSeekJump() -> Bool {
        let pos = positionProvider()
        let (targetState, _) = LRCParser.kineticState(
            in: timeline,
            at: pos,
            leadSeconds: Constants.leadSeconds
        )
        guard let oldWord = currentWord(in: lastRenderedState),
              let newWord = currentWord(in: targetState) else {
            return targetState != lastRenderedState
        }
        if oldWord.id == newWord.id {
            return false
        }
        let isImmediateNextInSameLine =
            newWord.lineIndex == oldWord.lineIndex &&
            newWord.wordIndexInLine == oldWord.wordIndexInLine + 1
        return !isImmediateNextInSameLine
    }

    private func renderAtCurrentTime(animate: Bool, hardReset: Bool) {
        cancelTimer()
        guard isActiveAndVisible, !timeline.isEmpty else {
            clearConstellation()
            return
        }

        let pos = positionProvider()
        let result = LRCParser.kineticState(
            in: timeline,
            at: pos,
            leadSeconds: Constants.leadSeconds
        )

        if hardReset {
            applyDisplayState(result.state, animate: false, hardReset: true)
        } else if result.state != lastRenderedState {
            applyDisplayState(result.state, animate: animate, hardReset: false)
        }

        if isPlaying {
            scheduleNextWordTimer()
        }
    }

    private func scheduleNextWordTimer() {
        cancelTimer()
        guard isActiveAndVisible, isPlaying, !timeline.isEmpty else { return }

        let pos = positionProvider()
        let result = LRCParser.kineticState(
            in: timeline,
            at: pos,
            leadSeconds: Constants.leadSeconds
        )

        guard let nextTrackTime = result.nextTransitionTrackTime else {
            return
        }

        let nextPlaybackTrigger = nextTrackTime - Constants.leadSeconds
        let delay = max(0.008, nextPlaybackTrigger - pos)

        let timer = DispatchSource.makeTimerSource(queue: .main)
        let leewayMs = min(12, max(2, Int(delay * 80.0)))
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(leewayMs))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.renderAtCurrentTime(animate: true, hardReset: false)
        }
        timer.resume()
        wordTimer = timer
    }

    // MARK: - Constellation Rendering

    private func clearConstellation() {
        animationGeneration &+= 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        constellationLayer.removeAllAnimations()
        constellationLayer.opacity = 1.0
        for node in nodePool {
            node.reset()
        }
        for edge in edgePool {
            edge.removeAllAnimations()
            edge.isHidden = true
            edge.opacity = 0
            edge.path = nil
            edge.strokeEnd = 1.0
        }
        CATransaction.commit()

        activeNodes.removeAll()
        activeEdges.removeAll()
        currentLinePositions.removeAll()
        currentLineIndex = -1
        currentWordIndex = -1
        lastRenderedState = .gap
    }

    private func freezeAnimations() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        constellationLayer.removeAllAnimations()
        for node in activeNodes {
            node.root.removeAllAnimations()
            node.glowLayer.removeAllAnimations()
            node.starLayer.removeAllAnimations()
            node.labelLayer.removeAllAnimations()
        }
        for edge in activeEdges {
            edge.removeAllAnimations()
            edge.strokeEnd = 1.0
        }
        CATransaction.commit()
    }

    private func applyDisplayState(_ newState: KineticDisplayState, animate: Bool, hardReset: Bool) {
        let oldState = lastRenderedState
        lastRenderedState = newState
        animationGeneration &+= 1
        let gen = animationGeneration

        switch newState {
        case .gap:
            guard animate, !hardReset, !activeNodes.isEmpty else {
                clearConstellation()
                return
            }
            fadeOutConstellation(generation: gen)

        case let .active(lineIndex, wordIndex, wordsInLine):
            guard !wordsInLine.isEmpty, wordIndex >= 0, wordIndex < wordsInLine.count else {
                clearConstellation()
                return
            }

            let word = wordsInLine[wordIndex]
            let isFastWord = (word.endTime - word.startTime) < Constants.fastWordThreshold
            let sameLineStep = !hardReset
                && lineIndex == currentLineIndex
                && wordIndex == currentWordIndex + 1
                && wordIndex < currentLinePositions.count
                && !activeNodes.isEmpty

            if sameLineStep {
                appendNodeToConstellation(
                    lineIndex: lineIndex,
                    wordIndex: wordIndex,
                    wordsInLine: wordsInLine,
                    animate: animate,
                    isFastWord: isFastWord
                )
            } else {
                rebuildConstellation(
                    lineIndex: lineIndex,
                    upToWordIndex: wordIndex,
                    wordsInLine: wordsInLine,
                    animate: animate && !hardReset,
                    isFastWord: isFastWord,
                    fromPreviousState: oldState
                )
            }
        }
    }

    private func rebuildConstellation(
        lineIndex: Int,
        upToWordIndex: Int,
        wordsInLine: [KineticWord],
        animate: Bool,
        isFastWord: Bool,
        fromPreviousState: KineticDisplayState
    ) {
        clearConstellation()
        lastRenderedState = .active(lineIndex: lineIndex, wordIndex: upToWordIndex, wordsInLine: wordsInLine)
        currentLineIndex = lineIndex
        currentLinePositions = computeLinePositions(lineIndex: lineIndex, wordCount: wordsInLine.count)

        let maxShow = min(upToWordIndex, nodePool.count - 1)
        let startIdx = max(0, maxShow - (Constants.maxPoolSize - 1))

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for idx in startIdx...maxShow {
            let isCurrent = (idx == maxShow)
            let isLastInLine = (idx == wordsInLine.count - 1)
            let node = nodePool[idx - startIdx]
            let pos = currentLinePositions[idx]
            let wordText = wordsInLine[idx].text

            configureNodeAppearance(
                node,
                word: wordText,
                wordIndex: idx,
                lineIndex: lineIndex,
                position: pos,
                isActive: isCurrent,
                isLastInLine: isLastInLine
            )
            activeNodes.append(node)

            if idx > startIdx {
                let prevPos = currentLinePositions[idx - 1]
                let edge = edgePool[idx - startIdx - 1]
                configureEdge(edge, from: prevPos, to: pos, animate: animate && isCurrent, isFastWord: isFastWord)
                activeEdges.append(edge)
            }

            if animate && isCurrent {
                animateNodeIn(node, isFastWord: isFastWord)
            }
        }

        currentWordIndex = maxShow
        CATransaction.commit()
    }

    private func appendNodeToConstellation(
        lineIndex: Int,
        wordIndex: Int,
        wordsInLine: [KineticWord],
        animate: Bool,
        isFastWord: Bool
    ) {
        let slotIndex = activeNodes.count
        guard slotIndex < nodePool.count else {
            rebuildConstellation(
                lineIndex: lineIndex,
                upToWordIndex: wordIndex,
                wordsInLine: wordsInLine,
                animate: animate,
                isFastWord: isFastWord,
                fromPreviousState: lastRenderedState
            )
            return
        }

        let prevNode = activeNodes.last
        let pos = currentLinePositions[wordIndex]
        let isLastInLine = (wordIndex == wordsInLine.count - 1)
        let newNode = nodePool[slotIndex]

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if let prevNode {
            dimNode(prevNode, animate: animate, isFastWord: isFastWord)
        }

        configureNodeAppearance(
            newNode,
            word: wordsInLine[wordIndex].text,
            wordIndex: wordIndex,
            lineIndex: lineIndex,
            position: pos,
            isActive: true,
            isLastInLine: isLastInLine
        )
        activeNodes.append(newNode)

        if let prevNode, slotIndex - 1 < edgePool.count {
            let edge = edgePool[slotIndex - 1]
            configureEdge(edge, from: prevNode.point, to: pos, animate: animate, isFastWord: isFastWord)
            activeEdges.append(edge)
        }

        if animate {
            animateNodeIn(newNode, isFastWord: isFastWord)
        }

        currentWordIndex = wordIndex
        CATransaction.commit()
    }

    private func configureNodeAppearance(
        _ node: StarNode,
        word: String,
        wordIndex: Int,
        lineIndex: Int,
        position: CGPoint,
        isActive: Bool,
        isLastInLine: Bool
    ) {
        let baseH = max(480, bounds.height)
        let emphasisBoost: CGFloat = isLastInLine ? 1.38 : (word.count >= 6 ? 1.12 : 1.0)
        let fontSize = round(min(62.0, max(28.0, baseH * 0.044 * emphasisBoost)))
        let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: isActive ? NSColor(cgColor: Constants.activeTextColor) ?? .white : NSColor(cgColor: Constants.visitedTextColor) ?? .white,
            .kern: fontSize * -0.02
        ]
        let attrStr = NSAttributedString(string: word, attributes: attrs)
        let measured = attrStr.size()
        let maxLabelW = max(120, bounds.width * 0.42)
        let labelW = ceil(min(maxLabelW, measured.width + 18))
        let labelH = ceil(measured.height + 8)

        let labelAbove = isLastInLine || position.y >= bounds.height * 0.43
        let verticalOffset: CGFloat = labelAbove
            ? (Constants.activeStarSize * 0.5 + labelH * 0.42 + 6.0)
            : -(Constants.activeStarSize * 0.5 + labelH * 0.42 + 4.0)

        node.wordIndex = wordIndex
        node.point = position
        node.labelAbove = labelAbove
        node.baseFontSize = fontSize
        node.activeScale = 1.0

        node.root.position = position
        node.root.opacity = 1.0
        node.root.isHidden = false
        node.root.zPosition = isActive ? 10 : CGFloat(wordIndex) * 0.01

        node.glowLayer.position = .zero
        node.glowLayer.opacity = isActive ? 0.85 : 0.0

        node.starLayer.position = .zero
        node.starLayer.fillColor = isActive ? Constants.activeAccent : Constants.visitedStarColor
        node.starLayer.transform = isActive
            ? CATransform3DIdentity
            : CATransform3DMakeScale(Constants.inactiveStarScale, Constants.inactiveStarScale, 1.0)

        node.labelLayer.font = font
        node.labelLayer.fontSize = fontSize
        node.labelLayer.string = attrStr
        node.labelLayer.bounds = CGRect(x: 0, y: 0, width: labelW, height: labelH)
        node.labelLayer.position = CGPoint(x: 0, y: verticalOffset)
        node.labelLayer.opacity = isActive ? 1.0 : 0.58
        node.labelLayer.transform = isActive
            ? CATransform3DIdentity
            : CATransform3DMakeScale(0.46, 0.46, 1.0)
    }

    private func configureEdge(_ edge: CAShapeLayer, from p0: CGPoint, to p1: CGPoint, animate: Bool, isFastWord: Bool) {
        let path = CGMutablePath()
        path.move(to: p0)
        path.addLine(to: p1)

        edge.removeAllAnimations()
        edge.path = path
        edge.isHidden = false
        edge.opacity = 1.0
        edge.strokeEnd = 1.0

        if animate {
            let drawDur = isFastWord ? 0.09 : Constants.lineDrawDuration
            let anim = CABasicAnimation(keyPath: "strokeEnd")
            anim.fromValue = 0.0
            anim.toValue = 1.0
            anim.duration = drawDur
            anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            edge.add(anim, forKey: "edgeDraw")
        }
    }

    private func animateNodeIn(_ node: StarNode, isFastWord: Bool) {
        let dur = isFastWord ? 0.11 : Constants.enterDuration

        let rootFade = CABasicAnimation(keyPath: "opacity")
        rootFade.fromValue = 0.0
        rootFade.toValue = 1.0
        rootFade.duration = dur * 0.65
        node.root.add(rootFade, forKey: "nodeFadeIn")

        let starPop = CAKeyframeAnimation(keyPath: "transform")
        starPop.values = [
            NSValue(caTransform3D: CATransform3DMakeScale(0.25, 0.25, 1.0)),
            NSValue(caTransform3D: CATransform3DMakeScale(1.22, 1.22, 1.0)),
            NSValue(caTransform3D: CATransform3DIdentity)
        ]
        starPop.keyTimes = [0.0, 0.65, 1.0]
        starPop.timingFunctions = [
            CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0),
            CAMediaTimingFunction(name: .easeOut)
        ]
        starPop.duration = dur
        node.starLayer.add(starPop, forKey: "starPop")

        let glowIn = CABasicAnimation(keyPath: "opacity")
        glowIn.fromValue = 0.0
        glowIn.toValue = 0.85
        glowIn.duration = dur
        node.glowLayer.add(glowIn, forKey: "glowIn")

        let labelPop = CAKeyframeAnimation(keyPath: "transform")
        labelPop.values = [
            NSValue(caTransform3D: CATransform3DMakeScale(0.76, 0.76, 1.0)),
            NSValue(caTransform3D: CATransform3DMakeScale(1.06, 1.06, 1.0)),
            NSValue(caTransform3D: CATransform3DIdentity)
        ]
        labelPop.keyTimes = [0.0, 0.68, 1.0]
        labelPop.duration = dur
        node.labelLayer.add(labelPop, forKey: "labelPop")
    }

    private func dimNode(_ node: StarNode, animate: Bool, isFastWord: Bool) {
        let dur = isFastWord ? 0.10 : Constants.dimDuration
        let targetStarScale = CATransform3DMakeScale(Constants.inactiveStarScale, Constants.inactiveStarScale, 1.0)
        let targetLabelScale = CATransform3DMakeScale(0.46, 0.46, 1.0)

        node.root.zPosition = 0.5
        node.glowLayer.opacity = 0.0
        node.starLayer.fillColor = Constants.visitedStarColor
        node.starLayer.transform = targetStarScale
        node.labelLayer.opacity = 0.58
        node.labelLayer.transform = targetLabelScale

        if animate {
            let glowOut = CABasicAnimation(keyPath: "opacity")
            glowOut.fromValue = 0.85
            glowOut.toValue = 0.0
            glowOut.duration = dur
            node.glowLayer.add(glowOut, forKey: "glowOut")

            let starShrink = CABasicAnimation(keyPath: "transform")
            starShrink.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
            starShrink.toValue = NSValue(caTransform3D: targetStarScale)
            starShrink.duration = dur
            starShrink.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            node.starLayer.add(starShrink, forKey: "starShrink")

            let labelShrink = CABasicAnimation(keyPath: "transform")
            labelShrink.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
            labelShrink.toValue = NSValue(caTransform3D: targetLabelScale)
            labelShrink.duration = dur
            labelShrink.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            node.labelLayer.add(labelShrink, forKey: "labelShrink")

            let labelDim = CABasicAnimation(keyPath: "opacity")
            labelDim.fromValue = 1.0
            labelDim.toValue = 0.58
            labelDim.duration = dur
            node.labelLayer.add(labelDim, forKey: "labelDim")
        }
    }

    private func fadeOutConstellation(generation: UInt64) {
        let dur = Constants.fadeOutDuration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        constellationLayer.opacity = 0.0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = 0.0
        fade.duration = dur
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        constellationLayer.add(fade, forKey: "lineFadeOut")
        CATransaction.commit()

        DispatchQueue.main.asyncAfter(deadline: .now() + dur + 0.02) { [weak self] in
            guard let self, self.animationGeneration == generation else { return }
            self.clearConstellation()
        }
    }

    // MARK: - Deterministic Constellation Layout

    private func computeLinePositions(lineIndex: Int, wordCount: Int) -> [CGPoint] {
        guard wordCount > 0 else { return [] }
        let w = bounds.width
        let h = bounds.height

        let minX = w * 0.18
        let maxX = w * 0.82
        let spanX = max(120, maxX - minX)

        // Stay cleanly below the top clock and above the bottom hover mini-player
        let minY = h * 0.26
        let maxY = h * 0.58
        let midY = (minY + maxY) * 0.5
        let ampY = (maxY - minY) * 0.48

        var points: [CGPoint] = []
        points.reserveCapacity(wordCount)

        if wordCount == 1 {
            return [CGPoint(x: bounds.midX, y: midY)]
        }

        let isShortLine = wordCount <= 4
        let effectiveMinX = isShortLine ? w * 0.28 : minX
        let effectiveSpanX = isShortLine ? max(100, w * 0.44) : spanX

        for i in 0..<wordCount {
            let t = CGFloat(i) / CGFloat(max(1, wordCount - 1))
            let seed = UInt64(abs(lineIndex) &* 2654435761 &+ i &* 2246822519)
            let jitterX = (Self.hashUnit(seed &+ 17) - 0.5) * min(68.0, effectiveSpanX / CGFloat(max(2, wordCount))) * 0.65
            // Organic constellation arc (not a strict alternating zig-zag)
            let arcPhase = Self.hashUnit(seed &+ 71)
            let prevBias: CGFloat = (i > 0) ? (points[i - 1].y >= midY ? 1.0 : -1.0) : 1.0
            let flipSign: CGFloat = (arcPhase < 0.62) ? -prevBias : prevBias
            let mag: CGFloat = 0.28 + 0.62 * Self.hashUnit(seed &+ 43)
            let rawBias = (i == wordCount - 1) ? (Self.hashUnit(seed &+ 97) * 0.4 - 0.25) : flipSign * mag

            let x = min(maxX, max(minX, effectiveMinX + effectiveSpanX * t + jitterX))
            let y = min(maxY, max(minY, midY + ampY * rawBias))
            points.append(CGPoint(x: round(x), y: round(y)))
        }
        return points
    }

    private static func hashUnit(_ value: UInt64) -> CGFloat {
        var x = value &+ 0x9E3779B97F4A7C15
        x = (x ^ (x >> 30)) &* 0xBF58476D1CE4E5B9
        x = (x ^ (x >> 27)) &* 0x94D049BB133111EB
        x = x ^ (x >> 31)
        return CGFloat(x % 1000) / 1000.0
    }

    // MARK: - Procedural Star & Glow Assets (Created Once)

    private static func makeFourPointStarPath(size: CGFloat) -> CGPath {
        let half = size * 0.5
        let cx = half
        let cy = half
        let inner = half * 0.28

        let path = CGMutablePath()
        path.move(to: CGPoint(x: cx, y: cy + half))
        path.addQuadCurve(to: CGPoint(x: cx + half, y: cy), control: CGPoint(x: cx + inner, y: cy + inner))
        path.addQuadCurve(to: CGPoint(x: cx, y: cy - half), control: CGPoint(x: cx + inner, y: cy - inner))
        path.addQuadCurve(to: CGPoint(x: cx - half, y: cy), control: CGPoint(x: cx - inner, y: cy - inner))
        path.addQuadCurve(to: CGPoint(x: cx, y: cy + half), control: CGPoint(x: cx - inner, y: cy + inner))
        path.closeSubpath()
        return path
    }

    private static func makeRadialGlowImage(size: Int) -> CGImage? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let colors = [
            NSColor(srgbRed: 1.0, green: 0.48, blue: 0.26, alpha: 0.90).cgColor,
            NSColor(srgbRed: 1.0, green: 0.36, blue: 0.18, alpha: 0.32).cgColor,
            NSColor(srgbRed: 1.0, green: 0.30, blue: 0.14, alpha: 0.0).cgColor
        ] as CFArray
        let locations: [CGFloat] = [0.0, 0.38, 1.0]
        guard let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: locations) else {
            return nil
        }
        let center = CGPoint(x: CGFloat(size) * 0.5, y: CGFloat(size) * 0.5)
        ctx.drawRadialGradient(
            gradient,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: CGFloat(size) * 0.5,
            options: [.drawsAfterEndLocation]
        )
        return ctx.makeImage()
    }

    private func backingScale() -> CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }
}
