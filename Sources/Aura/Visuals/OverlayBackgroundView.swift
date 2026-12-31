import AppKit
import QuartzCore

@MainActor
final class OverlayBackgroundView: NSView {
    private var currentSceneLayer: CALayer?
    private var currentBaseLayer: CALayer?
    private var currentBlobLayers: [(layer: CALayer, spec: RenderedBlob)] = []
    private var currentEdgeGlowLayer: CALayer?

    private var lastArtworkKey: String = ""
    private var renderTask: Task<Void, Never>?

    private var isAnimatingMotion: Bool = false
    private var animationsEnabled: Bool = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.04, green: 0.04, blue: 0.06, alpha: 1.0).cgColor
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let scene = currentSceneLayer {
            scene.frame = bounds
        }
        if let base = currentBaseLayer {
            let overscan = overscannedRect(for: bounds)
            base.bounds = CGRect(origin: .zero, size: overscan.size)
            base.position = CGPoint(x: bounds.midX, y: bounds.midY)
        }
        for item in currentBlobLayers {
            let diam = round(bounds.width * item.spec.diameterFraction)
            item.layer.bounds = CGRect(x: 0, y: 0, width: diam, height: diam)
            item.layer.position = CGPoint(
                x: bounds.width * item.spec.centerFraction.x,
                y: bounds.height * item.spec.centerFraction.y
            )
        }
        if let edge = currentEdgeGlowLayer {
            edge.frame = bounds
        }
        CATransaction.commit()
    }

    func updateContent(artwork: NSImage?, palette: ArtworkPalette, artworkKey: String, animatedCrossfade: Bool) {
        let key = "\(artworkKey)|\(Int(bounds.width))x\(Int(bounds.height))"
        if key == lastArtworkKey && currentSceneLayer != nil {
            return
        }
        lastArtworkKey = key
        renderTask?.cancel()

        let targetSize = bounds.size.width > 10 ? bounds.size : CGSize(width: 1440, height: 900)
        renderTask = Task { @MainActor [weak self] in
            let rendered = await BackgroundRenderer.shared.background(
                for: artwork,
                palette: palette,
                artworkKey: artworkKey,
                screenSize: targetSize
            )
            guard !Task.isCancelled, let self, self.lastArtworkKey == key else { return }
            self.applyRenderedBackground(rendered, crossfade: animatedCrossfade && self.currentSceneLayer != nil)
        }
    }

    func setMotionActive(_ active: Bool) {
        animationsEnabled = active
        if active {
            attachAmbientAnimationsIfNeeded()
        } else {
            detachAmbientAnimations()
        }
    }

    func releaseResources() {
        renderTask?.cancel()
        renderTask = nil
        detachAmbientAnimations()
        if let scene = currentSceneLayer {
            clearSceneLayer(scene)
            currentSceneLayer = nil
        }
        currentBaseLayer = nil
        currentBlobLayers.removeAll()
        currentEdgeGlowLayer = nil
        lastArtworkKey = ""
    }

    private func applyRenderedBackground(_ rendered: RenderedBackground, crossfade: Bool) {
        guard let rootLayer = layer else { return }

        let scene = CALayer()
        scene.frame = bounds
        scene.masksToBounds = true
        scene.opacity = crossfade ? 0.0 : 1.0

        // 1. Dark textured base layer (0.5x image upscaled by GPU)
        let overscan = overscannedRect(for: bounds)
        let base = CALayer()
        base.bounds = CGRect(origin: .zero, size: overscan.size)
        base.position = CGPoint(x: bounds.midX, y: bounds.midY)
        base.contentsGravity = .resizeAspectFill
        base.contents = rendered.baseImage
        scene.addSublayer(base)

        // 2. 4 large soft radial color blobs with screen/plus-lighter blend
        var blobs: [(CALayer, RenderedBlob)] = []
        for spec in rendered.blobs {
            let diam = round(bounds.width * spec.diameterFraction)
            let blobLayer = CALayer()
            blobLayer.bounds = CGRect(x: 0, y: 0, width: diam, height: diam)
            blobLayer.position = CGPoint(
                x: bounds.width * spec.centerFraction.x,
                y: bounds.height * spec.centerFraction.y
            )
            blobLayer.contentsGravity = .resizeAspectFill
            blobLayer.contents = spec.image
            blobLayer.compositingFilter = spec.usePlusLighter ? "plusL" : "screenBlendMode"
            scene.addSublayer(blobLayer)
            blobs.append((blobLayer, spec))
        }

        // 3. 50-80px two-color edge glow frame breathing slowly
        let edge = CALayer()
        edge.frame = bounds
        edge.contentsGravity = .resize
        edge.contents = rendered.edgeGlowImage
        edge.compositingFilter = "screenBlendMode"
        edge.opacity = 0.90
        scene.addSublayer(edge)

        let oldScene = currentSceneLayer
        if let oldScene {
            rootLayer.insertSublayer(scene, above: oldScene)
        } else {
            rootLayer.addSublayer(scene)
        }

        currentSceneLayer = scene
        currentBaseLayer = base
        currentBlobLayers = blobs
        currentEdgeGlowLayer = edge

        if animationsEnabled {
            isAnimatingMotion = false
            attachAmbientAnimationsIfNeeded()
        }

        if crossfade, let oldScene {
            CATransaction.begin()
            CATransaction.setAnimationDuration(1.0)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
            CATransaction.setCompletionBlock { [weak self] in
                self?.clearSceneLayer(oldScene)
            }

            let fadeIn = CABasicAnimation(keyPath: "opacity")
            fadeIn.fromValue = 0.0
            fadeIn.toValue = 1.0
            fadeIn.duration = 1.0
            scene.opacity = 1.0
            scene.add(fadeIn, forKey: "crossfadeIn")

            let fadeOut = CABasicAnimation(keyPath: "opacity")
            fadeOut.fromValue = 1.0
            fadeOut.toValue = 0.0
            fadeOut.duration = 1.0
            oldScene.opacity = 0.0
            oldScene.add(fadeOut, forKey: "crossfadeOut")
            CATransaction.commit()
        } else if let oldScene {
            clearSceneLayer(oldScene)
        }
    }

    private func attachAmbientAnimationsIfNeeded() {
        guard animationsEnabled, !isAnimatingMotion,
              let base = currentBaseLayer,
              let edge = currentEdgeGlowLayer else {
            return
        }
        isAnimatingMotion = true

        // Edge glow breathing: opacity 0.65 <-> 1.0 on 7s cycle, 30fps cap
        let edgeBreath = CABasicAnimation(keyPath: "opacity")
        edgeBreath.fromValue = 0.65
        edgeBreath.toValue = 1.0
        edgeBreath.duration = 7.0
        edgeBreath.autoreverses = true
        edgeBreath.repeatCount = .infinity
        edgeBreath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        if #available(macOS 12.0, *) {
            edgeBreath.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
        }
        edge.add(edgeBreath, forKey: "edgeGlowBreath")

        // Each color blob drifts slowly (20-40px over 22-28s) + gentle scale breathing
        for (idx, item) in currentBlobLayers.enumerated() {
            let rest = CGPoint(
                x: bounds.width * item.spec.centerFraction.x,
                y: bounds.height * item.spec.centerFraction.y
            )
            let driftAnim = CABasicAnimation(keyPath: "position")
            driftAnim.fromValue = NSValue(point: CGPoint(x: rest.x - item.spec.driftPoints.width * 0.5, y: rest.y - item.spec.driftPoints.height * 0.5))
            driftAnim.toValue = NSValue(point: CGPoint(x: rest.x + item.spec.driftPoints.width * 0.5, y: rest.y + item.spec.driftPoints.height * 0.5))
            driftAnim.duration = item.spec.duration
            driftAnim.autoreverses = true
            driftAnim.repeatCount = .infinity
            driftAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            if #available(macOS 12.0, *) {
                driftAnim.preferredFrameRateRange = CAFrameRateRange(minimum: 12, maximum: 24, preferred: 24)
            }
            item.layer.add(driftAnim, forKey: "blobDrift_\(idx)")

            let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
            scaleAnim.fromValue = 0.94
            scaleAnim.toValue = 1.06
            scaleAnim.duration = 8.0 + Double(idx) * 1.5
            scaleAnim.autoreverses = true
            scaleAnim.repeatCount = .infinity
            scaleAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            if #available(macOS 12.0, *) {
                scaleAnim.preferredFrameRateRange = CAFrameRateRange(minimum: 12, maximum: 24, preferred: 24)
            }
            item.layer.add(scaleAnim, forKey: "blobScale_\(idx)")
        }

        // Very slow drift of base layer (~1px/s across +-10pt)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let baseDrift = CABasicAnimation(keyPath: "position")
        baseDrift.fromValue = NSValue(point: CGPoint(x: center.x - 10, y: center.y - 6))
        baseDrift.toValue = NSValue(point: CGPoint(x: center.x + 10, y: center.y + 6))
        baseDrift.duration = 24.0
        baseDrift.autoreverses = true
        baseDrift.repeatCount = .infinity
        baseDrift.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        if #available(macOS 12.0, *) {
            baseDrift.preferredFrameRateRange = CAFrameRateRange(minimum: 12, maximum: 24, preferred: 24)
        }
        base.add(baseDrift, forKey: "baseSlowDrift")
    }

    private func detachAmbientAnimations() {
        isAnimatingMotion = false
        currentBaseLayer?.removeAnimation(forKey: "baseSlowDrift")
        currentEdgeGlowLayer?.removeAnimation(forKey: "edgeGlowBreath")
        for item in currentBlobLayers {
            item.layer.removeAllAnimations()
        }
    }

    private func clearSceneLayer(_ scene: CALayer) {
        scene.removeAllAnimations()
        if let subs = scene.sublayers {
            for sub in subs {
                sub.removeAllAnimations()
                sub.contents = nil
                sub.removeFromSuperlayer()
            }
        }
        scene.removeFromSuperlayer()
    }

    private func overscannedRect(for bounds: CGRect) -> CGRect {
        CGRect(x: 0, y: 0, width: bounds.width + 32, height: bounds.height + 24)
    }
}
