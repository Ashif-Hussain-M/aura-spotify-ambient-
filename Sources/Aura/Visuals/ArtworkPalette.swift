import AppKit
import SwiftUI
import simd

struct ArtworkPalette: Equatable {
    let primary: SIMD4<Float>
    let secondary: SIMD4<Float>
    let tertiary: SIMD4<Float>
    let background: SIMD4<Float>
    let vibrant: SIMD4<Float>
    let isMonochrome: Bool
    let averageLuminance: Float

    var primaryColor: Color { Color(nsColor: primaryNSColor) }
    var secondaryColor: Color { Color(nsColor: secondaryNSColor) }
    var tertiaryColor: Color { Color(nsColor: tertiaryNSColor) }
    var backgroundColor: Color { Color(nsColor: backgroundNSColor) }
    var vibrantColor: Color { Color(nsColor: vibrantNSColor) }

    var primaryNSColor: NSColor { Self.nsColor(from: primary) }
    var secondaryNSColor: NSColor { Self.nsColor(from: secondary) }
    var tertiaryNSColor: NSColor { Self.nsColor(from: tertiary) }
    var backgroundNSColor: NSColor { Self.nsColor(from: background) }
    var vibrantNSColor: NSColor { Self.nsColor(from: vibrant) }

    static let defaultAmbient = ArtworkPalette(
        primary: SIMD4<Float>(0.38, 0.34, 0.88, 1.0),
        secondary: SIMD4<Float>(0.18, 0.64, 0.86, 1.0),
        tertiary: SIMD4<Float>(0.80, 0.32, 0.66, 1.0),
        background: SIMD4<Float>(0.12, 0.14, 0.26, 1.0),
        vibrant: SIMD4<Float>(0.54, 0.58, 1.00, 1.0),
        isMonochrome: false,
        averageLuminance: 0.36
    )

    static let idleAmbient = ArtworkPalette(
        primary: SIMD4<Float>(0.24, 0.38, 0.72, 1.0),
        secondary: SIMD4<Float>(0.18, 0.52, 0.68, 1.0),
        tertiary: SIMD4<Float>(0.42, 0.28, 0.66, 1.0),
        background: SIMD4<Float>(0.10, 0.13, 0.22, 1.0),
        vibrant: SIMD4<Float>(0.36, 0.68, 1.00, 1.0),
        isMonochrome: false,
        averageLuminance: 0.28
    )

    static func extract(from image: NSImage) -> ArtworkPalette {
        var rect = NSRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            return .defaultAmbient
        }
        return extract(from: cgImage)
    }

    static func extract(from cgImage: CGImage) -> ArtworkPalette {
        let size = 32
        let bytesPerPixel = 4
        let bytesPerRow = size * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: size * size * bytesPerPixel)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: &pixels,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            return .defaultAmbient
        }

        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        struct PixelSample {
            let r: Float
            let g: Float
            let b: Float
            let sat: Float
            let lum: Float
            let weight: Float
        }

        var samples: [PixelSample] = []
        samples.reserveCapacity(size * size)
        var monochromeCount = 0
        var lumSum: Float = 0

        for i in stride(from: 0, to: pixels.count, by: 4) {
            let a = Float(pixels[i + 3]) / 255.0
            guard a > 0.15 else { continue }
            let r = min(1.0, (Float(pixels[i]) / 255.0) / a)
            let g = min(1.0, (Float(pixels[i + 1]) / 255.0) / a)
            let b = min(1.0, (Float(pixels[i + 2]) / 255.0) / a)

            let (_, sat, val) = rgbToHSV(r: r, g: g, b: b)
            let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
            lumSum += lum

            let spread = max(r, max(g, b)) - min(r, min(g, b))
            if sat < 0.13 || spread < 0.09 {
                monochromeCount += 1
            }

            // Down-weight muddy mid-grays and near-black/near-white extremes unless image is monochrome
            let isMuddyGray = sat < 0.18 && lum > 0.18 && lum < 0.78
            let chromaBoost = 1.0 + sat * sat * 3.0
            let midLightBoost: Float = (val > 0.12 && val < 0.94) ? 1.15 : 0.75
            let weight = (isMuddyGray ? 0.35 : chromaBoost) * midLightBoost

            samples.append(PixelSample(r: r, g: g, b: b, sat: sat, lum: lum, weight: weight))
        }

        guard !samples.isEmpty else { return .defaultAmbient }

        let avgLum = lumSum / Float(samples.count)
        let isMonochrome = Float(monochromeCount) / Float(samples.count) > 0.90

        if isMonochrome {
            return buildMonochromePalette(avgLum: avgLum, samples: samples.map { ($0.r, $0.g, $0.b, $0.lum) })
        }

        // Deterministic k-means++ initialization (k = 5)
        let k = min(5, samples.count)
        var centroids: [(r: Float, g: Float, b: Float)] = []
        centroids.reserveCapacity(k)

        // First centroid: highest-weighted colorful sample
        let first = samples.max(by: { ($0.weight * (0.4 + $0.sat)) < ($1.weight * (0.4 + $1.sat)) }) ?? samples[0]
        centroids.append((first.r, first.g, first.b))

        while centroids.count < k {
            var bestIdx = 0
            var bestScore: Float = -1
            for (idx, s) in samples.enumerated() {
                var minDist: Float = .greatestFiniteMagnitude
                for c in centroids {
                    let dr = s.r - c.r
                    let dg = s.g - c.g
                    let db = s.b - c.b
                    let d = dr * dr + dg * dg + db * db
                    if d < minDist { minDist = d }
                }
                let score = minDist * s.weight
                if score > bestScore {
                    bestScore = score
                    bestIdx = idx
                }
            }
            let chosen = samples[bestIdx]
            centroids.append((chosen.r, chosen.g, chosen.b))
        }

        var assignments = [Int](repeating: 0, count: samples.count)
        for _ in 0..<12 {
            var changed = false
            for (idx, s) in samples.enumerated() {
                var bestCluster = 0
                var bestDist: Float = .greatestFiniteMagnitude
                for (cIdx, c) in centroids.enumerated() {
                    let dr = s.r - c.r
                    let dg = s.g - c.g
                    let db = s.b - c.b
                    let d = dr * dr + dg * dg + db * db
                    if d < bestDist {
                        bestDist = d
                        bestCluster = cIdx
                    }
                }
                if assignments[idx] != bestCluster {
                    assignments[idx] = bestCluster
                    changed = true
                }
            }

            var sumR = [Float](repeating: 0, count: k)
            var sumG = [Float](repeating: 0, count: k)
            var sumB = [Float](repeating: 0, count: k)
            var sumW = [Float](repeating: 0, count: k)

            for (idx, s) in samples.enumerated() {
                let c = assignments[idx]
                sumR[c] += s.r * s.weight
                sumG[c] += s.g * s.weight
                sumB[c] += s.b * s.weight
                sumW[c] += s.weight
            }

            for c in 0..<k where sumW[c] > 0.0001 {
                centroids[c] = (sumR[c] / sumW[c], sumG[c] / sumW[c], sumB[c] / sumW[c])
            }
            if !changed { break }
        }

        struct ClusterResult {
            let r: Float
            let g: Float
            let b: Float
            let hue: Float
            let sat: Float
            let val: Float
            let weight: Float
            let score: Float

            func rotatedHue(by delta: Float) -> ClusterResult {
                let newH = (hue + delta).truncatingRemainder(dividingBy: 1.0)
                let wrappedH = newH < 0 ? newH + 1.0 : newH
                let rgb = ArtworkPalette.hsvToRGB(h: wrappedH, s: sat, v: val)
                return ClusterResult(r: rgb.r, g: rgb.g, b: rgb.b, hue: wrappedH, sat: sat, val: val, weight: weight, score: score)
            }
        }

        var clusterWeights = [Float](repeating: 0, count: k)
        for (idx, s) in samples.enumerated() {
            clusterWeights[assignments[idx]] += s.weight
        }

        var results: [ClusterResult] = []
        for c in 0..<k where clusterWeights[c] > 0 {
            let rgb = centroids[c]
            let (h, s, v) = rgbToHSV(r: rgb.r, g: rgb.g, b: rgb.b)
            // Prefer rich, non-muddy colors while still respecting dominant area
            let muddyPenalty: Float = (s < 0.22 && v > 0.2 && v < 0.75) ? 0.45 : 1.0
            let score = clusterWeights[c] * (0.35 + s * 1.6) * muddyPenalty
            results.append(ClusterResult(r: rgb.r, g: rgb.g, b: rgb.b, hue: h, sat: s, val: v, weight: clusterWeights[c], score: score))
        }

        results.sort { $0.score > $1.score }
        guard let top = results.first else { return .defaultAmbient }

        // Deduplicate overly close clusters so aurora lobes have distinct color depth
        var distinct: [ClusterResult] = [top]
        for candidate in results.dropFirst() {
            let tooClose = distinct.contains { existing in
                let dr = existing.r - candidate.r
                let dg = existing.g - candidate.g
                let db = existing.b - candidate.b
                return sqrt(dr * dr + dg * dg + db * db) < 0.16
            }
            if !tooClose {
                distinct.append(candidate)
            }
        }

        let pRaw = distinct[0]
        let sRaw = distinct.count > 1 ? distinct[1] : pRaw.rotatedHue(by: 0.08)
        let tRaw = distinct.count > 2 ? distinct[2] : pRaw.rotatedHue(by: -0.10)

        // Reject muddy grays and near-black when choosing the most vivid, saturated dominant color
        let vividCandidates = results.filter { $0.sat >= 0.24 && $0.val >= 0.16 }
        let glowPool = vividCandidates.isEmpty ? results : vividCandidates
        let mostVibrantCluster = glowPool.max(by: {
            ($0.sat * $0.sat * (0.35 + $0.val) * log2(2.0 + $0.weight)) <
            ($1.sat * $1.sat * (0.35 + $1.val) * log2(2.0 + $1.weight))
        }) ?? pRaw

        // Deep-toned glow for bright art so white kinetic words never wash out; luminous glow for dark art
        let vibrantMaxVal: Float = avgLum > 0.58 ? 0.78 : 0.98
        let vibrant = tuneAuroraColor(
            r: mostVibrantCluster.r,
            g: mostVibrantCluster.g,
            b: mostVibrantCluster.b,
            minSat: 0.78,
            minVal: avgLum > 0.58 ? 0.64 : 0.76,
            maxVal: vibrantMaxVal
        )

        // Pick a secondary glow color distinct from primary/vibrant
        let secondaryCluster = glowPool.first(where: { c in
            let dr = c.r - mostVibrantCluster.r
            let dg = c.g - mostVibrantCluster.g
            let db = c.b - mostVibrantCluster.b
            return sqrt(dr * dr + dg * dg + db * db) > 0.20
        }) ?? sRaw

        let primary = tuneAuroraColor(r: pRaw.r, g: pRaw.g, b: pRaw.b, minSat: 0.50, minVal: 0.45, maxVal: avgLum > 0.58 ? 0.78 : 0.92)
        let secondary = tuneAuroraColor(r: secondaryCluster.r, g: secondaryCluster.g, b: secondaryCluster.b, minSat: 0.48, minVal: 0.40, maxVal: avgLum > 0.58 ? 0.72 : 0.86)
        let tertiary = tuneAuroraColor(r: tRaw.r, g: tRaw.g, b: tRaw.b, minSat: 0.42, minVal: 0.38, maxVal: 0.85)

        // Background: deep, rich dark tone anchored to the cover's dominant hue
        let bgAnchor = results.min(by: { $0.val < $1.val }) ?? pRaw
        let bgHue = (bgAnchor.sat > 0.18) ? bgAnchor.hue : pRaw.hue
        let bgSat = min(0.75, max(0.32, pRaw.sat * 0.82))
        let targetBgVal: Float = avgLum > 0.62 ? 0.20 : (avgLum > 0.38 ? 0.14 : 0.09)
        let bgRGB = hsvToRGB(h: bgHue, s: bgSat, v: targetBgVal)
        let background = SIMD4<Float>(bgRGB.r, bgRGB.g, bgRGB.b, 1.0)

        return ArtworkPalette(
            primary: primary,
            secondary: secondary,
            tertiary: tertiary,
            background: background,
            vibrant: vibrant,
            isMonochrome: false,
            averageLuminance: avgLum
        )
    }

    private static func buildMonochromePalette(avgLum: Float, samples: [(r: Float, g: Float, b: Float, lum: Float)]) -> ArtworkPalette {
        // Subtle cool silver/graphite gradient so monochrome covers look architectural & refined
        let isHighKey = avgLum > 0.55
        let baseDark: Float = isHighKey ? 0.16 : 0.07
        let primary = SIMD4<Float>(isHighKey ? 0.58 : 0.42, isHighKey ? 0.60 : 0.44, isHighKey ? 0.65 : 0.49, 1.0)
        let secondary = SIMD4<Float>(isHighKey ? 0.40 : 0.26, isHighKey ? 0.43 : 0.28, isHighKey ? 0.48 : 0.33, 1.0)
        let tertiary = SIMD4<Float>(isHighKey ? 0.72 : 0.56, isHighKey ? 0.74 : 0.58, isHighKey ? 0.78 : 0.62, 1.0)
        let background = SIMD4<Float>(baseDark, baseDark * 1.04, baseDark * 1.12, 1.0)
        let vibrant = SIMD4<Float>(0.76, 0.80, 0.88, 1.0)

        return ArtworkPalette(
            primary: primary,
            secondary: secondary,
            tertiary: tertiary,
            background: background,
            vibrant: vibrant,
            isMonochrome: true,
            averageLuminance: avgLum
        )
    }

    private static func tuneAuroraColor(r: Float, g: Float, b: Float, minSat: Float, minVal: Float, maxVal: Float) -> SIMD4<Float> {
        var (h, s, v) = rgbToHSV(r: r, g: g, b: b)
        if s < minSat {
            s = minSat + (s * 0.25)
        }
        s = min(0.95, s)
        v = min(maxVal, max(minVal, v))
        let rgb = hsvToRGB(h: h, s: s, v: v)
        return SIMD4<Float>(rgb.r, rgb.g, rgb.b, 1.0)
    }

    private static func rgbToHSV(r: Float, g: Float, b: Float) -> (Float, Float, Float) {
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC

        var h: Float = 0
        if delta > 0.0001 {
            if maxC == r {
                h = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxC == g {
                h = ((b - r) / delta) + 2
            } else {
                h = ((r - g) / delta) + 4
            }
            h /= 6
            if h < 0 { h += 1 }
        }
        let s: Float = maxC > 0.0001 ? (delta / maxC) : 0
        return (h, s, maxC)
    }

    private static func hsvToRGB(h: Float, s: Float, v: Float) -> (r: Float, g: Float, b: Float) {
        if s <= 0.0001 { return (v, v, v) }
        let hh = (h - floor(h)) * 6.0
        let i = Int(hh)
        let ff = hh - Float(i)
        let p = v * (1.0 - s)
        let q = v * (1.0 - (s * ff))
        let t = v * (1.0 - (s * (1.0 - ff)))
        switch i {
        case 0: return (v, t, p)
        case 1: return (q, v, p)
        case 2: return (p, v, t)
        case 3: return (p, q, v)
        case 4: return (t, p, v)
        default: return (v, p, q)
        }
    }

    private static func nsColor(from v: SIMD4<Float>) -> NSColor {
        NSColor(srgbRed: CGFloat(v.x), green: CGFloat(v.y), blue: CGFloat(v.z), alpha: CGFloat(v.w))
    }
}
