import AppKit
import CoreGraphics
import CoreImage
import Foundation
import simd

struct RenderedBlob: @unchecked Sendable {
    let image: CGImage
    let centerFraction: CGPoint // AppKit bottom-up normalized (0...1)
    let diameterFraction: CGFloat // fraction of screen width (0.30...0.45)
    let driftPoints: CGSize // slow drift excursion (20...40px)
    let duration: CFTimeInterval // 20...30s cycle
    let usePlusLighter: Bool
}

final class RenderedBackground: @unchecked Sendable {
    let baseImage: CGImage
    let blobs: [RenderedBlob]
    let edgeGlowImage: CGImage
    let palette: ArtworkPalette

    init(baseImage: CGImage, blobs: [RenderedBlob], edgeGlowImage: CGImage, palette: ArtworkPalette) {
        self.baseImage = baseImage
        self.blobs = blobs
        self.edgeGlowImage = edgeGlowImage
        self.palette = palette
    }
}

actor BackgroundRenderer {
    static let shared = BackgroundRenderer()

    private let cache = NSCache<NSString, RenderedBackground>()
    private var inFlight: [String: Task<RenderedBackground, Never>] = [:]
    private let ciContext = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: false])
    private let noiseTile: CGImage?

    init() {
        cache.countLimit = 8
        self.noiseTile = Self.generateNoiseAndDustTile(size: 256)
    }

    func background(for artwork: NSImage?, palette: ArtworkPalette, artworkKey: String, screenSize: CGSize) async -> RenderedBackground {
        let targetW = max(320, Int((screenSize.width * 0.5).rounded()))
        let targetH = max(200, Int((screenSize.height * 0.5).rounded()))
        let cacheKey = "\(artworkKey)|\(targetW)x\(targetH)"

        if let hit = cache.object(forKey: cacheKey as NSString) {
            return hit
        }
        if let existing = inFlight[cacheKey] {
            return await existing.value
        }

        let sourceCG: CGImage? = artwork.flatMap { img in
            var rect = NSRect(origin: .zero, size: img.size)
            return img.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        }
        let tile = noiseTile
        let context = ciContext

        let task = Task.detached(priority: .userInitiated) {
            Self.buildBackground(
                sourceCG: sourceCG,
                palette: palette,
                width: targetW,
                height: targetH,
                screenSize: screenSize,
                noiseTile: tile,
                ciContext: context
            )
        }

        inFlight[cacheKey] = task
        let result = await task.value
        inFlight[cacheKey] = nil
        cache.setObject(result, forKey: cacheKey as NSString)
        return result
    }

    // MARK: - Once-Per-Track Composition

    private static func buildBackground(
        sourceCG: CGImage?,
        palette: ArtworkPalette,
        width: Int,
        height: Int,
        screenSize: CGSize,
        noiseTile: CGImage?,
        ciContext: CIContext
    ) -> RenderedBackground {
        let baseImage = renderBaseLayer(
            sourceCG: sourceCG,
            palette: palette,
            width: width,
            height: height,
            noiseTile: noiseTile,
            ciContext: ciContext
        )
        let blobs = renderColorBlobs(palette: palette)
        let edgeGlowImage = renderEdgeGlowFrame(
            palette: palette,
            screenSize: screenSize
        )
        return RenderedBackground(
            baseImage: baseImage,
            blobs: blobs,
            edgeGlowImage: edgeGlowImage,
            palette: palette
        )
    }

    private static func renderBaseLayer(
        sourceCG: CGImage?,
        palette: ArtworkPalette,
        width: Int,
        height: Int,
        noiseTile: CGImage?,
        ciContext: CIContext
    ) -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let targetRect = CGRect(x: 0, y: 0, width: width, height: height)

        var artworkBaseCG: CGImage?
        if let sourceCG {
            let inputCI = CIImage(cgImage: sourceCG)
            let srcExtent = inputCI.extent
            if srcExtent.width > 1, srcExtent.height > 1 {
                let focal = findHighDetailFocalPoint(in: sourceCG)
                let coverScale = max(CGFloat(width) / srcExtent.width, CGFloat(height) / srcExtent.height)
                let zoomScale = coverScale * 1.40

                let scaledW = srcExtent.width * zoomScale
                let scaledH = srcExtent.height * zoomScale

                var originX = CGFloat(width) * 0.50 - focal.x * scaledW
                var originY = CGFloat(height) * 0.54 - focal.y * scaledH
                originX = min(0, max(CGFloat(width) - scaledW, originX))
                originY = min(0, max(CGFloat(height) - scaledH, originY))

                let transformed = inputCI.transformed(
                    by: CGAffineTransform(scaleX: zoomScale, y: zoomScale)
                        .translatedBy(x: originX / zoomScale, y: originY / zoomScale)
                )

                let blurred = transformed
                    .clampedToExtent()
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 14.5])
                    .cropped(to: targetRect)

                let brightnessScale: CGFloat = palette.averageLuminance > 0.55 ? 0.34 : 0.42
                let adjusted = blurred.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: brightnessScale, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: brightnessScale, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: brightnessScale, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                    "inputBiasVector": CIVector(x: 0.01, y: 0.01, z: 0.015, w: 0)
                ]).applyingFilter("CIColorControls", parameters: [
                    kCIInputSaturationKey: 1.24,
                    kCIInputContrastKey: 1.10
                ])

                artworkBaseCG = ciContext.createCGImage(adjusted, from: targetRect, format: .RGBA8, colorSpace: colorSpace)
            }
        }

        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!

        ctx.setFillColor(CGColor(
            srgbRed: CGFloat(palette.background.x) * 0.6,
            green: CGFloat(palette.background.y) * 0.6,
            blue: CGFloat(palette.background.z) * 0.6,
            alpha: 1.0
        ))
        ctx.fill(targetRect)

        if let artworkBaseCG {
            ctx.draw(artworkBaseCG, in: targetRect)
        } else {
            let c1 = CGColor(srgbRed: CGFloat(palette.primary.x) * 0.40, green: CGFloat(palette.primary.y) * 0.40, blue: CGFloat(palette.primary.z) * 0.40, alpha: 1.0)
            let c2 = CGColor(srgbRed: CGFloat(palette.background.x) * 0.55, green: CGFloat(palette.background.y) * 0.55, blue: CGFloat(palette.background.z) * 0.55, alpha: 1.0)
            if let grad = CGGradient(colorsSpace: colorSpace, colors: [c1, c2] as CFArray, locations: [0.0, 1.0]) {
                ctx.drawRadialGradient(
                    grad,
                    startCenter: CGPoint(x: CGFloat(width) * 0.5, y: CGFloat(height) * 0.62),
                    startRadius: 0,
                    endCenter: CGPoint(x: CGFloat(width) * 0.5, y: CGFloat(height) * 0.5),
                    endRadius: CGFloat(max(width, height)) * 0.72,
                    options: [.drawsAfterEndLocation]
                )
            }
        }

        // Vignette for atmospheric depth & text legibility
        let vignetteColors = [
            CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.0),
            CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.24),
            CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.72)
        ] as CFArray
        if let vigGrad = CGGradient(colorsSpace: colorSpace, colors: vignetteColors, locations: [0.22, 0.64, 1.0]) {
            let center = CGPoint(x: CGFloat(width) * 0.5, y: CGFloat(height) * 0.52)
            let maxR = hypot(CGFloat(width) * 0.54, CGFloat(height) * 0.54)
            ctx.drawRadialGradient(
                vigGrad,
                startCenter: center,
                startRadius: 0,
                endCenter: center,
                endRadius: maxR,
                options: [.drawsAfterEndLocation]
            )
        }

        // Fine film grain + dust specks
        if let noiseTile {
            ctx.saveGState()
            ctx.setAlpha(0.055)
            ctx.setBlendMode(.screen)
            let tileW = noiseTile.width
            let tileH = noiseTile.height
            for y in stride(from: 0, to: height, by: tileH) {
                for x in stride(from: 0, to: width, by: tileW) {
                    ctx.draw(noiseTile, in: CGRect(x: x, y: y, width: tileW, height: tileH))
                }
            }
            ctx.restoreGState()
        }

        return ctx.makeImage()!
    }

    // MARK: - 4 Pre-Rendered Drifting Color Blobs

    private static func renderColorBlobs(palette: ArtworkPalette) -> [RenderedBlob] {
        let c1 = boostLightingColor(palette.vibrant, isMonochrome: palette.isMonochrome, minSat: 0.80, minVal: 0.80)
        let c2 = boostLightingColor(palette.secondary, isMonochrome: palette.isMonochrome, minSat: 0.74, minVal: 0.72)
        let c3 = boostLightingColor(palette.primary, isMonochrome: palette.isMonochrome, minSat: 0.74, minVal: 0.74)
        let c4 = boostLightingColor(palette.tertiary, isMonochrome: palette.isMonochrome, minSat: 0.70, minVal: 0.68)

        let specs: [(color: SIMD4<Float>, alpha: CGFloat, center: CGPoint, diam: CGFloat, drift: CGSize, dur: CFTimeInterval, plusL: Bool)] = [
            // 1. Strongest hero blob behind the top clock & above the album card / hero word
            (c1, palette.isMonochrome ? 0.54 : 0.76, CGPoint(x: 0.50, y: 0.68), 0.45, CGSize(width: 24, height: 18), 22.0, true),
            // 2. Upper-left / mid-left secondary blob
            (c2, palette.isMonochrome ? 0.40 : 0.62, CGPoint(x: 0.22, y: 0.58), 0.38, CGSize(width: 34, height: 24), 26.0, false),
            // 3. Mid-right primary blob
            (c3, palette.isMonochrome ? 0.42 : 0.60, CGPoint(x: 0.78, y: 0.44), 0.36, CGSize(width: -30, height: 26), 24.0, false),
            // 4. Lower-left / bottom tertiary accent blob
            (c4, palette.isMonochrome ? 0.34 : 0.54, CGPoint(x: 0.34, y: 0.22), 0.33, CGSize(width: 28, height: -22), 28.0, false)
        ]

        return specs.compactMap { spec in
            guard let img = makeRadialBlobImage(size: 256, color: spec.color, peakAlpha: spec.alpha) else {
                return nil
            }
            return RenderedBlob(
                image: img,
                centerFraction: spec.center,
                diameterFraction: spec.diam,
                driftPoints: spec.drift,
                duration: spec.dur,
                usePlusLighter: spec.plusL
            )
        }
    }

    private static func makeRadialBlobImage(size: Int, color: SIMD4<Float>, peakAlpha: CGFloat) -> CGImage? {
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

        let rect = CGRect(x: 0, y: 0, width: size, height: size)
        ctx.clear(rect)

        let r = CGFloat(color.x)
        let g = CGFloat(color.y)
        let b = CGFloat(color.z)
        let coreR = min(1.0, r + (1.0 - r) * 0.26)
        let coreG = min(1.0, g + (1.0 - g) * 0.26)
        let coreB = min(1.0, b + (1.0 - b) * 0.26)

        let colors = [
            CGColor(srgbRed: coreR, green: coreG, blue: coreB, alpha: peakAlpha),
            CGColor(srgbRed: r, green: g, blue: b, alpha: peakAlpha * 0.64),
            CGColor(srgbRed: r, green: g, blue: b, alpha: peakAlpha * 0.20),
            CGColor(srgbRed: r, green: g, blue: b, alpha: 0.0)
        ] as CFArray

        if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 0.30, 0.66, 1.0]) {
            let center = CGPoint(x: CGFloat(size) * 0.5, y: CGFloat(size) * 0.5)
            ctx.drawRadialGradient(grad, startCenter: center, startRadius: 0, endCenter: center, endRadius: CGFloat(size) * 0.5, options: [])
        }
        return ctx.makeImage()
    }

    // MARK: - 50-80px Pre-Rendered Two-Tone Edge Glow Frame

    private static func renderEdgeGlowFrame(palette: ArtworkPalette, screenSize: CGSize) -> CGImage {
        let w = max(240, Int((screenSize.width * 0.25).rounded()))
        let h = max(150, Int((screenSize.height * 0.25).rounded()))
        let scaleToLogical = Float(screenSize.width) / Float(w) // ~4.0
        let glowDepthLogical: Float = 72.0 // 50-80px visible edge glow

        let cA = boostLightingColor(palette.vibrant, isMonochrome: palette.isMonochrome, minSat: 0.84, minVal: 0.88)
        let cB = boostLightingColor(palette.secondary, isMonochrome: palette.isMonochrome, minSat: 0.78, minVal: 0.82)

        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let peakAlpha: Float = palette.isMonochrome ? 0.74 : 0.90

        for y in 0..<h {
            let v = Float(y) / Float(max(1, h - 1))
            let distTop = Float(y) * scaleToLogical
            let distBot = Float(h - 1 - y) * scaleToLogical
            let minY = min(distTop, distBot)

            for x in 0..<w {
                let distLeft = Float(x) * scaleToLogical
                let distRight = Float(w - 1 - x) * scaleToLogical
                let minX = min(distLeft, distRight)
                guard minX < glowDepthLogical || minY < glowDepthLogical else { continue }

                let u = Float(x) / Float(max(1, w - 1))
                // Two-color diagonal gradient across opposite edges
                let t = min(1.0, max(0.0, (u + v) * 0.5))
                let r = cA.x * (1.0 - t) + cB.x * t
                let g = cA.y * (1.0 - t) + cB.y * t
                let b = cA.z * (1.0 - t) + cB.z * t

                // Smooth union eliminates 45-degree corner miter creases
                let nx = max(0.0, 1.0 - minX / glowDepthLogical)
                let ny = max(0.0, 1.0 - minY / glowDepthLogical)
                let norm = 1.0 - (1.0 - nx) * (1.0 - ny)
                let softFalloff = powf(norm, 1.9)
                let alpha = min(1.0, softFalloff * peakAlpha)

                let idx = (y * w + x) * 4
                pixels[idx]     = UInt8(min(255, max(0, (r * alpha * 255.0).rounded())))
                pixels[idx + 1] = UInt8(min(255, max(0, (g * alpha * 255.0).rounded())))
                pixels[idx + 2] = UInt8(min(255, max(0, (b * alpha * 255.0).rounded())))
                pixels[idx + 3] = UInt8(min(255, max(0, (alpha * 255.0).rounded())))
            }
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return ctx.makeImage()!
    }

    private static func boostLightingColor(_ v: SIMD4<Float>, isMonochrome: Bool, minSat: Float, minVal: Float) -> SIMD4<Float> {
        if isMonochrome {
            // Cool silver/slate blue luminescence so monochrome art glows cleanly without muddy gray
            return SIMD4<Float>(0.72, 0.80, 0.94, 1.0)
        }
        let maxC = max(v.x, max(v.y, v.z))
        let minC = min(v.x, min(v.y, v.z))
        let delta = maxC - minC

        var h: Float = 0
        if delta > 0.0001 {
            if maxC == v.x {
                h = ((v.y - v.z) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxC == v.y {
                h = ((v.z - v.x) / delta) + 2
            } else {
                h = ((v.x - v.y) / delta) + 4
            }
            h /= 6
            if h < 0 { h += 1 }
        }
        let sat = max(minSat, min(0.98, maxC > 0.0001 ? (delta / maxC) : minSat))
        let val = max(minVal, min(0.98, maxC))

        let hh = (h - floor(h)) * 6.0
        let i = Int(hh)
        let ff = hh - Float(i)
        let p = val * (1.0 - sat)
        let q = val * (1.0 - (sat * ff))
        let t = val * (1.0 - (sat * (1.0 - ff)))
        switch i {
        case 0: return SIMD4<Float>(val, t, p, 1.0)
        case 1: return SIMD4<Float>(q, val, p, 1.0)
        case 2: return SIMD4<Float>(p, val, t, 1.0)
        case 3: return SIMD4<Float>(p, q, val, 1.0)
        case 4: return SIMD4<Float>(t, p, val, 1.0)
        default: return SIMD4<Float>(val, p, q, 1.0)
        }
    }

    // MARK: - Focal Detail Detection & Film Grain Tile

    private static func findHighDetailFocalPoint(in cgImage: CGImage) -> CGPoint {
        let size = 48
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: &pixels,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return CGPoint(x: 0.5, y: 0.5)
        }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        func luma(_ x: Int, _ y: Int) -> Float {
            let idx = (y * size + x) * 4
            return 0.299 * Float(pixels[idx]) + 0.587 * Float(pixels[idx + 1]) + 0.114 * Float(pixels[idx + 2])
        }

        let grid = 4
        let cell = size / grid
        var bestScore: Float = -1
        var bestPoint = CGPoint(x: 0.5, y: 0.5)

        for gy in 0..<grid {
            for gx in 0..<grid {
                var energy: Float = 0
                let x0 = max(1, gx * cell)
                let x1 = min(size - 2, (gx + 1) * cell)
                let y0 = max(1, gy * cell)
                let y1 = min(size - 2, (gy + 1) * cell)

                for y in y0..<y1 {
                    for x in x0..<x1 {
                        let dx = abs(luma(x + 1, y) - luma(x - 1, y))
                        let dy = abs(luma(x, y + 1) - luma(x, y - 1))
                        energy += dx + dy
                    }
                }

                let cx = (CGFloat(gx) + 0.5) / CGFloat(grid)
                let cy = (CGFloat(gy) + 0.5) / CGFloat(grid)
                let centerBias = Float(1.0 - 0.18 * hypot(cx - 0.5, cy - 0.5))
                let score = energy * centerBias
                if score > bestScore {
                    bestScore = score
                    bestPoint = CGPoint(x: cx, y: 1.0 - cy)
                }
            }
        }
        return bestPoint
    }

    private static func generateNoiseAndDustTile(size: Int) -> CGImage? {
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        var state: UInt64 = 0x5A17_C0DE_9E37_79B9

        func nextRand() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 32
        }

        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = nextRand()
            let isDust = (r & 0xFFF) == 0x7A3
            let val: UInt8 = isDust ? 235 : UInt8(24 + (r % 58))
            let alpha: UInt8 = isDust ? 190 : UInt8(60 + ((r >> 8) % 90))
            pixels[i] = val
            pixels[i + 1] = val
            pixels[i + 2] = val
            pixels[i + 3] = alpha
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: &pixels,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        return ctx.makeImage()
    }
}
