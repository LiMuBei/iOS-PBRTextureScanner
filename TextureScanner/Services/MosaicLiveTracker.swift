import CoreGraphics
import Foundation

/// Real-time tracking telemetry produced while guiding the user between consecutive
/// shots in a 2×2 mosaic scan.
nonisolated struct MosaicTrackingState: Equatable, Sendable {
    /// Measured camera displacement from the previous captured tile in normalized reticle units
    /// (`1.0` = full reticle width/height). `+X` = moved right, `+Y` = moved down.
    let offsetX: Float
    let offsetY: Float
    /// Ideal displacement for the current mosaic slot (e.g., `(+0.62, 0)` for Shot 2).
    let targetX: Float
    let targetY: Float
    /// Progress along the primary slide axis (`0.0` = start, `1.0` = exact target, `> 1.0` = overshot).
    let progress: Float
    /// ZNCC match confidence in `0...1`.
    let confidence: Float
    /// True when visual tracking is locked onto the surface.
    let isTracking: Bool
    /// True when the camera is inside the overlap sweet spot (ready to capture).
    let isPositionAligned: Bool
    /// True when the user slid past the safe overlap margin and should slide back slightly.
    let isOvershot: Bool
    /// Concise live guidance prompt (e.g., "Slide right →", "Nudge up ↑", "Aligned — Capture!").
    let instruction: String

    /// Remaining displacement the user needs to move the camera (`target - current`).
    var remainingX: Float { targetX - offsetX }
    var remainingY: Float { targetY - offsetY }

    static func idle(for slot: MosaicTileSlot, targetOverlap: Float = Float(MosaicStitcher.targetOverlapFraction)) -> MosaicTrackingState {
        let step = 1.0 - targetOverlap
        let (tx, ty): (Float, Float)
        switch slot {
        case .topLeft:     (tx, ty) = (0, 0)
        case .topRight:    (tx, ty) = (step, 0)
        case .bottomRight: (tx, ty) = (0, step)
        case .bottomLeft:  (tx, ty) = (-step, 0)
        }
        return MosaicTrackingState(
            offsetX: 0,
            offsetY: 0,
            targetX: tx,
            targetY: ty,
            progress: 0,
            confidence: 0,
            isTracking: false,
            isPositionAligned: false,
            isOvershot: false,
            instruction: slot.shortInstruction
        )
    }
}

/// Fast CPU optical translation tracker (~1–2 ms per frame at 64×64) that tracks the live
/// viewfinder continuously from a captured reference tile to the next 2×2 mosaic slot.
///
/// Combines frame-to-frame optical continuity (preventing jumps on periodic brick/wood patterns)
/// with direct ZNCC refinement against the captured reference tile (eliminating drift) and
/// automatic 32×32 coarse re-localization if tracking is momentarily lost.
nonisolated final class MosaicLiveTracker {
    static let trackSize: Int = 64
    private static let coarseSize: Int = 32

    private var slot: MosaicTileSlot = .topLeft
    private var targetOverlap: Float = Float(MosaicStitcher.targetOverlapFraction)
    private var targetX: Float = 0
    private var targetY: Float = 0

    private var ref64: [Float]?
    private var ref32: [Float]?
    private var prev64: [Float]?
    private var prev32: [Float]?

    private var currentDX: Float = 0      // in 64×64 pixels (camera moved right -> positive)
    private var currentDY: Float = 0      // in 64×64 pixels (camera moved down -> positive)
    private var isLocked: Bool = false
    private var consecutiveMisses: Int = 0

    // Exponentially smoothed display coordinates for jitter-free HUD rendering.
    private var smoothOffsetX: Float = 0
    private var smoothOffsetY: Float = 0
    private var hasSmoothInit: Bool = false

    /// Configures tracking toward `nextSlot` using the just-captured square reference tile.
    func configure(
        nextSlot: MosaicTileSlot,
        referenceSquare: CGImage,
        targetOverlap: Float = Float(MosaicStitcher.targetOverlapFraction)
    ) {
        guard let luma64 = Self.extractLuma64(from: referenceSquare) else {
            reset()
            return
        }
        configure(nextSlot: nextSlot, referenceLuma64: luma64, targetOverlap: targetOverlap)
    }

    /// Configures tracking directly from a 64×64 normalized luma buffer (also used by unit tests).
    func configure(
        nextSlot: MosaicTileSlot,
        referenceLuma64: [Float],
        targetOverlap: Float = Float(MosaicStitcher.targetOverlapFraction)
    ) {
        guard referenceLuma64.count == Self.trackSize * Self.trackSize else {
            reset()
            return
        }
        self.slot = nextSlot
        self.targetOverlap = min(max(targetOverlap, 0.25), 0.50)
        let step = 1.0 - self.targetOverlap

        switch nextSlot {
        case .topLeft:
            targetX = 0
            targetY = 0
        case .topRight:
            targetX = step
            targetY = 0
        case .bottomRight:
            targetX = 0
            targetY = step
        case .bottomLeft:
            targetX = -step
            targetY = 0
        }

        let r32 = Self.downsample2x(referenceLuma64, size: Self.trackSize)
        self.ref64 = referenceLuma64
        self.ref32 = r32
        self.prev64 = referenceLuma64
        self.prev32 = r32
        self.currentDX = 0
        self.currentDY = 0
        self.isLocked = true
        self.consecutiveMisses = 0
        self.smoothOffsetX = 0
        self.smoothOffsetY = 0
        self.hasSmoothInit = false
    }

    func reset() {
        ref64 = nil
        ref32 = nil
        prev64 = nil
        prev32 = nil
        currentDX = 0
        currentDY = 0
        isLocked = false
        consecutiveMisses = 0
        smoothOffsetX = 0
        smoothOffsetY = 0
        hasSmoothInit = false
    }

    var isActive: Bool {
        ref64 != nil && slot != .topLeft
    }

    /// Processes a new 64×64 upright reticle luma frame (`[0, 1]`) and returns updated live guidance.
    func processFrame(luma64: [Float]) -> MosaicTrackingState {
        guard let ref64, let ref32,
              luma64.count == Self.trackSize * Self.trackSize,
              slot != .topLeft
        else {
            return .idle(for: slot, targetOverlap: targetOverlap)
        }

        let size = Self.trackSize
        let sizeF = Float(size)
        let curr32 = Self.downsample2x(luma64, size: size)

        var predX = currentDX
        var predY = currentDY
        var frameScore: Float = -1.0

        // Step 1: Frame-to-frame optical step (prev -> curr) keeps smooth trajectory
        // even across periodic brick courses or parallel wood planks.
        if isLocked, let prev64, let prev32 {
            let (stepX, stepY, score) = Self.trackLocalStep(
                prev64: prev64,
                prev32: prev32,
                curr64: luma64,
                curr32: curr32
            )
            frameScore = score
            if score >= 0.42 {
                predX = currentDX + stepX
                predY = currentDY + stepY
            }
        }

        // Clamp predicted position inside physically plausible bounds relative to the reference tile.
        let maxAbsOffset: Float = sizeF * 0.82
        predX = Self.clamp(predX, -maxAbsOffset, maxAbsOffset)
        predY = Self.clamp(predY, -maxAbsOffset, maxAbsOffset)

        // Step 2: Direct ZNCC refinement against the captured reference tile around predicted offset
        // to eliminate any accumulated frame-to-frame drift (only when incremental tracking agreed).
        var refScore: Float = -1.0
        var matchedRef = false

        if isLocked && frameScore >= 0.42 && abs(predX) <= sizeF * 0.78 && abs(predY) <= sizeF * 0.78 {
            let (rx, ry, score) = Self.refineOffset(
                src: ref64,
                dst: luma64,
                size: size,
                centerX: Int(predX.rounded()),
                centerY: Int(predY.rounded()),
                radius: 5
            )
            refScore = score
            if score >= 0.48 {
                currentDX = rx
                currentDY = ry
                matchedRef = true
                consecutiveMisses = 0
            }
        }

        if !matchedRef {
            if isLocked && frameScore >= 0.52 {
                // Temporarily rely on incremental tracking (e.g., if user momentarily overshot past 78%
                // where reference overlap became very small).
                currentDX = predX
                currentDY = predY
                consecutiveMisses += 1
            } else {
                consecutiveMisses += 1
            }

            // Step 3: Automatic coarse-to-fine re-localization directly against the reference tile
            // if tracking was lost or missed 3 consecutive frames.
            if !isLocked || consecutiveMisses >= 3 {
                if let reloc = relocalizeAgainstReference(ref64: ref64, ref32: ref32, curr64: luma64, curr32: curr32) {
                    currentDX = reloc.dx
                    currentDY = reloc.dy
                    refScore = reloc.score
                    isLocked = true
                    consecutiveMisses = 0
                    matchedRef = true
                } else if consecutiveMisses >= 6 {
                    isLocked = false
                }
            }
        }

        self.prev64 = luma64
        self.prev32 = curr32

        let rawOffsetX = currentDX / sizeF
        let rawOffsetY = currentDY / sizeF

        if !hasSmoothInit || !isLocked {
            smoothOffsetX = rawOffsetX
            smoothOffsetY = rawOffsetY
            hasSmoothInit = isLocked
        } else {
            let alpha: Float = 0.45
            smoothOffsetX += (rawOffsetX - smoothOffsetX) * alpha
            smoothOffsetY += (rawOffsetY - smoothOffsetY) * alpha
        }

        let confidence = max(0, max(refScore, frameScore))
        return buildState(offsetX: smoothOffsetX, offsetY: smoothOffsetY, confidence: confidence, isTracking: isLocked)
    }

    // MARK: - Guidance Classification

    private func buildState(
        offsetX: Float,
        offsetY: Float,
        confidence: Float,
        isTracking: Bool
    ) -> MosaicTrackingState {
        let step = max(0.25, 1.0 - targetOverlap)
        let primaryProgress: Float
        switch slot {
        case .topLeft:
            primaryProgress = 0
        case .topRight:
            primaryProgress = offsetX / step
        case .bottomRight:
            primaryProgress = offsetY / step
        case .bottomLeft:
            primaryProgress = -offsetX / step
        }

        let remX = targetX - offsetX
        let remY = targetY - offsetY

        // Sweet spot: within ±8.5% of target in both axes (~30%–46% overlap, well inside stitcher range).
        let aligned = isTracking && abs(remX) <= 0.085 && abs(remY) <= 0.085
        let overshot = isTracking && primaryProgress > 1.18

        let instruction: String
        if !isTracking {
            instruction = slot.shortInstruction
        } else if aligned {
            instruction = "Aligned — Hold & Capture!"
        } else if overshot {
            switch slot {
            case .topRight:    instruction = "Too far — slide slightly left ←"
            case .bottomRight: instruction = "Too far — slide slightly up ↑"
            case .bottomLeft:  instruction = "Too far — slide slightly right →"
            case .topLeft:     instruction = slot.shortInstruction
            }
        } else if abs(remX) >= abs(remY) {
            if remX > 0.22 {
                instruction = "Slide right →"
            } else if remX > 0.085 {
                instruction = "Almost there — nudge right →"
            } else if remX < -0.22 {
                instruction = "Slide left ←"
            } else {
                instruction = "Almost there — nudge left ←"
            }
        } else {
            if remY > 0.22 {
                instruction = "Slide down ↓"
            } else if remY > 0.085 {
                instruction = "Almost there — nudge down ↓"
            } else if remY < -0.22 {
                instruction = "Slide up ↑"
            } else {
                instruction = "Almost there — nudge up ↑"
            }
        }

        return MosaicTrackingState(
            offsetX: offsetX,
            offsetY: offsetY,
            targetX: targetX,
            targetY: targetY,
            progress: primaryProgress,
            confidence: confidence,
            isTracking: isTracking,
            isPositionAligned: aligned,
            isOvershot: overshot,
            instruction: instruction
        )
    }

    // MARK: - Fast 32×32 / 64×64 ZNCC Kernels

    /// Tracks small frame-to-frame motion (`±12 px` at 64×64 = `±19%` of frame per tick).
    private static func trackLocalStep(
        prev64: [Float],
        prev32: [Float],
        curr64: [Float],
        curr32: [Float]
    ) -> (dx: Float, dy: Float, score: Float) {
        // Coarse search ±6 px at 32×32.
        var bestX32 = 0
        var bestY32 = 0
        var bestS32: Float = -2.0

        for dy in -6...6 {
            for dx in -6...6 {
                let s = znccScore(src: prev32, dst: curr32, size: coarseSize, dx: dx, dy: dy)
                if s > bestS32 {
                    bestS32 = s
                    bestX32 = dx
                    bestY32 = dy
                }
            }
        }

        guard bestS32 >= 0.30 else { return (0, 0, bestS32) }
        return refineOffset(
            src: prev64,
            dst: curr64,
            size: trackSize,
            centerX: bestX32 * 2,
            centerY: bestY32 * 2,
            radius: 2
        )
    }

    /// Global coarse-to-fine re-localization over the expected directional range for `slot`.
    private func relocalizeAgainstReference(
        ref64: [Float],
        ref32: [Float],
        curr64: [Float],
        curr32: [Float]
    ) -> (dx: Float, dy: Float, score: Float)? {
        let minDX: Int
        let maxDX: Int
        let minDY: Int
        let maxDY: Int

        switch slot {
        case .topRight:
            minDX = -3; maxDX = 24
            minDY = -8; maxDY = 8
        case .bottomRight:
            minDX = -8; maxDX = 8
            minDY = -3; maxDY = 24
        case .bottomLeft:
            minDX = -24; maxDX = 3
            minDY = -8; maxDY = 8
        case .topLeft:
            return nil
        }

        let gridW = maxDX - minDX + 1
        let gridH = maxDY - minDY + 1
        var scores = [Float](repeating: -2.0, count: gridW * gridH)

        for gy in 0..<gridH {
            let dy = minDY + gy
            let row = gy * gridW
            for gx in 0..<gridW {
                let dx = minDX + gx
                scores[row + gx] = Self.znccScore(src: ref32, dst: curr32, size: Self.coarseSize, dx: dx, dy: dy)
            }
        }

        // Collect 2D local maxima at 32×32 and refine the top 5 distinct peaks at 64×64
        // so fine grain/texture disambiguates periodic patterns (bricks, wood planks).
        var peaks: [(dx: Int, dy: Int, score: Float)] = []
        peaks.reserveCapacity(16)
        for gy in 0..<gridH {
            let row = gy * gridW
            for gx in 0..<gridW {
                let v = scores[row + gx]
                if v < 0.25 { continue }
                if gx > 0 && scores[row + gx - 1] > v { continue }
                if gx + 1 < gridW && scores[row + gx + 1] > v { continue }
                if gy > 0 && scores[(gy - 1) * gridW + gx] > v { continue }
                if gy + 1 < gridH && scores[(gy + 1) * gridW + gx] > v { continue }
                peaks.append((minDX + gx, minDY + gy, v))
            }
        }
        peaks.sort { $0.score > $1.score }

        var distinct: [(dx: Int, dy: Int, score: Float)] = []
        distinct.reserveCapacity(5)
        for p in peaks {
            if !distinct.contains(where: { abs($0.dx - p.dx) <= 2 && abs($0.dy - p.dy) <= 2 }) {
                distinct.append(p)
                if distinct.count >= 5 { break }
            }
        }

        let targetX64 = targetX * Float(Self.trackSize)
        let targetY64 = targetY * Float(Self.trackSize)
        var bestResult: (dx: Float, dy: Float, score: Float, ranked: Float)?

        for p in distinct {
            let (rx, ry, s64) = Self.refineOffset(
                src: ref64,
                dst: curr64,
                size: Self.trackSize,
                centerX: p.dx * 2,
                centerY: p.dy * 2,
                radius: 2
            )
            guard s64 >= 0.55 else { continue }
            // Tiny tie-breaker toward expected target step when periodic patterns tie at 64×64.
            let dSq = (rx - targetX64) * (rx - targetX64) + (ry - targetY64) * (ry - targetY64)
            let ranked = s64 - 0.00001 * dSq
            if bestResult == nil || ranked > bestResult!.ranked {
                bestResult = (rx, ry, s64, ranked)
            }
        }

        guard let bestResult else { return nil }
        return (bestResult.dx, bestResult.dy, bestResult.score)
    }

    private static func refineOffset(
        src: [Float],
        dst: [Float],
        size: Int,
        centerX: Int,
        centerY: Int,
        radius: Int
    ) -> (dx: Float, dy: Float, score: Float) {
        var bestX = centerX
        var bestY = centerY
        var bestS: Float = -2.0

        for oy in -radius...radius {
            let ty = centerY + oy
            for ox in -radius...radius {
                let tx = centerX + ox
                let s = znccScore(src: src, dst: dst, size: size, dx: tx, dy: ty)
                if s > bestS {
                    bestS = s
                    bestX = tx
                    bestY = ty
                }
            }
        }

        guard bestS > 0.25 else {
            return (Float(bestX), Float(bestY), bestS)
        }

        // Parabolic sub-pixel peak refinement.
        let cL = znccScore(src: src, dst: dst, size: size, dx: bestX - 1, dy: bestY)
        let cR = znccScore(src: src, dst: dst, size: size, dx: bestX + 1, dy: bestY)
        let cU = znccScore(src: src, dst: dst, size: size, dx: bestX, dy: bestY - 1)
        let cD = znccScore(src: src, dst: dst, size: size, dx: bestX, dy: bestY + 1)

        let denomX = cL - 2.0 * bestS + cR
        let subX: Float = abs(denomX) > 1e-5 ? clamp(0.5 * (cL - cR) / denomX, -0.5, 0.5) : 0
        let denomY = cU - 2.0 * bestS + cD
        let subY: Float = abs(denomY) > 1e-5 ? clamp(0.5 * (cU - cD) / denomY, -0.5, 0.5) : 0

        return (Float(bestX) + subX, Float(bestY) + subY, bestS)
    }

    /// Zero-Mean Normalized Cross-Correlation between `src[sx, sy]` and `dst[sx - dx, sy - dy]`.
    private static func znccScore(
        src: [Float],
        dst: [Float],
        size: Int,
        dx: Int,
        dy: Int
    ) -> Float {
        let sxStart = max(0, dx)
        let sxEnd = min(size, size + dx)
        let syStart = max(0, dy)
        let syEnd = min(size, size + dy)

        let ovW = sxEnd - sxStart
        let ovH = syEnd - syStart
        let minOv = max(6, size / 6)
        guard ovW >= minOv && ovH >= minOv else { return -1.0 }

        var sumA: Float = 0
        var sumB: Float = 0
        var sumAA: Float = 0
        var sumBB: Float = 0
        var sumAB: Float = 0
        var n: Float = 0

        for sy in syStart..<syEnd {
            let srcRow = sy * size
            let dstRow = (sy - dy) * size
            for sx in sxStart..<sxEnd {
                let a = src[srcRow + sx]
                let b = dst[dstRow + (sx - dx)]
                sumA += a
                sumB += b
                sumAA += a * a
                sumBB += b * b
                sumAB += a * b
                n += 1
            }
        }

        guard n >= 24 else { return -1.0 }
        let invN = 1.0 / n
        let meanA = sumA * invN
        let meanB = sumB * invN
        let varA = sumAA - sumA * meanA
        let varB = sumBB - sumB * meanB
        let denom = sqrt(max(0.0, varA * varB))
        guard denom > 1e-4 else { return -1.0 }

        let cov = sumAB - sumA * meanB
        return cov / denom
    }

    // MARK: - Luma Extraction & Downsampling

    static func extractLuma64(from squareImage: CGImage) -> [Float]? {
        let size = trackSize
        var rgba = [UInt8](repeating: 0, count: size * size * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &rgba,
                  width: size,
                  height: size,
                  bitsPerComponent: 8,
                  bytesPerRow: size * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            return nil
        }

        ctx.interpolationQuality = .medium
        ctx.draw(squareImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        var luma = [Float](repeating: 0, count: size * size)
        let inv255: Float = 1.0 / 255.0
        for i in 0..<(size * size) {
            let p = i * 4
            luma[i] = (0.2126 * Float(rgba[p]) + 0.7152 * Float(rgba[p + 1]) + 0.0722 * Float(rgba[p + 2])) * inv255
        }
        return luma
    }

    private static func downsample2x(_ src: [Float], size: Int) -> [Float] {
        let dstSize = size / 2
        var dst = [Float](repeating: 0, count: dstSize * dstSize)
        for y in 0..<dstSize {
            let r0 = (y * 2) * size
            let r1 = (y * 2 + 1) * size
            let dRow = y * dstSize
            for x in 0..<dstSize {
                let sx = x * 2
                dst[dRow + x] = 0.25 * (src[r0 + sx] + src[r0 + sx + 1] + src[r1 + sx] + src[r1 + sx + 1])
            }
        }
        return dst
    }

    @inline(__always)
    private static func clamp(_ x: Float, _ lo: Float, _ hi: Float) -> Float {
        min(max(x, lo), hi)
    }
}
