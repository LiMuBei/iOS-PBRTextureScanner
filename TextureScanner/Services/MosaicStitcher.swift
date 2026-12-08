import CoreGraphics
import Foundation
import simd

/// Optional live-tracked relative offset hint between two adjacent mosaic tiles
/// (in normalized reticle units, where `+X` = right, `+Y` = down).
nonisolated struct MosaicPairHint: Sendable {
    let dx: Float
    let dy: Float
}

/// Registers and blends a 2×2 overlapping grid of surface captures (`topLeft`, `topRight`,
/// `bottomRight`, `bottomLeft`) into a single higher-coverage, higher-resolution
/// `CapturedSurfaceData` with pixel-aligned color and metric depth.
///
/// Pipeline:
/// 1. Constrained coarse ZNCC initialization (anchored by optional live-tracked slide hints).
/// 2. Dense 28-patch local ZNCC matching across each of the 4 overlap strips.
/// 3. RANSAC similarity + 8-DOF normalized DLT homography estimation per edge (handles real
///    handheld camera roll, distance/scale drift, and perspective keystone tilt).
/// 4. Global 4-tile Levenberg-Marquardt loop-closure bundle adjustment over all 4 edges.
/// 5. Largest fully-covered inscribed 1:1 square extraction via 2D coverage DP.
/// 6. Linear-space overlap gain matching (geometric-mean anchored, zero exposure drift).
/// 7. Minimum-error DP seams + 3-band Laplacian pyramid blending (color + synchronized metric depth).
nonisolated enum MosaicStitcher: Sendable {

    /// Target overlap fraction between adjacent tiles in the 2×2 guided scan.
    static let targetOverlapFraction: CGFloat = 0.38

    /// Which edge strip of a previously captured square tile to extract for the live viewfinder ghost.
    enum GhostEdge: Sendable {
        /// Right strip of Top-Left, displayed along the left edge of the reticle for Shot 2.
        case right
        /// Bottom strip of Top-Right or Top-Left, displayed along the top edge for Shots 3 & 4.
        case bottom
        /// Left strip of Bottom-Right, displayed along the right edge for Shot 4.
        case left
    }

    enum StitchError: LocalizedError, Sendable {
        case invalidTileCount(Int)
        case failedToExtractTile(Int)
        case insufficientOverlap
        case failedToRenderOutput

        var errorDescription: String? {
            switch self {
            case .invalidTileCount(let count):
                "2×2 stitching requires 4 captures (received \(count))."
            case .failedToExtractTile(let index):
                "Could not extract image pixels from tile \(index + 1)."
            case .insufficientOverlap:
                "Adjacent shots did not overlap enough to stitch cleanly. Try keeping ~35–40% overlap with the target guide."
            case .failedToRenderOutput:
                "Failed to render the final stitched surface image."
            }
        }
    }

    // MARK: - Viewfinder Helpers

    /// Extracts the upright 1:1 reticle square from a captured frame, downscaled to `maxSize` for
    /// lightweight HUD thumbnails, live optical tracking, and onion-skin edge guides.
    static func extractReticleSquare(from capture: CapturedSurfaceData, maxSize: Int) -> CGImage? {
        let image = capture.colorImage
        let cropRect = resolvedTileCropRect(for: capture)
        let pixelRect = pixelCropRect(for: cropRect, width: image.width, height: image.height)
        guard let cropped = image.cropping(to: pixelRect) else { return nil }

        let targetSide = max(32, min(maxSize, min(cropped.width, cropped.height)))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: targetSide,
                  height: targetSide,
                  bitsPerComponent: 8,
                  bytesPerRow: targetSide * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            return cropped
        }

        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: targetSide, height: targetSide))
        return ctx.makeImage()
    }

    /// Crops the overlapping edge strip from a square tile image for the onion-skin reticle overlay.
    static func extractEdgeGhostStrip(
        from squareImage: CGImage,
        edge: GhostEdge,
        overlapFraction: CGFloat = targetOverlapFraction
    ) -> CGImage? {
        let w = squareImage.width
        let h = squareImage.height
        guard w > 8, h > 8 else { return nil }

        let frac = min(max(overlapFraction, 0.15), 0.60)
        let stripW = max(2, Int((CGFloat(w) * frac).rounded()))
        let stripH = max(2, Int((CGFloat(h) * frac).rounded()))

        let rect: CGRect
        switch edge {
        case .right:
            rect = CGRect(x: w - stripW, y: 0, width: stripW, height: h)
        case .bottom:
            rect = CGRect(x: 0, y: h - stripH, width: w, height: stripH)
        case .left:
            rect = CGRect(x: 0, y: 0, width: stripW, height: h)
        }
        return squareImage.cropping(to: rect)
    }

    // MARK: - Main Stitch Entrypoint

    /// Registers and blends 4 tiles ordered `[topLeft, topRight, bottomRight, bottomLeft]`
    /// off the main actor and returns a unified `CapturedSurfaceData`.
    /// - Parameters:
    ///   - tiles: 4 captures in clockwise snake order `[TL, TR, BR, BL]`.
    ///   - targetOverlap: Nominal overlap fraction (default `0.38`).
    ///   - pairHints: Optional live-tracked relative offset hints for edges `[0→1, 1→2, 3→2]`
    ///     (corresponding to Shot 2, Shot 3, and Shot 4 slides).
    static func stitch(
        tiles: [CapturedSurfaceData],
        targetOverlap: Float = Float(targetOverlapFraction),
        pairHints: [MosaicPairHint?]? = nil
    ) async throws -> CapturedSurfaceData {
        try await Task.detached(priority: .userInitiated) {
            try stitchSync(tiles: tiles, targetOverlap: targetOverlap, pairHints: pairHints)
        }.value
    }

    // MARK: - Internal Geometry & Buffer Types

    /// 3×3 row-major homography mapping `(x, y, 1)^T -> (x'/w', y'/w')` with `h[8] == 1`.
    private struct Homography {
        var m: [Double]  // length 9, row-major: [h00, h01, h02, h10, h11, h12, h20, h21, 1.0]

        static let identity = Homography(m: [1, 0, 0, 0, 1, 0, 0, 0, 1])

        static func translation(_ dx: Double, _ dy: Double) -> Homography {
            Homography(m: [1, 0, dx, 0, 1, dy, 0, 0, 1])
        }

        @inline(__always)
        func apply(_ x: Double, _ y: Double) -> (x: Double, y: Double) {
            let w = m[6] * x + m[7] * y + m[8]
            let invW = abs(w) > 1e-12 ? (1.0 / w) : 1.0
            return ((m[0] * x + m[1] * y + m[2]) * invW, (m[3] * x + m[4] * y + m[5]) * invW)
        }

        @inline(__always)
        func applyFloat(_ x: Float, _ y: Float) -> (x: Float, y: Float) {
            let xd = Double(x)
            let yd = Double(y)
            let w = m[6] * xd + m[7] * yd + m[8]
            let invW = abs(w) > 1e-12 ? (1.0 / w) : 1.0
            return (
                Float((m[0] * xd + m[1] * yd + m[2]) * invW),
                Float((m[3] * xd + m[4] * yd + m[5]) * invW)
            )
        }

        func composed(with other: Homography) -> Homography {
            // Returns self * other
            var out = [Double](repeating: 0, count: 9)
            for r in 0..<3 {
                for c in 0..<3 {
                    out[r * 3 + c] =
                        m[r * 3 + 0] * other.m[0 * 3 + c] +
                        m[r * 3 + 1] * other.m[1 * 3 + c] +
                        m[r * 3 + 2] * other.m[2 * 3 + c]
                }
            }
            let norm = abs(out[8]) > 1e-12 ? (1.0 / out[8]) : 1.0
            for i in 0..<9 { out[i] *= norm }
            out[8] = 1.0
            return Homography(m: out)
        }

        func inverted() -> Homography? {
            let a = m[0], b = m[1], c = m[2]
            let d = m[3], e = m[4], f = m[5]
            let g = m[6], h = m[7], i = m[8]

            let c00 = e * i - f * h
            let c01 = -(d * i - f * g)
            let c02 = d * h - e * g
            let c10 = -(b * i - c * h)
            let c11 = a * i - c * g
            let c12 = -(a * h - b * g)
            let c20 = b * f - c * e
            let c21 = -(a * f - c * d)
            let c22 = a * e - b * d

            let det = a * c00 + b * c01 + c * c02
            guard abs(det) > 1e-12 else { return nil }
            let invDet = 1.0 / det
            var inv = [
                c00 * invDet, c10 * invDet, c20 * invDet,
                c01 * invDet, c11 * invDet, c21 * invDet,
                c02 * invDet, c12 * invDet, c22 * invDet
            ]
            let norm = abs(inv[8]) > 1e-12 ? (1.0 / inv[8]) : 1.0
            for k in 0..<9 { inv[k] *= norm }
            inv[8] = 1.0
            return Homography(m: inv)
        }

        /// Validates that this homography represents a physically plausible handheld planar warp.
        func isPhysicallyValid(tileSize: Double) -> Bool {
            let corners = [(0.0, 0.0), (tileSize, 0.0), (tileSize, tileSize), (0.0, tileSize)]
            for (x, y) in corners {
                let w = m[6] * x + m[7] * y + m[8]
                guard w > 0.55 && w < 1.65 else { return false }
                // Local Jacobian of (x'/w, y'/w)
                let invW = 1.0 / w
                let px = (m[0] * x + m[1] * y + m[2]) * invW
                let py = (m[3] * x + m[4] * y + m[5]) * invW
                let j00 = (m[0] - px * m[6]) * invW
                let j01 = (m[1] - px * m[7]) * invW
                let j10 = (m[3] - py * m[6]) * invW
                let j11 = (m[4] - py * m[7]) * invW
                let detJ = j00 * j11 - j01 * j10
                guard detJ > 0.64 && detJ < 1.56 else { return false }
                let col0Norm = hypot(j00, j10)
                let col1Norm = hypot(j01, j11)
                guard col0Norm > 0.80 && col0Norm < 1.25 && col1Norm > 0.80 && col1Norm < 1.25 else {
                    return false
                }
            }
            return true
        }
    }

    private struct Correspondence {
        let sx: Double  // point in src tile coordinates [0, tileSize]
        let sy: Double
        let dx: Double  // matching point in dst tile coordinates [0, tileSize]
        let dy: Double
        let weight: Double
    }

    private struct PairRegistration {
        let srcIndex: Int
        let dstIndex: Int
        /// Maps `dst` tile coordinates into `src` tile coordinates (`p_src ≈ H * p_dst`).
        let dstToSrc: Homography
        let inliers: [Correspondence]
        let confidence: Double
    }

    private struct TileColorBuffers {
        let rLin: [Float]
        let gLin: [Float]
        let bLin: [Float]
        let luma: [Float]
        let cropRect: CGRect
    }

    private struct TilePyramid {
        let levels: [[Float]]   // level 0 = 1x, 1 = 1/2x, 2 = 1/4x, 3 = 1/8x
        let sizes: [Int]
    }

    private struct TileBands {
        let rLow: [Float]
        let rMid: [Float]
        let rHigh: [Float]
        let gLow: [Float]
        let gMid: [Float]
        let gHigh: [Float]
        let bLow: [Float]
        let bMid: [Float]
        let bHigh: [Float]
    }

    // MARK: - Core Synchronous Pipeline

    private static func stitchSync(
        tiles: [CapturedSurfaceData],
        targetOverlap: Float,
        pairHints: [MosaicPairHint?]?
    ) throws -> CapturedSurfaceData {
        guard tiles.count == 4 else {
            throw StitchError.invalidTileCount(tiles.count)
        }

        try Task.checkCancellation()

        // 1. Determine native reticle crop size across all 4 tiles (multiple of 8 for pyramids).
        var minCropSide = Int.max
        var cropRects: [CGRect] = []
        cropRects.reserveCapacity(4)

        for tile in tiles {
            let rect = resolvedTileCropRect(for: tile)
            cropRects.append(rect)
            let pxRect = pixelCropRect(for: rect, width: tile.colorImage.width, height: tile.colorImage.height)
            minCropSide = min(minCropSide, min(Int(pxRect.width), Int(pxRect.height)))
        }

        let rawTileSize = min(1280, max(512, minCropSide))
        let tileSize = max(512, (rawTileSize / 8) * 8)
        let tileCount = tileSize * tileSize
        let tileF = Float(tileSize)

        // 2. Extract linear RGB + sRGB luma for each tile.
        var buffers: [TileColorBuffers] = []
        buffers.reserveCapacity(4)
        for i in 0..<4 {
            try Task.checkCancellation()
            let extracted = try extractTileLinearRGB(
                from: tiles[i].colorImage,
                cropRect: cropRects[i],
                targetSize: tileSize,
                tileIndex: i
            )
            buffers.append(
                TileColorBuffers(
                    rLin: extracted.r,
                    gLin: extracted.g,
                    bLin: extracted.b,
                    luma: extracted.luma,
                    cropRect: cropRects[i]
                )
            )
        }

        // 3. Build 4-level luminance pyramids (1x, 1/2x, 1/4x, 1/8x).
        let pyramids = buffers.map { buildPyramid(from: $0.luma, size: tileSize) }

        try Task.checkCancellation()

        // 4. Register all 4 adjacent pairs with full 8-DOF homography estimation:
        //    0 (TL) -> 1 (TR), 1 (TR) -> 2 (BR), 0 (TL) -> 3 (BL), 3 (BL) -> 2 (BR).
        let overlapClamped = clamp(targetOverlap, 0.20, 0.55)
        let defaultStep = (1.0 - overlapClamped) * tileF

        let hint01 = pairHints.flatMap { $0.count > 0 ? $0[0] : nil }
        let hint12 = pairHints.flatMap { $0.count > 1 ? $0[1] : nil }
        let hint32 = pairHints.flatMap { $0.count > 2 ? $0[2] : nil }

        let exp01 = resolveExpectedOffset(hint: hint01, fallbackX: defaultStep, fallbackY: 0, tileSize: tileF, primaryAxisIsX: true)
        let exp12 = resolveExpectedOffset(hint: hint12, fallbackX: 0, fallbackY: defaultStep, tileSize: tileF, primaryAxisIsX: false)
        let exp32 = resolveExpectedOffset(hint: hint32, fallbackX: defaultStep, fallbackY: 0, tileSize: tileF, primaryAxisIsX: true)
        // Edge 0->3 prior inferred from (0->1) + (1->2) - (3->2) when hints exist, else defaultStep.
        let exp03X = clamp(exp01.dx + exp12.dx - exp32.dx, -0.28 * tileF, 0.28 * tileF)
        let exp03Y = clamp(exp01.dy + exp12.dy - exp32.dy, 0.30 * tileF, 0.85 * tileF)

        var reg01 = registerPairHomography(
            srcIdx: 0, dstIdx: 1,
            src: pyramids[0], dst: pyramids[1],
            expectedDX: exp01.dx, expectedDY: exp01.dy,
            primaryAxisIsX: true,
            hasTrackedHint: hint01 != nil
        )
        var reg12 = registerPairHomography(
            srcIdx: 1, dstIdx: 2,
            src: pyramids[1], dst: pyramids[2],
            expectedDX: exp12.dx, expectedDY: exp12.dy,
            primaryAxisIsX: false,
            hasTrackedHint: hint12 != nil
        )
        var reg03 = registerPairHomography(
            srcIdx: 0, dstIdx: 3,
            src: pyramids[0], dst: pyramids[3],
            expectedDX: exp03X, expectedDY: exp03Y,
            primaryAxisIsX: false,
            hasTrackedHint: hint01 != nil && hint12 != nil && hint32 != nil
        )
        var reg32 = registerPairHomography(
            srcIdx: 3, dstIdx: 2,
            src: pyramids[3], dst: pyramids[2],
            expectedDX: exp32.dx, expectedDY: exp32.dy,
            primaryAxisIsX: true,
            hasTrackedHint: hint32 != nil
        )

        try Task.checkCancellation()

        // 4b. Loop-closure consistency check: if the two paths to Tile 2 (`0->1->2` vs `0->3->2`)
        //     disagree by > 18 px (e.g., one edge jumped onto an adjacent periodic brick course),
        //     score both candidates directly via warped overlap ZNCC across both edges and repair
        //     the outlier edge using Pass-2 warped refinement from the consistent loop!
        repairLoopDiscrepancyIfNeeded(
            reg01: &reg01,
            reg12: &reg12,
            reg03: &reg03,
            reg32: &reg32,
            pyramids: pyramids,
            tileSize: Double(tileSize)
        )

        // 5. Global 4-tile Levenberg-Marquardt bundle adjustment closing the 2×2 homography loop.
        let tileToCanvas = bundleAdjustHomographies(
            reg01: reg01,
            reg12: reg12,
            reg03: reg03,
            reg32: reg32,
            tileSize: Double(tileSize)
        )

        var canvasToTile: [Homography] = []
        canvasToTile.reserveCapacity(4)
        for k in 0..<4 {
            guard let inv = tileToCanvas[k].inverted() else {
                throw StitchError.insufficientOverlap
            }
            canvasToTile.append(inv)
        }

        // 6. Find the largest 100%-covered inscribed 1:1 square inside the union of all 4 warped quads.
        guard let outputBox = findLargestInscribedSquare(
            tileToCanvas: tileToCanvas,
            canvasToTile: canvasToTile,
            tileSize: tileSize
        ) else {
            throw StitchError.insufficientOverlap
        }

        let outOriginX = outputBox.originX
        let outOriginY = outputBox.originY
        let outSize = outputBox.size

        // Shift canvasToTile so output pixel `(x, y) ∈ [0, outSize)` maps directly into each tile!
        let outputShift = Homography.translation(Double(outOriginX), Double(outOriginY))
        let outToTile = canvasToTile.map { $0.composed(with: outputShift) }

        try Task.checkCancellation()

        // 7. Linear-space per-tile RGB exposure & white-balance gain matching across warped overlaps.
        let gains = computeWarpedLinearGains(
            buffers: buffers,
            outToTile: outToTile,
            tileSize: tileSize,
            outSize: outSize
        )

        // 8. Compute optimal minimum-error vertical (Left|Right) and horizontal (Top|Bottom) DP seams
        //    on a fast warped seam grid so seams automatically avoid misaligned brick/mortar edges.
        let seams = computeMinimumErrorSeams(
            buffers: buffers,
            gains: gains,
            outToTile: outToTile,
            tileSize: tileSize,
            outSize: outSize
        )

        try Task.checkCancellation()

        // 9. Apply linear gains, convert to perceptual sRGB, and decompose each tile into 3 bands.
        var tileBands: [TileBands] = []
        tileBands.reserveCapacity(4)
        let rMidBlur = max(6, tileSize / 96)
        let rLowBlur = max(32, tileSize / 16)

        for k in 0..<4 {
            try Task.checkCancellation()
            let gR = gains[k].r
            let gG = gains[k].g
            let gB = gains[k].b

            var sR = [Float](repeating: 0, count: tileCount)
            var sG = [Float](repeating: 0, count: tileCount)
            var sB = [Float](repeating: 0, count: tileCount)
            let srcR = buffers[k].rLin
            let srcG = buffers[k].gLin
            let srcB = buffers[k].bLin

            for i in 0..<tileCount {
                sR[i] = fastLinearToSRGB(srcR[i] * gR)
                sG[i] = fastLinearToSRGB(srcG[i] * gG)
                sB[i] = fastLinearToSRGB(srcB[i] * gB)
            }

            let (rL, rM, rH) = decomposeThreeBands(sR, size: tileSize, rMid: rMidBlur, rLow: rLowBlur)
            let (gL, gM, gH) = decomposeThreeBands(sG, size: tileSize, rMid: rMidBlur, rLow: rLowBlur)
            let (bL, bM, bH) = decomposeThreeBands(sB, size: tileSize, rMid: rMidBlur, rLow: rLowBlur)

            tileBands.append(
                TileBands(
                    rLow: rL, rMid: rM, rHigh: rH,
                    gLow: gL, gMid: gM, gHigh: gH,
                    bLow: bL, bMid: bM, bHigh: bH
                )
            )
        }

        try Task.checkCancellation()

        // 10. Stream homography-warped 3-band minimum-error seam Laplacian blend into final sRGB RGBA.
        let sigmaHigh: Float = max(3.0, Float(outSize) * 0.0028)
        let sigmaMid: Float = max(18.0, Float(outSize) * 0.020)
        let sigmaLow: Float = max(64.0, Float(outSize) * 0.075)
        let invSigmaHigh = 1.0 / sigmaHigh
        let invSigmaMid = 1.0 / sigmaMid
        let invSigmaLow = 1.0 / sigmaLow

        var outRGBA = [UInt8](repeating: 255, count: outSize * outSize * 4)
        let maxCoord = Float(tileSize - 1) - 1e-4

        var tx = [Float](repeating: 0, count: 4)
        var ty = [Float](repeating: 0, count: 4)
        var edgeTaper = [Float](repeating: 0, count: 4)
        var wL = [Float](repeating: 0, count: 4)
        var wM = [Float](repeating: 0, count: 4)
        var wH = [Float](repeating: 0, count: 4)

        for y in 0..<outSize {
            let yf = Float(y)
            let seamX = seams.verticalCutX[y]
            let rowBase = y * outSize * 4

            for x in 0..<outSize {
                let xf = Float(x)
                let seamY = seams.horizontalCutY[x]

                var activeMask = 0
                for k in 0..<4 {
                    let pt = outToTile[k].applyFloat(xf, yf)
                    if pt.x >= 0 && pt.x <= maxCoord && pt.y >= 0 && pt.y <= maxCoord {
                        tx[k] = pt.x
                        ty[k] = pt.y
                        // Smooth border taper over outer 16 px so a tile's boundary never cuts sharply.
                        let dEdge = min(min(pt.x, maxCoord - pt.x), min(pt.y, maxCoord - pt.y))
                        edgeTaper[k] = clamp(dEdge * 0.0625, 0.001, 1.0)
                        activeMask |= (1 << k)
                    } else {
                        edgeTaper[k] = 0
                    }
                }

                let dX = xf - seamX
                let dY = yf - seamY

                // Band-specific seam sigmoid weights (Left/Right × Top/Bottom).
                let rH = fastSigmoid(dX * invSigmaHigh)
                let bH = fastSigmoid(dY * invSigmaHigh)
                let rM = fastSigmoid(dX * invSigmaMid)
                let bM = fastSigmoid(dY * invSigmaMid)
                let rL = fastSigmoid(dX * invSigmaLow)
                let bL = fastSigmoid(dY * invSigmaLow)

                let baseH0 = (1.0 - rH) * (1.0 - bH)
                let baseH1 = rH * (1.0 - bH)
                let baseH2 = rH * bH
                let baseH3 = (1.0 - rH) * bH

                let baseM0 = (1.0 - rM) * (1.0 - bM)
                let baseM1 = rM * (1.0 - bM)
                let baseM2 = rM * bM
                let baseM3 = (1.0 - rM) * bM

                let baseL0 = (1.0 - rL) * (1.0 - bL)
                let baseL1 = rL * (1.0 - bL)
                let baseL2 = rL * bL
                let baseL3 = (1.0 - rL) * bL

                let e0 = edgeTaper[0], e1 = edgeTaper[1], e2 = edgeTaper[2], e3 = edgeTaper[3]
                wH[0] = baseH0 * e0; wH[1] = baseH1 * e1; wH[2] = baseH2 * e2; wH[3] = baseH3 * e3
                wM[0] = baseM0 * e0; wM[1] = baseM1 * e1; wM[2] = baseM2 * e2; wM[3] = baseM3 * e3
                wL[0] = baseL0 * e0; wL[1] = baseL1 * e1; wL[2] = baseL2 * e2; wL[3] = baseL3 * e3

                let sumH = wH[0] + wH[1] + wH[2] + wH[3]
                let sumM = wM[0] + wM[1] + wM[2] + wM[3]
                let sumL = wL[0] + wL[1] + wL[2] + wL[3]

                let invSumH = sumH > 1e-6 ? (1.0 / sumH) : 0
                let invSumM = sumM > 1e-6 ? (1.0 / sumM) : 0
                let invSumL = sumL > 1e-6 ? (1.0 / sumL) : 0

                var outR: Float = 0
                var outG: Float = 0
                var outB: Float = 0

                for k in 0..<4 where (activeMask & (1 << k)) != 0 {
                    let wl = wL[k] * invSumL
                    let wm = wM[k] * invSumM
                    let wh = wH[k] * invSumH
                    if wl < 1e-4 && wm < 1e-4 && wh < 1e-4 { continue }

                    let lx = tx[k]
                    let ly = ty[k]
                    let x0 = Int(lx)
                    let y0 = Int(ly)
                    let x1 = min(x0 + 1, tileSize - 1)
                    let y1 = min(y0 + 1, tileSize - 1)
                    let fx = lx - Float(x0)
                    let fy = ly - Float(y0)

                    let i00 = y0 * tileSize + x0
                    let i10 = y0 * tileSize + x1
                    let i01 = y1 * tileSize + x0
                    let i11 = y1 * tileSize + x1

                    let b00 = (1.0 - fx) * (1.0 - fy)
                    let b10 = fx * (1.0 - fy)
                    let b01 = (1.0 - fx) * fy
                    let b11 = fx * fy

                    let band = tileBands[k]
                    if wl >= 1e-4 {
                        outR += wl * (band.rLow[i00] * b00 + band.rLow[i10] * b10 + band.rLow[i01] * b01 + band.rLow[i11] * b11)
                        outG += wl * (band.gLow[i00] * b00 + band.gLow[i10] * b10 + band.gLow[i01] * b01 + band.gLow[i11] * b11)
                        outB += wl * (band.bLow[i00] * b00 + band.bLow[i10] * b10 + band.bLow[i01] * b01 + band.bLow[i11] * b11)
                    }
                    if wm >= 1e-4 {
                        outR += wm * (band.rMid[i00] * b00 + band.rMid[i10] * b10 + band.rMid[i01] * b01 + band.rMid[i11] * b11)
                        outG += wm * (band.gMid[i00] * b00 + band.gMid[i10] * b10 + band.gMid[i01] * b01 + band.gMid[i11] * b11)
                        outB += wm * (band.bMid[i00] * b00 + band.bMid[i10] * b10 + band.bMid[i01] * b01 + band.bMid[i11] * b11)
                    }
                    if wh >= 1e-4 {
                        outR += wh * (band.rHigh[i00] * b00 + band.rHigh[i10] * b10 + band.rHigh[i01] * b01 + band.rHigh[i11] * b11)
                        outG += wh * (band.gHigh[i00] * b00 + band.gHigh[i10] * b10 + band.gHigh[i01] * b01 + band.gHigh[i11] * b11)
                        outB += wh * (band.bHigh[i00] * b00 + band.bHigh[i10] * b10 + band.bHigh[i01] * b01 + band.bHigh[i11] * b11)
                    }
                }

                let idx = rowBase + x * 4
                outRGBA[idx]     = UInt8(clamp(outR, 0, 1) * 255.0 + 0.5)
                outRGBA[idx + 1] = UInt8(clamp(outG, 0, 1) * 255.0 + 0.5)
                outRGBA[idx + 2] = UInt8(clamp(outB, 0, 1) * 255.0 + 0.5)
                outRGBA[idx + 3] = 255
            }
        }

        guard let stitchedImage = makeSRGBImage(from: outRGBA, width: outSize, height: outSize) else {
            throw StitchError.failedToRenderOutput
        }

        try Task.checkCancellation()

        // 11. Synchronized homography-warped DepthField stitching using the exact same transforms & seams.
        let stitchedDepth: DepthField?
        if tiles.allSatisfy({ $0.hasSensorDepth }) {
            stitchedDepth = stitchWarpedDepthFields(
                tiles: tiles,
                cropRects: cropRects,
                outToTile: outToTile,
                seams: seams,
                colorTileSize: tileSize,
                outColorSize: outSize
            )
        } else {
            stitchedDepth = nil
        }

        let baseLabel = tiles[0].depthSourceLabel
        let depthLabel = stitchedDepth != nil
            ? "2×2 Stitched · \(baseLabel)"
            : "2×2 Stitched (Color Only)"

        let baseName = tiles[0].suggestedName
        let stitchedName = baseName.hasSuffix("_2x2") ? baseName : "\(baseName)_2x2"

        return CapturedSurfaceData(
            colorImage: stitchedImage,
            depthField: stitchedDepth,
            depthSourceLabel: depthLabel,
            captureDate: Date(),
            suggestedName: stitchedName,
            normalizedCropRect: nil
        )
    }

    // MARK: - Stage A + B + C: Coarse ZNCC -> Dense Patch Matching -> RANSAC Homography

    private static func resolveExpectedOffset(
        hint: MosaicPairHint?,
        fallbackX: Float,
        fallbackY: Float,
        tileSize: Float,
        primaryAxisIsX: Bool
    ) -> (dx: Float, dy: Float) {
        guard let hint else { return (fallbackX, fallbackY) }
        let hx = hint.dx * tileSize
        let hy = hint.dy * tileSize
        if primaryAxisIsX {
            guard hx > 0.25 * tileSize && hx < 0.88 * tileSize && abs(hy) < 0.35 * tileSize else {
                return (fallbackX, fallbackY)
            }
        } else {
            guard hy > 0.25 * tileSize && hy < 0.88 * tileSize && abs(hx) < 0.35 * tileSize else {
                return (fallbackX, fallbackY)
            }
        }
        return (hx, hy)
    }

    private static func buildPyramid(from luma: [Float], size: Int) -> TilePyramid {
        let l1 = downsample2x(luma, size: size)
        let s1 = size / 2
        let l2 = downsample2x(l1, size: s1)
        let s2 = s1 / 2
        let l3 = downsample2x(l2, size: s2)
        let s3 = s2 / 2
        return TilePyramid(levels: [luma, l1, l2, l3], sizes: [size, s1, s2, s3])
    }

    private static func downsample2x(_ src: [Float], size: Int) -> [Float] {
        let dstSize = size / 2
        var dst = [Float](repeating: 0, count: dstSize * dstSize)
        for y in 0..<dstSize {
            let sy = y * 2
            let row0 = sy * size
            let row1 = (sy + 1) * size
            let dRow = y * dstSize
            for x in 0..<dstSize {
                let sx = x * 2
                dst[dRow + x] = 0.25 * (src[row0 + sx] + src[row0 + sx + 1] + src[row1 + sx] + src[row1 + sx + 1])
            }
        }
        return dst
    }

    private static func registerPairHomography(
        srcIdx: Int,
        dstIdx: Int,
        src: TilePyramid,
        dst: TilePyramid,
        expectedDX: Float,
        expectedDY: Float,
        primaryAxisIsX: Bool,
        hasTrackedHint: Bool
    ) -> PairRegistration {
        let tileSize = src.sizes[0]
        let tileD = Double(tileSize)

        // Stage A: Coarse translation offset via multi-peak 1/8 -> 1/4 ZNCC.
        let coarse = findCoarseTranslation(
            src: src,
            dst: dst,
            expectedDX: expectedDX,
            expectedDY: expectedDY,
            primaryAxisIsX: primaryAxisIsX,
            hasTrackedHint: hasTrackedHint
        )

        // Stage B (Pass 1): Wide-search dense patch ZNCC across the overlap strip to estimate
        // initial handheld scale, roll, and perspective warp even under ±12% scale / ±6° roll.
        let pass1Matches = extractDensePatchCorrespondences(
            src: src,
            dst: dst,
            coarseDX: coarse.dx,
            coarseDY: coarse.dy,
            primaryAxisIsX: primaryAxisIsX
        )

        var currentH: Homography?
        var currentInliers: [Correspondence] = []
        var currentConf: Double = 0.05

        if pass1Matches.count >= 4,
           let fit1 = fitRobustHomography(matches: pass1Matches, tileSize: tileD) {
            currentH = fit1.homography
            currentInliers = fit1.inliers
            currentConf = fit1.confidence
        }

        // Stage C (Pass 2 — Iterative Warp & Sub-Pixel Refine):
        // Pre-warp `dst` into `src` space using Pass 1's homography so rotation, scale, and
        // keystone distortion are already removed inside every patch, then re-match 40 dense
        // patches with a tight search window and compose `H_final = deltaH * H_1`.
        if let h1 = currentH, let invH1 = h1.inverted() {
            let pass2Matches = extractWarpedRefinementCorrespondences(
                src: src,
                dst: dst,
                srcToDstInit: invH1,
                primaryAxisIsX: primaryAxisIsX
            )
            if pass2Matches.count >= 6,
               let fit2 = fitRobustHomography(matches: pass2Matches, tileSize: tileD),
               fit2.inliers.count >= max(6, currentInliers.count - 2) {
                currentH = fit2.homography
                currentInliers = fit2.inliers
                currentConf = max(currentConf, fit2.confidence)
            }
        }

        if let finalH = currentH, !currentInliers.isEmpty {
            return PairRegistration(
                srcIndex: srcIdx,
                dstIndex: dstIdx,
                dstToSrc: finalH,
                inliers: currentInliers,
                confidence: currentConf
            )
        }

        // Graceful fallback: pure translation + synthetic corner correspondences.
        let fallbackH = Homography.translation(Double(coarse.dx), Double(coarse.dy))
        let synth = syntheticOverlapCorrespondences(
            dx: Double(coarse.dx),
            dy: Double(coarse.dy),
            tileSize: tileD,
            weight: max(0.05, Double(coarse.score * coarse.score))
        )
        return PairRegistration(
            srcIndex: srcIdx,
            dstIndex: dstIdx,
            dstToSrc: fallbackH,
            inliers: synth,
            confidence: max(0.05, Double(coarse.score))
        )
    }

    private static func findCoarseTranslation(
        src: TilePyramid,
        dst: TilePyramid,
        expectedDX: Float,
        expectedDY: Float,
        primaryAxisIsX: Bool,
        hasTrackedHint: Bool
    ) -> (dx: Float, dy: Float, score: Float) {
        let s3 = src.sizes[3]
        let expX3 = Int((expectedDX / 8.0).rounded())
        let expY3 = Int((expectedDY / 8.0).rounded())

        let radPrimary = max(8, Int((Float(s3) * (hasTrackedHint ? 0.18 : 0.26)).rounded()))
        let radOrtho = max(6, Int((Float(s3) * (hasTrackedHint ? 0.16 : 0.20)).rounded()))
        let rx3 = primaryAxisIsX ? radPrimary : radOrtho
        let ry3 = primaryAxisIsX ? radOrtho : radPrimary

        let minPrimary = max(4, Int((Float(s3) * 0.25).rounded()))
        let maxPrimary = max(minPrimary + 4, Int((Float(s3) * 0.88).rounded()))

        let minDX = primaryAxisIsX ? max(minPrimary, expX3 - rx3) : max(-radOrtho, expX3 - rx3)
        let maxDX = primaryAxisIsX ? min(maxPrimary, expX3 + rx3) : min(radOrtho, expX3 + rx3)
        let minDY = primaryAxisIsX ? max(-radOrtho, expY3 - ry3) : max(minPrimary, expY3 - ry3)
        let maxDY = primaryAxisIsX ? min(radOrtho, expY3 + ry3) : min(maxPrimary, expY3 + ry3)

        let gridW = max(1, maxDX - minDX + 1)
        let gridH = max(1, maxDY - minDY + 1)
        let invRadSq = 1.0 / Float(max(1, rx3 * rx3 + ry3 * ry3))
        let stride3 = s3 > 128 ? 2 : 1
        let priorWeight: Float = hasTrackedHint ? 0.045 : 0.02

        var scoreGrid = [Float](repeating: -2.0, count: gridW * gridH)
        for gy in 0..<gridH {
            let dy = minDY + gy
            let row = gy * gridW
            for gx in 0..<gridW {
                let dx = minDX + gx
                let raw = znccScoreFull(src: src.levels[3], dst: dst.levels[3], size: s3, dx: dx, dy: dy, stride: stride3)
                let distSq = Float((dx - expX3) * (dx - expX3) + (dy - expY3) * (dy - expY3))
                scoreGrid[row + gx] = raw - priorWeight * distSq * invRadSq
            }
        }

        var localMaxPeaks: [(dx: Int, dy: Int, score: Float)] = []
        localMaxPeaks.reserveCapacity(32)
        for gy in 0..<gridH {
            let row = gy * gridW
            for gx in 0..<gridW {
                let val = scoreGrid[row + gx]
                if gx > 0 && scoreGrid[row + gx - 1] > val { continue }
                if gx + 1 < gridW && scoreGrid[row + gx + 1] > val { continue }
                if gy > 0 && scoreGrid[(gy - 1) * gridW + gx] > val { continue }
                if gy + 1 < gridH && scoreGrid[(gy + 1) * gridW + gx] > val { continue }
                localMaxPeaks.append((minDX + gx, minDY + gy, val))
            }
        }
        localMaxPeaks.sort { $0.score > $1.score }

        var topPeaks: [(dx: Int, dy: Int, score: Float)] = []
        topPeaks.reserveCapacity(8)
        for cand in localMaxPeaks {
            if !topPeaks.contains(where: { abs($0.dx - cand.dx) <= 3 && abs($0.dy - cand.dy) <= 3 }) {
                topPeaks.append(cand)
                if topPeaks.count >= 8 { break }
            }
        }
        if topPeaks.isEmpty {
            topPeaks.append((expX3, expY3, 0))
        }

        // Propagate top coarse peaks to 1/4 scale to disambiguate periodic patterns.
        let s2 = src.sizes[2]
        let expX2 = expectedDX * 0.25
        let expY2 = expectedDY * 0.25
        let invRad2Sq = 1.0 / Float(max(1, (rx3 * 2) * (rx3 * 2) + (ry3 * 2) * (ry3 * 2)))

        var bestX2 = Int(expX2.rounded())
        var bestY2 = Int(expY2.rounded())
        var bestScore2: Float = -2.0
        var bestRanked2: Float = -10.0

        for peak in topPeaks {
            let cx = peak.dx * 2
            let cy = peak.dy * 2
            for oy in -3...3 {
                let ty = cy + oy
                for ox in -3...3 {
                    let tx = cx + ox
                    let s = znccScoreFull(src: src.levels[2], dst: dst.levels[2], size: s2, dx: tx, dy: ty, stride: 2)
                    let d2x = Float(tx) - expX2
                    let d2y = Float(ty) - expY2
                    let ranked = s - (hasTrackedHint ? 0.035 : 0.015) * (d2x * d2x + d2y * d2y) * invRad2Sq
                    if ranked > bestRanked2 {
                        bestRanked2 = ranked
                        bestScore2 = s
                        bestX2 = tx
                        bestY2 = ty
                    }
                }
            }
        }

        if bestScore2 < 0.12 {
            return (expectedDX, expectedDY, 0.05)
        }
        return (Float(bestX2) * 4.0, Float(bestY2) * 4.0, bestScore2)
    }

    /// Places a grid of local patches across the overlap region and matches each patch independently
    /// at 1/4 -> 1/2 resolution with sub-pixel refinement so scale, rotation, and perspective tilt
    /// are measured directly across the entire overlap strip.
    private static func extractDensePatchCorrespondences(
        src: TilePyramid,
        dst: TilePyramid,
        coarseDX: Float,
        coarseDY: Float,
        primaryAxisIsX: Bool
    ) -> [Correspondence] {
        let s2 = src.sizes[2]  // 1/4 res (128..320)
        let s1 = src.sizes[1]  // 1/2 res (256..640)
        let lSrc2 = src.levels[2]
        let lDst2 = dst.levels[2]
        let lSrc1 = src.levels[1]
        let lDst1 = dst.levels[1]

        let dx2 = coarseDX * 0.25
        let dy2 = coarseDY * 0.25

        let halfPatch2 = max(9, s2 / 16)    // ~16 px at s2=256 (small enough to tolerate ±6° roll / ±12% scale)
        let searchRad2 = max(20, s2 / 7)    // ±23–36 px at 1/4 res => ±92–144 full-res px!

        // Compute safe overlap rectangle in src's 1/4-res space.
        let ovMinX = max(halfPatch2 + 2, Int(ceil(dx2)) + halfPatch2 + 2)
        let ovMaxX = min(s2 - halfPatch2 - 2, Int(floor(dx2)) + s2 - halfPatch2 - 2)
        let ovMinY = max(halfPatch2 + 2, Int(ceil(dy2)) + halfPatch2 + 2)
        let ovMaxY = min(s2 - halfPatch2 - 2, Int(floor(dy2)) + s2 - halfPatch2 - 2)

        guard ovMaxX > ovMinX + 4, ovMaxY > ovMinY + 4 else { return [] }

        let cols = primaryAxisIsX ? 4 : 7
        let rows = primaryAxisIsX ? 7 : 4
        var correspondences: [Correspondence] = []
        correspondences.reserveCapacity(cols * rows)

        let baseDX2 = Int(dx2.rounded())
        let baseDY2 = Int(dy2.rounded())
        let halfPatch1 = halfPatch2 * 2

        for r in 0..<rows {
            let ty = rows > 1 ? Float(r) / Float(rows - 1) : 0.5
            let srcCY2 = ovMinY + Int((ty * Float(ovMaxY - ovMinY)).rounded())
            for c in 0..<cols {
                let tx = cols > 1 ? Float(c) / Float(cols - 1) : 0.5
                let srcCX2 = ovMinX + Int((tx * Float(ovMaxX - ovMinX)).rounded())

                // Skip flat low-texture patches so they never inject noise.
                let srcStats = patchStats(img: lSrc2, size: s2, cx: srcCX2, cy: srcCY2, half: halfPatch2, stride: 2)
                guard srcStats.stdDev > 0.015 else { continue }

                // Expected patch center in dst's 1/4-res space.
                let expDstCX2 = srcCX2 - baseDX2
                let expDstCY2 = srcCY2 - baseDY2

                // Coarse search in dst around expected center (step 2 -> refine step 1).
                var bestDstX2 = expDstCX2
                var bestDstY2 = expDstCY2
                var bestS2: Float = -2.0

                var oy = -searchRad2
                while oy <= searchRad2 {
                    let cy = expDstCY2 + oy
                    if cy >= halfPatch2 && cy < s2 - halfPatch2 {
                        var ox = -searchRad2
                        while ox <= searchRad2 {
                            let cx = expDstCX2 + ox
                            if cx >= halfPatch2 && cx < s2 - halfPatch2 {
                                let sc = patchZNCC(
                                    src: lSrc2, dst: lDst2, size: s2,
                                    srcCX: srcCX2, srcCY: srcCY2,
                                    dstCX: cx, dstCY: cy,
                                    half: halfPatch2, stride: 2,
                                    srcMean: srcStats.mean, srcVar: srcStats.variance
                                )
                                if sc > bestS2 {
                                    bestS2 = sc
                                    bestDstX2 = cx
                                    bestDstY2 = cy
                                }
                            }
                            ox += 2
                        }
                    }
                    oy += 2
                }

                guard bestS2 >= 0.35 else { continue }

                // Step-1 refinement around best coarse match at 1/4 res.
                let cX2 = bestDstX2
                let cY2 = bestDstY2
                for oy in -2...2 {
                    let cy = cY2 + oy
                    guard cy >= halfPatch2 && cy < s2 - halfPatch2 else { continue }
                    for ox in -2...2 {
                        let cx = cX2 + ox
                        guard cx >= halfPatch2 && cx < s2 - halfPatch2 else { continue }
                        let sc = patchZNCC(
                            src: lSrc2, dst: lDst2, size: s2,
                            srcCX: srcCX2, srcCY: srcCY2,
                            dstCX: cx, dstCY: cy,
                            half: halfPatch2, stride: 1,
                            srcMean: nil, srcVar: nil
                        )
                        if sc > bestS2 {
                            bestS2 = sc
                            bestDstX2 = cx
                            bestDstY2 = cy
                        }
                    }
                }

                // Refine at 1/2 res (±3 px) + parabolic sub-pixel peak!
                let srcCX1 = srcCX2 * 2
                let srcCY1 = srcCY2 * 2
                let initDstX1 = bestDstX2 * 2
                let initDstY1 = bestDstY2 * 2

                let srcStats1 = patchStats(img: lSrc1, size: s1, cx: srcCX1, cy: srcCY1, half: halfPatch1, stride: 2)
                guard srcStats1.stdDev > 0.015 else { continue }

                var bestX1 = initDstX1
                var bestY1 = initDstY1
                var bestS1: Float = -2.0

                for oy in -3...3 {
                    let cy = initDstY1 + oy
                    guard cy >= halfPatch1 && cy < s1 - halfPatch1 else { continue }
                    for ox in -3...3 {
                        let cx = initDstX1 + ox
                        guard cx >= halfPatch1 && cx < s1 - halfPatch1 else { continue }
                        let sc = patchZNCC(
                            src: lSrc1, dst: lDst1, size: s1,
                            srcCX: srcCX1, srcCY: srcCY1,
                            dstCX: cx, dstCY: cy,
                            half: halfPatch1, stride: 2,
                            srcMean: srcStats1.mean, srcVar: srcStats1.variance
                        )
                        if sc > bestS1 {
                            bestS1 = sc
                            bestX1 = cx
                            bestY1 = cy
                        }
                    }
                }

                guard bestS1 >= 0.45 else { continue }

                // Parabolic sub-pixel interpolation at 1/2 res.
                let cL = patchZNCC(src: lSrc1, dst: lDst1, size: s1, srcCX: srcCX1, srcCY: srcCY1, dstCX: max(halfPatch1, bestX1 - 1), dstCY: bestY1, half: halfPatch1, stride: 2, srcMean: srcStats1.mean, srcVar: srcStats1.variance)
                let cR = patchZNCC(src: lSrc1, dst: lDst1, size: s1, srcCX: srcCX1, srcCY: srcCY1, dstCX: min(s1 - halfPatch1 - 1, bestX1 + 1), dstCY: bestY1, half: halfPatch1, stride: 2, srcMean: srcStats1.mean, srcVar: srcStats1.variance)
                let cU = patchZNCC(src: lSrc1, dst: lDst1, size: s1, srcCX: srcCX1, srcCY: srcCY1, dstCX: bestX1, dstCY: max(halfPatch1, bestY1 - 1), half: halfPatch1, stride: 2, srcMean: srcStats1.mean, srcVar: srcStats1.variance)
                let cD = patchZNCC(src: lSrc1, dst: lDst1, size: s1, srcCX: srcCX1, srcCY: srcCY1, dstCX: bestX1, dstCY: min(s1 - halfPatch1 - 1, bestY1 + 1), half: halfPatch1, stride: 2, srcMean: srcStats1.mean, srcVar: srcStats1.variance)

                let denX = cL - 2.0 * bestS1 + cR
                let subX: Float = abs(denX) > 1e-5 ? clamp(0.5 * (cL - cR) / denX, -0.5, 0.5) : 0
                let denY = cU - 2.0 * bestS1 + cD
                let subY: Float = abs(denY) > 1e-5 ? clamp(0.5 * (cU - cD) / denY, -0.5, 0.5) : 0

                // Scale coordinates from 1/2 res back to full tileSize space (+0.5 center alignment).
                correspondences.append(
                    Correspondence(
                        sx: Double(srcCX1) * 2.0 + 0.5,
                        sy: Double(srcCY1) * 2.0 + 0.5,
                        dx: Double(Float(bestX1) + subX) * 2.0 + 0.5,
                        dy: Double(Float(bestY1) + subY) * 2.0 + 0.5,
                        weight: Double(bestS1 * bestS1)
                    )
                )
            }
        }

        return correspondences
    }

    /// Pass-2 iterative warp-and-refine matcher: warps `dst` at 1/2 resolution into `src` space
    /// using Pass-1's homography so rotation, scale, and keystone are removed inside every patch,
    /// then matches 40 dense patches with a tight ±8 px window + parabolic sub-pixel interpolation.
    private static func extractWarpedRefinementCorrespondences(
        src: TilePyramid,
        dst: TilePyramid,
        srcToDstInit: Homography,
        primaryAxisIsX: Bool
    ) -> [Correspondence] {
        let s1 = src.sizes[1]  // 1/2 resolution (256..640)
        let lSrc1 = src.levels[1]
        let lDst1 = dst.levels[1]
        let maxDst1 = Float(s1 - 2)

        // Pre-warp `dst` into `src` 1/2-res coordinates (`NaN` outside valid dst bounds).
        var warpedDst1 = [Float](repeating: .nan, count: s1 * s1)
        var validMinX = s1, validMaxX = 0, validMinY = s1, validMaxY = 0

        for y in 0..<s1 {
            let yf = Float(y) * 2.0 + 0.5
            let row = y * s1
            for x in 0..<s1 {
                let xf = Float(x) * 2.0 + 0.5
                let pt = srcToDstInit.applyFloat(xf, yf)
                let dx1 = (pt.x - 0.5) * 0.5
                let dy1 = (pt.y - 0.5) * 0.5
                if dx1 >= 1.0 && dx1 <= maxDst1 && dy1 >= 1.0 && dy1 <= maxDst1 {
                    let x0 = Int(dx1), y0 = Int(dy1)
                    let fx = dx1 - Float(x0), fy = dy1 - Float(y0)
                    let i00 = y0 * s1 + x0
                    let v = lDst1[i00] * (1 - fx) * (1 - fy)
                        + lDst1[i00 + 1] * fx * (1 - fy)
                        + lDst1[i00 + s1] * (1 - fx) * fy
                        + lDst1[i00 + s1 + 1] * fx * fy
                    warpedDst1[row + x] = v
                    if x < validMinX { validMinX = x }
                    if x > validMaxX { validMaxX = x }
                    if y < validMinY { validMinY = y }
                    if y > validMaxY { validMaxY = y }
                }
            }
        }

        let halfPatch = max(14, s1 / 20)
        let searchRad = 8
        let margin = halfPatch + searchRad + 2

        let ovMinX = max(margin, validMinX + margin)
        let ovMaxX = min(s1 - margin - 1, validMaxX - margin)
        let ovMinY = max(margin, validMinY + margin)
        let ovMaxY = min(s1 - margin - 1, validMaxY - margin)
        guard ovMaxX > ovMinX + 4, ovMaxY > ovMinY + 4 else { return [] }

        let cols = primaryAxisIsX ? 5 : 8
        let rows = primaryAxisIsX ? 8 : 5
        var correspondences: [Correspondence] = []
        correspondences.reserveCapacity(cols * rows)

        for r in 0..<rows {
            let ty = rows > 1 ? Float(r) / Float(rows - 1) : 0.5
            let srcCY = ovMinY + Int((ty * Float(ovMaxY - ovMinY)).rounded())
            for c in 0..<cols {
                let tx = cols > 1 ? Float(c) / Float(cols - 1) : 0.5
                let srcCX = ovMinX + Int((tx * Float(ovMaxX - ovMinX)).rounded())

                // Ensure the entire search neighborhood around (srcCX, srcCY) is valid in warpedDst1.
                guard warpedDst1[(srcCY - margin + 2) * s1 + (srcCX - margin + 2)].isFinite,
                      warpedDst1[(srcCY - margin + 2) * s1 + (srcCX + margin - 2)].isFinite,
                      warpedDst1[(srcCY + margin - 2) * s1 + (srcCX - margin + 2)].isFinite,
                      warpedDst1[(srcCY + margin - 2) * s1 + (srcCX + margin - 2)].isFinite
                else { continue }

                let stats = patchStats(img: lSrc1, size: s1, cx: srcCX, cy: srcCY, half: halfPatch, stride: 2)
                guard stats.stdDev > 0.015 else { continue }

                var bestOX = 0
                var bestOY = 0
                var bestS: Float = -2.0

                // Coarse step-2 inside ±8 px, then step-1 inside ±2 px.
                var oy = -searchRad
                while oy <= searchRad {
                    var ox = -searchRad
                    while ox <= searchRad {
                        let sc = patchZNCC(
                            src: lSrc1, dst: warpedDst1, size: s1,
                            srcCX: srcCX, srcCY: srcCY,
                            dstCX: srcCX + ox, dstCY: srcCY + oy,
                            half: halfPatch, stride: 2,
                            srcMean: stats.mean, srcVar: stats.variance
                        )
                        if sc > bestS {
                            bestS = sc
                            bestOX = ox
                            bestOY = oy
                        }
                        ox += 2
                    }
                    oy += 2
                }

                let cOX = bestOX, cOY = bestOY
                for oy in -2...2 {
                    let tyO = cOY + oy
                    guard abs(tyO) <= searchRad else { continue }
                    for ox in -2...2 {
                        let txO = cOX + ox
                        guard abs(txO) <= searchRad else { continue }
                        let sc = patchZNCC(
                            src: lSrc1, dst: warpedDst1, size: s1,
                            srcCX: srcCX, srcCY: srcCY,
                            dstCX: srcCX + txO, dstCY: srcCY + tyO,
                            half: halfPatch, stride: 2,
                            srcMean: stats.mean, srcVar: stats.variance
                        )
                        if sc > bestS {
                            bestS = sc
                            bestOX = txO
                            bestOY = tyO
                        }
                    }
                }

                guard bestS >= 0.55 else { continue }

                // Parabolic sub-pixel peak at 1/2 resolution.
                let cL = patchZNCC(src: lSrc1, dst: warpedDst1, size: s1, srcCX: srcCX, srcCY: srcCY, dstCX: srcCX + bestOX - 1, dstCY: srcCY + bestOY, half: halfPatch, stride: 2, srcMean: stats.mean, srcVar: stats.variance)
                let cR = patchZNCC(src: lSrc1, dst: warpedDst1, size: s1, srcCX: srcCX, srcCY: srcCY, dstCX: srcCX + bestOX + 1, dstCY: srcCY + bestOY, half: halfPatch, stride: 2, srcMean: stats.mean, srcVar: stats.variance)
                let cU = patchZNCC(src: lSrc1, dst: warpedDst1, size: s1, srcCX: srcCX, srcCY: srcCY, dstCX: srcCX + bestOX, dstCY: srcCY + bestOY - 1, half: halfPatch, stride: 2, srcMean: stats.mean, srcVar: stats.variance)
                let cD = patchZNCC(src: lSrc1, dst: warpedDst1, size: s1, srcCX: srcCX, srcCY: srcCY, dstCX: srcCX + bestOX, dstCY: srcCY + bestOY + 1, half: halfPatch, stride: 2, srcMean: stats.mean, srcVar: stats.variance)

                let denX = cL - 2.0 * bestS + cR
                let subX: Float = abs(denX) > 1e-5 ? clamp(0.5 * (cL - cR) / denX, -0.5, 0.5) : 0
                let denY = cU - 2.0 * bestS + cD
                let subY: Float = abs(denY) > 1e-5 ? clamp(0.5 * (cU - cD) / denY, -0.5, 0.5) : 0

                // Convert matched point back through `srcToDstInit` into original full-res `dst` coords.
                let srcFullX = Double(srcCX) * 2.0 + 0.5
                let srcFullY = Double(srcCY) * 2.0 + 0.5
                let matchedWarpedX = Double(Float(srcCX + bestOX) + subX) * 2.0 + 0.5
                let matchedWarpedY = Double(Float(srcCY + bestOY) + subY) * 2.0 + 0.5
                let origDst = srcToDstInit.apply(matchedWarpedX, matchedWarpedY)

                // Verify back-projected dst point is valid.
                let tileD = Double(src.sizes[0])
                guard origDst.x >= 4 && origDst.x <= tileD - 4 && origDst.y >= 4 && origDst.y <= tileD - 4 else {
                    continue
                }

                correspondences.append(
                    Correspondence(
                        sx: srcFullX,
                        sy: srcFullY,
                        dx: origDst.x,
                        dy: origDst.y,
                        weight: Double(bestS * bestS)
                    )
                )
            }
        }

        return correspondences
    }

    private static func patchStats(
        img: [Float],
        size: Int,
        cx: Int,
        cy: Int,
        half: Int,
        stride: Int
    ) -> (mean: Float, variance: Float, stdDev: Float) {
        var sum: Float = 0
        var sumSq: Float = 0
        var n: Float = 0
        var y = cy - half
        let yEnd = cy + half
        let xStart = cx - half
        let xEnd = cx + half
        while y <= yEnd {
            let row = y * size
            var x = xStart
            while x <= xEnd {
                let v = img[row + x]
                sum += v
                sumSq += v * v
                n += 1
                x += stride
            }
            y += stride
        }
        guard n > 4 else { return (0, 0, 0) }
        let mean = sum / n
        let variance = max(0, sumSq - sum * mean)
        return (mean, variance, sqrt(variance / n))
    }

    private static func patchZNCC(
        src: [Float],
        dst: [Float],
        size: Int,
        srcCX: Int,
        srcCY: Int,
        dstCX: Int,
        dstCY: Int,
        half: Int,
        stride: Int,
        srcMean: Float?,
        srcVar: Float?
    ) -> Float {
        var sumA: Float = 0
        var sumB: Float = 0
        var sumAA: Float = 0
        var sumBB: Float = 0
        var sumAB: Float = 0
        var n: Float = 0

        var dy = -half
        while dy <= half {
            let sRow = (srcCY + dy) * size
            let dRow = (dstCY + dy) * size
            var dx = -half
            while dx <= half {
                let a = src[sRow + srcCX + dx]
                let b = dst[dRow + dstCX + dx]
                sumA += a
                sumB += b
                sumAA += a * a
                sumBB += b * b
                sumAB += a * b
                n += 1
                dx += stride
            }
            dy += stride
        }
        guard n > 8 else { return -1.0 }
        let invN = 1.0 / n
        let mA = srcMean ?? (sumA * invN)
        let mB = sumB * invN
        let vA = srcVar ?? max(0, sumAA - sumA * mA)
        let vB = max(0, sumBB - sumB * mB)
        let denom = sqrt(max(0, vA * vB))
        guard denom > 1e-5 else { return -1.0 }
        let cov = sumAB - sumA * mB
        return cov / denom
    }

    private static func znccScoreFull(
        src: [Float],
        dst: [Float],
        size: Int,
        dx: Int,
        dy: Int,
        stride: Int
    ) -> Float {
        let sxStart = max(0, dx)
        let sxEnd = min(size, size + dx)
        let syStart = max(0, dy)
        let syEnd = min(size, size + dy)

        let ovW = sxEnd - sxStart
        let ovH = syEnd - syStart
        let minOverlap = max(8, size / 9)
        guard ovW >= minOverlap && ovH >= minOverlap else { return -1.0 }

        var sumA: Double = 0
        var sumB: Double = 0
        var sumAA: Double = 0
        var sumBB: Double = 0
        var sumAB: Double = 0
        var n: Double = 0

        var sy = syStart
        while sy < syEnd {
            let srcRow = sy * size
            let dstRow = (sy - dy) * size
            var sx = sxStart
            while sx < sxEnd {
                let a = Double(src[srcRow + sx])
                let b = Double(dst[dstRow + (sx - dx)])
                sumA += a
                sumB += b
                sumAA += a * a
                sumBB += b * b
                sumAB += a * b
                n += 1.0
                sx += stride
            }
            sy += stride
        }

        guard n >= 24 else { return -1.0 }
        let invN = 1.0 / n
        let meanA = sumA * invN
        let meanB = sumB * invN
        let varA = sumAA - sumA * meanA
        let varB = sumBB - sumB * meanB
        let denom = sqrt(max(0.0, varA * varB))
        guard denom > 1e-6 else { return -1.0 }
        return Float((sumAB - sumA * meanB) / denom)
    }

    // MARK: - RANSAC Similarity & Normalized DLT 8-DOF Homography

    private static func fitRobustHomography(
        matches: [Correspondence],
        tileSize: Double
    ) -> (homography: Homography, inliers: [Correspondence], confidence: Double)? {
        let n = matches.count
        guard n >= 3 else { return nil }

        // 1. Deterministic RANSAC over all pairs (2 points define a 4-DOF similarity transform:
        //    scale, rotation, tx, ty) to reject gross outliers before 8-DOF homography fitting.
        var bestSimH: Homography?
        var bestSimInliers: [Int] = []
        var bestSimScore: Double = -1

        for i in 0..<n {
            for j in (i + 1)..<n {
                let p1 = matches[i]
                let p2 = matches[j]
                let ddx = p2.dx - p1.dx
                let ddy = p2.dy - p1.dy
                let distDstSq = ddx * ddx + ddy * ddy
                guard distDstSq > 64 * 64 else { continue }

                let dsx = p2.sx - p1.sx
                let dsy = p2.sy - p1.sy
                let a = (dsx * ddx + dsy * ddy) / distDstSq
                let b = (dsy * ddx - dsx * ddy) / distDstSq
                let scale = hypot(a, b)
                let angle = abs(atan2(b, a))
                guard scale >= 0.84 && scale <= 1.20 && angle <= 0.24 else { continue }

                let tx = p1.sx - (a * p1.dx - b * p1.dy)
                let ty = p1.sy - (b * p1.dx + a * p1.dy)
                let h = Homography(m: [a, -b, tx, b, a, ty, 0, 0, 1])

                var inliers: [Int] = []
                var score: Double = 0
                for k in 0..<n {
                    let pt = h.apply(matches[k].dx, matches[k].dy)
                    let err = hypot(pt.x - matches[k].sx, pt.y - matches[k].sy)
                    if err < 14.0 {
                        inliers.append(k)
                        score += matches[k].weight * (1.0 - err / 16.0)
                    }
                }
                if score > bestSimScore {
                    bestSimScore = score
                    bestSimInliers = inliers
                    bestSimH = h
                }
            }
        }

        guard let simH = bestSimH, bestSimInliers.count >= 3 else { return nil }
        let simMatches = bestSimInliers.map { matches[$0] }

        // Refit weighted least-squares similarity on all similarity inliers as a rock-solid baseline.
        let refinedSim = fitWeightedSimilarity(simMatches) ?? simH

        // 2. If we have >= 8 well-distributed inliers, upgrade to RANSAC + IRLS 8-DOF Homography
        //    to capture perspective keystone tilt in addition to scale & rotation!
        if simMatches.count >= 8 {
            var bestH: Homography?
            var bestInliers: [Correspondence] = []
            var bestScore: Double = -1

            // Deterministic pseudo-random 4-point sampling (120 iterations).
            var rng: UInt64 = 0x5A17_9C3D_2B81_4F09
            let mCount = simMatches.count
            for _ in 0..<120 {
                var idx = [Int]()
                idx.reserveCapacity(4)
                var attempts = 0
                while idx.count < 4 && attempts < 24 {
                    attempts += 1
                    rng = rng &* 6364136223846793005 &+ 1442695040888963407
                    let pick = Int((rng >> 33) % UInt64(mCount))
                    if !idx.contains(pick) { idx.append(pick) }
                }
                guard idx.count == 4 else { continue }
                let sample = idx.map { simMatches[$0] }
                guard let cand = fitNormalizedDLTHomography(sample),
                      cand.isPhysicallyValid(tileSize: tileSize)
                else { continue }

                var inliers: [Correspondence] = []
                var score: Double = 0
                for c in simMatches {
                    let pt = cand.apply(c.dx, c.dy)
                    let err = hypot(pt.x - c.sx, pt.y - c.sy)
                    if err < 3.0 {
                        inliers.append(c)
                        score += c.weight * (1.0 - err / 3.5)
                    }
                }
                if inliers.count >= 6 && score > bestScore {
                    bestScore = score
                    bestInliers = inliers
                    bestH = cand
                }
            }

            if bestInliers.count >= 8,
               let refinedH = fitNormalizedDLTHomography(bestInliers),
               refinedH.isPhysicallyValid(tileSize: tileSize) {
                // Verify refined homography actually reduces median error vs similarity.
                let errH = meanReprojectionError(refinedH, on: bestInliers)
                let errSim = meanReprojectionError(refinedSim, on: bestInliers)
                if errH <= errSim + 0.5 && errH < 5.0 {
                    let conf = min(1.0, Double(bestInliers.count) / 14.0) * max(0.2, 1.0 - errH / 10.0)
                    return (refinedH, bestInliers, conf)
                }
            }

            if let bestH, bestInliers.count >= 6, bestH.isPhysicallyValid(tileSize: tileSize) {
                let errH = meanReprojectionError(bestH, on: bestInliers)
                if errH < 5.0 {
                    let conf = min(1.0, Double(bestInliers.count) / 14.0) * max(0.2, 1.0 - errH / 10.0)
                    return (bestH, bestInliers, conf)
                }
            }
        }

        // Fall back cleanly to refined 4-DOF similarity transform (scale + rotation + translation).
        let tightened = simMatches.filter {
            let pt = refinedSim.apply($0.dx, $0.dy)
            return hypot(pt.x - $0.sx, pt.y - $0.sy) < 8.0
        }
        let finalInliers = tightened.count >= 3 ? tightened : simMatches
        let finalSim = fitWeightedSimilarity(finalInliers) ?? refinedSim
        let err = meanReprojectionError(finalSim, on: finalInliers)
        let conf = min(1.0, Double(finalInliers.count) / 12.0) * max(0.15, 1.0 - err / 12.0)
        return (finalSim, finalInliers, conf)
    }

    private static func fitWeightedSimilarity(_ pts: [Correspondence]) -> Homography? {
        guard pts.count >= 2 else { return nil }
        // Minimize Σ w * ((a*dx - b*dy + tx - sx)^2 + (b*dx + a*dy + ty - sy)^2)
        // Normal equations in 4 unknowns [a, b, tx, ty].
        var ata = [Double](repeating: 0, count: 16)
        var atb = [Double](repeating: 0, count: 4)

        for p in pts {
            let w = p.weight
            let r1 = [p.dx, -p.dy, 1.0, 0.0]
            let r2 = [p.dy,  p.dx, 0.0, 1.0]
            for i in 0..<4 {
                atb[i] += w * (r1[i] * p.sx + r2[i] * p.sy)
                for j in 0..<4 {
                    ata[i * 4 + j] += w * (r1[i] * r1[j] + r2[i] * r2[j])
                }
            }
        }
        for i in 0..<4 { ata[i * 4 + i] += 1e-8 }
        guard let sol = solveLinearSystem(ata, atb, n: 4) else { return nil }
        let scale = hypot(sol[0], sol[1])
        guard scale >= 0.82 && scale <= 1.22 else { return nil }
        return Homography(m: [sol[0], -sol[1], sol[2], sol[1], sol[0], sol[3], 0, 0, 1])
    }

    /// Hartley-normalized DLT homography solving `p_src ~ H * p_dst` (fixing `h[8] = 1` in normalized coords).
    private static func fitNormalizedDLTHomography(_ pts: [Correspondence]) -> Homography? {
        guard pts.count >= 4 else { return nil }

        // Normalize src and dst point sets to zero mean and mean distance sqrt(2).
        var meanSX = 0.0, meanSY = 0.0, meanDX = 0.0, meanDY = 0.0
        let invN = 1.0 / Double(pts.count)
        for p in pts {
            meanSX += p.sx; meanSY += p.sy
            meanDX += p.dx; meanDY += p.dy
        }
        meanSX *= invN; meanSY *= invN
        meanDX *= invN; meanDY *= invN

        var distS = 0.0, distD = 0.0
        for p in pts {
            distS += hypot(p.sx - meanSX, p.sy - meanSY)
            distD += hypot(p.dx - meanDX, p.dy - meanDY)
        }
        guard distS > 1e-3 && distD > 1e-3 else { return nil }
        let scaleS = sqrt(2.0) / (distS * invN)
        let scaleD = sqrt(2.0) / (distD * invN)

        // Assemble weighted 8×8 normal equations for [h0, h1, h2, h3, h4, h5, h6, h7] with h8 = 1.
        var ata = [Double](repeating: 0, count: 64)
        var atb = [Double](repeating: 0, count: 8)

        for p in pts {
            let x = (p.dx - meanDX) * scaleD
            let y = (p.dy - meanDY) * scaleD
            let u = (p.sx - meanSX) * scaleS
            let v = (p.sy - meanSY) * scaleS
            let w = p.weight

            // Row 1: x*h0 + y*h1 + 1*h2 - u*x*h6 - u*y*h7 = u
            let r1 = [x, y, 1.0, 0.0, 0.0, 0.0, -u * x, -u * y]
            // Row 2: x*h3 + y*h4 + 1*h5 - v*x*h6 - v*y*h7 = v
            let r2 = [0.0, 0.0, 0.0, x, y, 1.0, -v * x, -v * y]

            for i in 0..<8 {
                atb[i] += w * (r1[i] * u + r2[i] * v)
                let off = i * 8
                for j in i..<8 {
                    ata[off + j] += w * (r1[i] * r1[j] + r2[i] * r2[j])
                }
            }
        }
        for i in 0..<8 {
            for j in 0..<i { ata[i * 8 + j] = ata[j * 8 + i] }
            ata[i * 8 + i] += 1e-7
        }
        // Mild prior pulling perspective terms h6, h7 toward 0 to prevent wild extrapolation at far corners.
        ata[6 * 8 + 6] += 1e-3
        ata[7 * 8 + 7] += 1e-3

        guard let sol = solveLinearSystem(ata, atb, n: 8) else { return nil }
        let hNorm = Homography(m: [sol[0], sol[1], sol[2], sol[3], sol[4], sol[5], sol[6], sol[7], 1.0])

        // Denormalize: H = T_s^{-1} * H_norm * T_d
        let tD = Homography(m: [scaleD, 0, -scaleD * meanDX, 0, scaleD, -scaleD * meanDY, 0, 0, 1])
        let invTS = Homography(m: [1.0 / scaleS, 0, meanSX, 0, 1.0 / scaleS, meanSY, 0, 0, 1])
        return invTS.composed(with: hNorm.composed(with: tD))
    }

    private static func meanReprojectionError(_ h: Homography, on pts: [Correspondence]) -> Double {
        guard !pts.isEmpty else { return 0 }
        var sum = 0.0
        for p in pts {
            let q = h.apply(p.dx, p.dy)
            sum += hypot(q.x - p.sx, q.y - p.sy)
        }
        return sum / Double(pts.count)
    }

    private static func syntheticOverlapCorrespondences(
        dx: Double,
        dy: Double,
        tileSize: Double,
        weight: Double
    ) -> [Correspondence] {
        let sx0 = max(16.0, dx + 16.0)
        let sx1 = min(tileSize - 16.0, dx + tileSize - 16.0)
        let sy0 = max(16.0, dy + 16.0)
        let sy1 = min(tileSize - 16.0, dy + tileSize - 16.0)
        guard sx1 > sx0 + 16, sy1 > sy0 + 16 else { return [] }
        let pts = [(sx0, sy0), (sx1, sy0), (sx0, sy1), (sx1, sy1), ((sx0 + sx1) * 0.5, (sy0 + sy1) * 0.5)]
        return pts.map { Correspondence(sx: $0.0, sy: $0.1, dx: $0.0 - dx, dy: $0.1 - dy, weight: weight) }
    }

    // MARK: - Loop-Closure Discrepancy Detection & Edge Repair

    private static func repairLoopDiscrepancyIfNeeded(
        reg01: inout PairRegistration,
        reg12: inout PairRegistration,
        reg03: inout PairRegistration,
        reg32: inout PairRegistration,
        pyramids: [TilePyramid],
        tileSize: Double
    ) {
        let t1 = reg01.dstToSrc
        let t3 = reg03.dstToSrc
        let t2From1 = t1.composed(with: reg12.dstToSrc)
        let t2From3 = t3.composed(with: reg32.dstToSrc)

        let corners = [(0.0, 0.0), (tileSize, 0.0), (tileSize, tileSize), (0.0, tileSize)]
        var loopErr = 0.0
        for (cx, cy) in corners {
            let a = t2From1.apply(cx, cy)
            let b = t2From3.apply(cx, cy)
            loopErr += hypot(a.x - b.x, a.y - b.y)
        }
        loopErr *= 0.25
        guard loopErr > 8.0 else { return }

        // Evaluate direct warped overlap ZNCC for both paths across BOTH edges (1<->2 and 3<->2).
        guard let invT1 = t1.inverted(), let invT3 = t3.inverted() else { return }
        let h2To1FromPathB = invT1.composed(with: t2From3)
        let h2To3FromPathA = invT3.composed(with: t2From1)

        let scoreA = warpedOverlapZNCC(src: pyramids[1], dst: pyramids[2], dstToSrc: reg12.dstToSrc)
            + warpedOverlapZNCC(src: pyramids[3], dst: pyramids[2], dstToSrc: h2To3FromPathA)
        let scoreB = warpedOverlapZNCC(src: pyramids[1], dst: pyramids[2], dstToSrc: h2To1FromPathB)
            + warpedOverlapZNCC(src: pyramids[3], dst: pyramids[2], dstToSrc: reg32.dstToSrc)

        if scoreB >= scoreA, let invCand = h2To1FromPathB.inverted() {
            // Path B (0->3->2) wins -> re-refine edge 1->2 directly from the consistent loop!
            let matches = extractWarpedRefinementCorrespondences(
                src: pyramids[1],
                dst: pyramids[2],
                srcToDstInit: invCand,
                primaryAxisIsX: false
            )
            if matches.count >= 6, let fit = fitRobustHomography(matches: matches, tileSize: tileSize) {
                reg12 = PairRegistration(srcIndex: 1, dstIndex: 2, dstToSrc: fit.homography, inliers: fit.inliers, confidence: fit.confidence)
            } else {
                // Drop conflicting reg12 inliers so bundle adjustment doesn't get pulled off-course.
                reg12 = PairRegistration(srcIndex: 1, dstIndex: 2, dstToSrc: h2To1FromPathB, inliers: [], confidence: 0.05)
            }
        } else if let invCand = h2To3FromPathA.inverted() {
            // Path A (0->1->2) wins -> re-refine edge 3->2 directly from the consistent loop!
            let matches = extractWarpedRefinementCorrespondences(
                src: pyramids[3],
                dst: pyramids[2],
                srcToDstInit: invCand,
                primaryAxisIsX: true
            )
            if matches.count >= 6, let fit = fitRobustHomography(matches: matches, tileSize: tileSize) {
                reg32 = PairRegistration(srcIndex: 3, dstIndex: 2, dstToSrc: fit.homography, inliers: fit.inliers, confidence: fit.confidence)
            } else {
                reg32 = PairRegistration(srcIndex: 3, dstIndex: 2, dstToSrc: h2To3FromPathA, inliers: [], confidence: 0.05)
            }
        }
    }

    private static func warpedOverlapZNCC(
        src: TilePyramid,
        dst: TilePyramid,
        dstToSrc: Homography
    ) -> Double {
        guard let srcToDst = dstToSrc.inverted() else { return -1.0 }
        let s2 = src.sizes[2]  // 1/4 res for fast global overlap check
        let lSrc = src.levels[2]
        let lDst = dst.levels[2]
        let maxD = Float(s2 - 2)

        var sumA = 0.0, sumB = 0.0, sumAA = 0.0, sumBB = 0.0, sumAB = 0.0, n = 0.0
        for y in stride(from: 4, to: s2 - 4, by: 2) {
            let yf = Float(y) * 4.0 + 1.5
            let row = y * s2
            for x in stride(from: 4, to: s2 - 4, by: 2) {
                let xf = Float(x) * 4.0 + 1.5
                let pt = srcToDst.applyFloat(xf, yf)
                let dx2 = (pt.x - 1.5) * 0.25
                let dy2 = (pt.y - 1.5) * 0.25
                if dx2 >= 1 && dx2 <= maxD && dy2 >= 1 && dy2 <= maxD {
                    let a = Double(lSrc[row + x])
                    let b = Double(lDst[Int(dy2) * s2 + Int(dx2)])
                    sumA += a; sumB += b
                    sumAA += a * a; sumBB += b * b
                    sumAB += a * b
                    n += 1.0
                }
            }
        }
        guard n >= 64 else { return -1.0 }
        let invN = 1.0 / n
        let mA = sumA * invN, mB = sumB * invN
        let vA = max(0.0, sumAA - sumA * mA)
        let vB = max(0.0, sumBB - sumB * mB)
        let denom = sqrt(vA * vB)
        guard denom > 1e-5 else { return -1.0 }
        return (sumAB - sumA * mB) / denom
    }

    // MARK: - Global 4-Tile Levenberg-Marquardt Bundle Adjustment

    private static func bundleAdjustHomographies(
        reg01: PairRegistration,
        reg12: PairRegistration,
        reg03: PairRegistration,
        reg32: PairRegistration,
        tileSize: Double
    ) -> [Homography] {
        // Initialize global transforms (Tile 0 pinned to Identity).
        let t0 = Homography.identity
        let t1Init = reg01.dstToSrc
        let t3Init = reg03.dstToSrc
        let t2From1 = t1Init.composed(with: reg12.dstToSrc)
        let t2From3 = t3Init.composed(with: reg32.dstToSrc)
        let t2Init = (reg01.confidence * reg12.confidence >= reg03.confidence * reg32.confidence) ? t2From1 : t2From3

        var transforms = [t0, t1Init, t2Init, t3Init]
        let allRegs = [reg01, reg12, reg03, reg32]

        // Collect all pairwise correspondences across the 4 edges.
        struct GlobalMatch {
            let a: Int
            let b: Int
            let ax: Double
            let ay: Double
            let bx: Double
            let by: Double
            let w: Double
        }

        var matches: [GlobalMatch] = []
        for reg in allRegs {
            for c in reg.inliers {
                matches.append(
                    GlobalMatch(
                        a: reg.srcIndex,
                        b: reg.dstIndex,
                        ax: c.sx,
                        ay: c.sy,
                        bx: c.dx,
                        by: c.dy,
                        w: c.weight * max(0.15, reg.confidence)
                    )
                )
            }
        }
        guard matches.count >= 8 else { return transforms }

        // Normalize all coordinates by `1 / tileSize` so every coordinate is in `[0, 1]` and
        // every homography parameter h0..h7 is O(1) (condition number drops from ~10^10 to ~5!).
        let invS = 1.0 / max(1.0, tileSize)
        let normS = Homography(m: [invS, 0, 0, 0, invS, 0, 0, 0, 1])
        let denormS = Homography(m: [tileSize, 0, 0, 0, tileSize, 0, 0, 0, 1])

        let normTransforms = transforms.map { normS.composed(with: $0.composed(with: denormS)) }
        let normMatches = matches.map {
            GlobalMatch(
                a: $0.a, b: $0.b,
                ax: $0.ax * invS, ay: $0.ay * invS,
                bx: $0.bx * invS, by: $0.by * invS,
                w: $0.w
            )
        }

        // Pack 24 parameters for normalized T_1, T_2, T_3 (8 params each, h[8] fixed at 1.0).
        func pack(_ hs: [Homography]) -> [Double] {
            var p = [Double](repeating: 0, count: 24)
            for k in 1...3 {
                let base = (k - 1) * 8
                for i in 0..<8 { p[base + i] = hs[k].m[i] }
            }
            return p
        }

        func unpack(_ p: [Double]) -> [Homography] {
            var hs = [Homography.identity]
            for k in 1...3 {
                let base = (k - 1) * 8
                hs.append(Homography(m: [
                    p[base + 0], p[base + 1], p[base + 2],
                    p[base + 3], p[base + 4], p[base + 5],
                    p[base + 6], p[base + 7], 1.0
                ]))
            }
            return hs
        }

        let huberDelta = 3.0 * invS
        func evaluateCost(_ hs: [Homography]) -> Double {
            var cost = 0.0
            for m in normMatches {
                let pa = hs[m.a].apply(m.ax, m.ay)
                let pb = hs[m.b].apply(m.bx, m.by)
                let err = hypot(pa.x - pb.x, pa.y - pb.y)
                if err <= huberDelta {
                    cost += m.w * 0.5 * err * err
                } else {
                    cost += m.w * huberDelta * (err - 0.5 * huberDelta)
                }
            }
            return cost
        }

        // Exact analytical Jacobian of `proj(H, x, y)` w.r.t. the 8 normalized homography params.
        @inline(__always)
        func projJacobian(_ h: Homography, _ x: Double, _ y: Double) -> (px: Double, py: Double, jx: [Double], jy: [Double]) {
            let w = h.m[6] * x + h.m[7] * y + 1.0
            let invW = abs(w) > 1e-12 ? (1.0 / w) : 1.0
            let px = (h.m[0] * x + h.m[1] * y + h.m[2]) * invW
            let py = (h.m[3] * x + h.m[4] * y + h.m[5]) * invW
            let jx = [x * invW, y * invW, invW, 0, 0, 0, -px * x * invW, -px * y * invW]
            let jy = [0, 0, 0, x * invW, y * invW, invW, -py * x * invW, -py * y * invW]
            return (px, py, jx, jy)
        }

        var bestNorm = normTransforms
        var params = pack(bestNorm)
        var currentCost = evaluateCost(bestNorm)
        var lambda = 1e-3

        // 16 damped Levenberg-Marquardt iterations in well-conditioned [0, 1] space (~1 ms total).
        for _ in 0..<16 {
            let hs = unpack(params)
            var jtj = [Double](repeating: 0, count: 24 * 24)
            var jtr = [Double](repeating: 0, count: 24)

            for m in normMatches {
                let ja = projJacobian(hs[m.a], m.ax, m.ay)
                let jb = projJacobian(hs[m.b], m.bx, m.by)
                let rx = ja.px - jb.px
                let ry = ja.py - jb.py
                let err = hypot(rx, ry)
                let huberW = err > huberDelta ? (huberDelta / err) : 1.0
                let w = m.w * huberW

                var rowX = [Double](repeating: 0, count: 24)
                var rowY = [Double](repeating: 0, count: 24)
                if m.a > 0 {
                    let baseA = (m.a - 1) * 8
                    for i in 0..<8 {
                        rowX[baseA + i] += ja.jx[i]
                        rowY[baseA + i] += ja.jy[i]
                    }
                }
                if m.b > 0 {
                    let baseB = (m.b - 1) * 8
                    for i in 0..<8 {
                        rowX[baseB + i] -= jb.jx[i]
                        rowY[baseB + i] -= jb.jy[i]
                    }
                }

                let activeBlocks = [m.a, m.b].filter { $0 > 0 }
                for blkI in activeBlocks {
                    let bI = (blkI - 1) * 8
                    for i in bI..<(bI + 8) {
                        let rxi = rowX[i]
                        let ryi = rowY[i]
                        jtr[i] -= w * (rxi * rx + ryi * ry)
                        let iOff = i * 24
                        for blkJ in activeBlocks {
                            let bJ = (blkJ - 1) * 8
                            for j in bJ..<(bJ + 8) {
                                jtj[iOff + j] += w * (rxi * rowX[j] + ryi * rowY[j])
                            }
                        }
                    }
                }
            }

            // Mild Tikhonov prior on projective terms h6, h7 + LM diagonal damping.
            for k in 0..<3 {
                jtj[(k * 8 + 6) * 24 + (k * 8 + 6)] += 1e-4
                jtj[(k * 8 + 7) * 24 + (k * 8 + 7)] += 1e-4
            }
            for i in 0..<24 {
                let diag = max(jtj[i * 24 + i], 1e-6)
                jtj[i * 24 + i] += lambda * diag + 1e-9
            }

            guard let delta = solveLinearSystem(jtj, jtr, n: 24) else {
                lambda *= 10.0
                continue
            }

            var candParams = params
            for i in 0..<24 { candParams[i] += delta[i] }
            let candNorm = unpack(candParams)
            let candDenorm = candNorm.map { denormS.composed(with: $0.composed(with: normS)) }

            let allValid = (1...3).allSatisfy { candDenorm[$0].isPhysicallyValid(tileSize: tileSize) }
            let candCost = allValid ? evaluateCost(candNorm) : .greatestFiniteMagnitude

            if candCost < currentCost {
                params = candParams
                bestNorm = candNorm
                transforms = candDenorm
                let relImprove = (currentCost - candCost) / max(currentCost, 1e-12)
                currentCost = candCost
                lambda = max(1e-6, lambda * 0.35)
                if relImprove < 1e-6 { break }
            } else {
                lambda = min(1e4, lambda * 4.0)
            }
        }

        return transforms
    }

    // MARK: - Largest Fully-Covered Inscribed 1:1 Square (2D Coverage DP)

    private static func findLargestInscribedSquare(
        tileToCanvas: [Homography],
        canvasToTile: [Homography],
        tileSize: Int
    ) -> (originX: Float, originY: Float, size: Int)? {
        let tileD = Double(tileSize)
        let corners = [(0.0, 0.0), (tileD, 0.0), (tileD, tileD), (0.0, tileD)]

        var minX = Double.greatestFiniteMagnitude
        var maxX = -Double.greatestFiniteMagnitude
        var minY = Double.greatestFiniteMagnitude
        var maxY = -Double.greatestFiniteMagnitude

        for k in 0..<4 {
            for (cx, cy) in corners {
                let p = tileToCanvas[k].apply(cx, cy)
                minX = min(minX, p.x); maxX = max(maxX, p.x)
                minY = min(minY, p.y); maxY = max(maxY, p.y)
            }
        }

        let spanW = maxX - minX
        let spanH = maxY - minY
        guard spanW > tileD && spanH > tileD && spanW < tileD * 3.0 && spanH < tileD * 3.0 else {
            return nil
        }

        // Rasterize union coverage onto a 160×160 grid and find the largest 100%-covered square via DP.
        let gridN = 160
        let cellStep = max(spanW, spanH) / Double(gridN)
        let cols = max(1, Int(floor(spanW / cellStep)))
        let rows = max(1, Int(floor(spanH / cellStep)))
        let safeLo = 2.0
        let safeHi = tileD - 3.0

        var dp = [Int](repeating: 0, count: rows * cols)
        var bestSideCells = 0
        var bestEndCol = 0
        var bestEndRow = 0

        for r in 0..<rows {
            let cy = minY + (Double(r) + 0.5) * cellStep
            for c in 0..<cols {
                let cx = minX + (Double(c) + 0.5) * cellStep
                var covered = false
                for k in 0..<4 {
                    let pt = canvasToTile[k].apply(cx, cy)
                    if pt.x >= safeLo && pt.x <= safeHi && pt.y >= safeLo && pt.y <= safeHi {
                        covered = true
                        break
                    }
                }
                if covered {
                    let val: Int
                    if r == 0 || c == 0 {
                        val = 1
                    } else {
                        val = 1 + min(dp[(r - 1) * cols + c], min(dp[r * cols + (c - 1)], dp[(r - 1) * cols + (c - 1)]))
                    }
                    dp[r * cols + c] = val
                    if val > bestSideCells {
                        bestSideCells = val
                        bestEndCol = c
                        bestEndRow = r
                    }
                }
            }
        }

        // Inset by 1 coarse cell on each edge so every boundary pixel is guaranteed covered.
        guard bestSideCells >= 6 else { return nil }
        let startCol = bestEndCol - bestSideCells + 1
        let startRow = bestEndRow - bestSideCells + 1
        let insetOriginX = minX + (Double(startCol) + 1.0) * cellStep
        let insetOriginY = minY + (Double(startRow) + 1.0) * cellStep
        let insetSpan = Double(bestSideCells - 2) * cellStep
        let outSize = Int(floor(insetSpan))

        guard outSize >= max(256, Int(Double(tileSize) * 0.95)) else { return nil }
        return (Float(insetOriginX), Float(insetOriginY), outSize)
    }

    // MARK: - Linear-Space Overlap Gain Matching (Warped Coordinates)

    private static func computeWarpedLinearGains(
        buffers: [TileColorBuffers],
        outToTile: [Homography],
        tileSize: Int,
        outSize: Int
    ) -> [(r: Float, g: Float, b: Float)] {
        let pairs = [(0, 1), (1, 2), (0, 3), (3, 2)]
        var obsR: [(a: Int, b: Int, diff: Double)] = []
        var obsG: [(a: Int, b: Int, diff: Double)] = []
        var obsB: [(a: Int, b: Int, diff: Double)] = []

        let step = max(4, outSize / 128)
        let maxCoord = Float(tileSize - 2)

        for (a, b) in pairs {
            var logDiffR = 0.0, logDiffG = 0.0, logDiffB = 0.0
            var countR = 0.0, countG = 0.0, countB = 0.0
            let bufA = buffers[a]
            let bufB = buffers[b]
            let hA = outToTile[a]
            let hB = outToTile[b]

            var y = 0
            while y < outSize {
                let yf = Float(y)
                var x = 0
                while x < outSize {
                    let xf = Float(x)
                    let pa = hA.applyFloat(xf, yf)
                    if pa.x >= 1 && pa.x <= maxCoord && pa.y >= 1 && pa.y <= maxCoord {
                        let pb = hB.applyFloat(xf, yf)
                        if pb.x >= 1 && pb.x <= maxCoord && pb.y >= 1 && pb.y <= maxCoord {
                            let iA = Int(pa.y) * tileSize + Int(pa.x)
                            let iB = Int(pb.y) * tileSize + Int(pb.x)

                            let ra = bufA.rLin[iA], rb = bufB.rLin[iB]
                            if ra > 0.005 && rb > 0.005 && ra < 0.95 && rb < 0.95 {
                                logDiffR += log(Double(rb) / Double(ra))
                                countR += 1
                            }
                            let ga = bufA.gLin[iA], gb = bufB.gLin[iB]
                            if ga > 0.005 && gb > 0.005 && ga < 0.95 && gb < 0.95 {
                                logDiffG += log(Double(gb) / Double(ga))
                                countG += 1
                            }
                            let ba = bufA.bLin[iA], bb = bufB.bLin[iB]
                            if ba > 0.005 && bb > 0.005 && ba < 0.95 && bb < 0.95 {
                                logDiffB += log(Double(bb) / Double(ba))
                                countB += 1
                            }
                        }
                    }
                    x += step
                }
                y += step
            }

            if countR > 48 { obsR.append((a, b, logDiffR / countR)) }
            if countG > 48 { obsG.append((a, b, logDiffG / countG)) }
            if countB > 48 { obsB.append((a, b, logDiffB / countB)) }
        }

        let gR = solveZeroMeanLogGains(observations: obsR)
        let gG = solveZeroMeanLogGains(observations: obsG)
        let gB = solveZeroMeanLogGains(observations: obsB)

        return (0..<4).map { i in
            (
                r: clamp(Float(exp(gR[i])), 0.80, 1.25),
                g: clamp(Float(exp(gG[i])), 0.80, 1.25),
                b: clamp(Float(exp(gB[i])), 0.80, 1.25)
            )
        }
    }

    private static func solveZeroMeanLogGains(
        observations: [(a: Int, b: Int, diff: Double)]
    ) -> [Double] {
        guard !observations.isEmpty else { return [0, 0, 0, 0] }
        var g = [0.0, 0.0, 0.0, 0.0]
        let reg = 0.02
        for _ in 0..<24 {
            for i in 0..<4 {
                var num = 0.0
                var den = reg
                for obs in observations {
                    if obs.a == i {
                        num += g[obs.b] + obs.diff
                        den += 1.0
                    } else if obs.b == i {
                        num += g[obs.a] - obs.diff
                        den += 1.0
                    }
                }
                g[i] = num / den
            }
            let mean = (g[0] + g[1] + g[2] + g[3]) * 0.25
            for i in 0..<4 { g[i] -= mean }
        }
        return g
    }

    // MARK: - Minimum-Error DP Seam Finder (Warped Overlap Strips)

    private struct MosaicSeams {
        /// For each output row `y`, the optimal x coordinate separating Left tiles `{0, 3}` from Right `{1, 2}`.
        let verticalCutX: [Float]
        /// For each output column `x`, the optimal y coordinate separating Top tiles `{0, 1}` from Bottom `{3, 2}`.
        let horizontalCutY: [Float]
    }

    private static func computeMinimumErrorSeams(
        buffers: [TileColorBuffers],
        gains: [(r: Float, g: Float, b: Float)],
        outToTile: [Homography],
        tileSize: Int,
        outSize: Int
    ) -> MosaicSeams {
        // Compute seams on a fast 256×256 warped grid, then upsample smoothly to `outSize`.
        let gridN = min(256, outSize)
        let scale = Float(outSize) / Float(gridN)
        let maxCoord = Float(tileSize - 2)

        // Gain-adjusted sRGB luma per tile for seam cost evaluation.
        let tileLum: [[Float]] = (0..<4).map { k in
            let gY = 0.2126 * gains[k].r + 0.7152 * gains[k].g + 0.0722 * gains[k].b
            let gainSqrt = sqrt(max(0.1, gY))
            return buffers[k].luma.map { clamp($0 * gainSqrt, 0, 1) }
        }

        @inline(__always)
        func sampleTileLuma(_ k: Int, _ xf: Float, _ yf: Float) -> Float? {
            let pt = outToTile[k].applyFloat(xf, yf)
            guard pt.x >= 2 && pt.x <= maxCoord - 1 && pt.y >= 2 && pt.y <= maxCoord - 1 else {
                return nil
            }
            let x0 = Int(pt.x), y0 = Int(pt.y)
            let fx = pt.x - Float(x0), fy = pt.y - Float(y0)
            let lum = tileLum[k]
            let i00 = y0 * tileSize + x0
            let v = lum[i00] * (1 - fx) * (1 - fy)
                + lum[i00 + 1] * fx * (1 - fy)
                + lum[i00 + tileSize] * (1 - fx) * fy
                + lum[i00 + tileSize + 1] * fx * fy
            return v
        }

        // Pre-sample warped luma for all 4 tiles onto gridN × gridN (`NaN` where uncovered).
        var warped = [[Float]](repeating: [Float](repeating: .nan, count: gridN * gridN), count: 4)
        for gy in 0..<gridN {
            let yf = (Float(gy) + 0.5) * scale
            let row = gy * gridN
            for gx in 0..<gridN {
                let xf = (Float(gx) + 0.5) * scale
                for k in 0..<4 {
                    if let v = sampleTileLuma(k, xf, yf) {
                        warped[k][row + gx] = v
                    }
                }
            }
        }

        // 1. Vertical minimum-error seam `cutX[gy]` separating Left ({0, 3}) from Right ({1, 2}).
        let vCost = { (gx: Int, gy: Int) -> Float in
            let idx = gy * gridN + gx
            let lTop = warped[0][idx], lBot = warped[3][idx]
            let rTop = warped[1][idx], rBot = warped[2][idx]

            // Pick available left and right samples at (gx, gy).
            let hasLeft = lTop.isFinite || lBot.isFinite
            let hasRight = rTop.isFinite || rBot.isFinite
            guard hasLeft && hasRight else { return 1e5 }

            // Prefer points away from single-tile boundary cliff + minimum photometric & gradient diff.
            let leftVal: Float = (lTop.isFinite && lBot.isFinite) ? (0.5 * (lTop + lBot)) : (lTop.isFinite ? lTop : lBot)
            let rightVal: Float = (rTop.isFinite && rBot.isFinite) ? (0.5 * (rTop + rBot)) : (rTop.isFinite ? rTop : rBot)
            let diff = abs(leftVal - rightVal)

            // Add local gradient mismatch so seams avoid slicing across sharp brick/mortar edges.
            var gradDiff: Float = 0
            if gx > 0 && gx + 1 < gridN {
                let lL = warped[0][idx - 1].isFinite ? warped[0][idx - 1] : warped[3][idx - 1]
                let lR = warped[0][idx + 1].isFinite ? warped[0][idx + 1] : warped[3][idx + 1]
                let rL = warped[1][idx - 1].isFinite ? warped[1][idx - 1] : warped[2][idx - 1]
                let rR = warped[1][idx + 1].isFinite ? warped[1][idx + 1] : warped[2][idx + 1]
                if lL.isFinite && lR.isFinite && rL.isFinite && rR.isFinite {
                    gradDiff = abs((lR - lL) - (rR - rL))
                }
            }
            // Gentle centering bias toward mid-overlap.
            let centerBias = abs(Float(gx) / Float(gridN) - 0.5) * 0.04
            return diff * diff + 0.65 * gradDiff * gradDiff + centerBias
        }

        let cutXGrid = solveDPSeam(primaryLen: gridN, crossLen: gridN, cost: { p, c in vCost(c, p) })

        // 2. Horizontal minimum-error seam `cutY[gx]` separating Top ({0, 1}) from Bottom ({3, 2}).
        let hCost = { (gx: Int, gy: Int) -> Float in
            let idx = gy * gridN + gx
            let tLeft = warped[0][idx], tRight = warped[1][idx]
            let bLeft = warped[3][idx], bRight = warped[2][idx]

            let hasTop = tLeft.isFinite || tRight.isFinite
            let hasBot = bLeft.isFinite || bRight.isFinite
            guard hasTop && hasBot else { return 1e5 }

            let topVal: Float = (tLeft.isFinite && tRight.isFinite) ? (0.5 * (tLeft + tRight)) : (tLeft.isFinite ? tLeft : tRight)
            let botVal: Float = (bLeft.isFinite && bRight.isFinite) ? (0.5 * (bLeft + bRight)) : (bLeft.isFinite ? bLeft : bRight)
            let diff = abs(topVal - botVal)

            var gradDiff: Float = 0
            if gy > 0 && gy + 1 < gridN {
                let tU = warped[0][idx - gridN].isFinite ? warped[0][idx - gridN] : warped[1][idx - gridN]
                let tD = warped[0][idx + gridN].isFinite ? warped[0][idx + gridN] : warped[1][idx + gridN]
                let bU = warped[3][idx - gridN].isFinite ? warped[3][idx - gridN] : warped[2][idx - gridN]
                let bD = warped[3][idx + gridN].isFinite ? warped[3][idx + gridN] : warped[2][idx + gridN]
                if tU.isFinite && tD.isFinite && bU.isFinite && bD.isFinite {
                    gradDiff = abs((tD - tU) - (bD - bU))
                }
            }
            let centerBias = abs(Float(gy) / Float(gridN) - 0.5) * 0.04
            return diff * diff + 0.65 * gradDiff * gradDiff + centerBias
        }

        let cutYGrid = solveDPSeam(primaryLen: gridN, crossLen: gridN, cost: { p, c in hCost(p, c) })

        // Smooth and upsample seam curves to full `outSize`.
        let smoothXGrid = smooth1D(cutXGrid.map { (Float($0) + 0.5) * scale }, radius: 3)
        let smoothYGrid = smooth1D(cutYGrid.map { (Float($0) + 0.5) * scale }, radius: 3)

        let fullX = upsample1D(smoothXGrid, targetCount: outSize)
        let fullY = upsample1D(smoothYGrid, targetCount: outSize)
        return MosaicSeams(verticalCutX: fullX, horizontalCutY: fullY)
    }

    /// Standard Efros-Freeman minimum-cost 8-connected DP path across `primaryLen` steps.
    private static func solveDPSeam(
        primaryLen: Int,
        crossLen: Int,
        cost: (Int, Int) -> Float
    ) -> [Int] {
        var dp = [Float](repeating: 0, count: primaryLen * crossLen)
        var back = [Int](repeating: 0, count: primaryLen * crossLen)

        for c in 0..<crossLen {
            dp[c] = cost(0, c)
            back[c] = c
        }

        let stepPenalty: Float = 0.002
        for p in 1..<primaryLen {
            let prevRow = (p - 1) * crossLen
            let currRow = p * crossLen
            for c in 0..<crossLen {
                var bestPrev = c
                var bestVal = dp[prevRow + c]
                if c > 0 {
                    let v = dp[prevRow + c - 1] + stepPenalty
                    if v < bestVal { bestVal = v; bestPrev = c - 1 }
                }
                if c + 1 < crossLen {
                    let v = dp[prevRow + c + 1] + stepPenalty
                    if v < bestVal { bestVal = v; bestPrev = c + 1 }
                }
                dp[currRow + c] = cost(p, c) + bestVal
                back[currRow + c] = bestPrev
            }
        }

        var bestEnd = crossLen / 2
        var bestTotal = Float.greatestFiniteMagnitude
        let lastRow = (primaryLen - 1) * crossLen
        for c in 0..<crossLen {
            if dp[lastRow + c] < bestTotal {
                bestTotal = dp[lastRow + c]
                bestEnd = c
            }
        }

        var path = [Int](repeating: bestEnd, count: primaryLen)
        var cur = bestEnd
        for p in stride(from: primaryLen - 1, through: 0, by: -1) {
            path[p] = cur
            cur = back[p * crossLen + cur]
        }
        return path
    }

    private static func smooth1D(_ input: [Float], radius: Int) -> [Float] {
        let n = input.count
        guard n > 2, radius > 0 else { return input }
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            var sum: Float = 0
            var cnt: Float = 0
            for d in -radius...radius {
                let idx = min(max(0, i + d), n - 1)
                sum += input[idx]
                cnt += 1
            }
            out[i] = sum / cnt
        }
        return out
    }

    private static func upsample1D(_ input: [Float], targetCount: Int) -> [Float] {
        let n = input.count
        guard n > 1 else { return [Float](repeating: input.first ?? 0, count: targetCount) }
        var out = [Float](repeating: 0, count: targetCount)
        let ratio = Float(n - 1) / Float(max(1, targetCount - 1))
        for i in 0..<targetCount {
            let pos = Float(i) * ratio
            let i0 = min(Int(pos), n - 1)
            let i1 = min(i0 + 1, n - 1)
            let f = pos - Float(i0)
            out[i] = input[i0] * (1.0 - f) + input[i1] * f
        }
        return out
    }

    // MARK: - 3-Band Laplacian Decomposition

    private static func decomposeThreeBands(
        _ channel: [Float],
        size: Int,
        rMid: Int,
        rLow: Int
    ) -> (low: [Float], mid: [Float], high: [Float]) {
        let count = size * size
        let midPlusLow = separableBoxBlur(channel, width: size, height: size, radius: rMid)
        let low = separableBoxBlur(channel, width: size, height: size, radius: rLow)

        var mid = [Float](repeating: 0, count: count)
        var high = [Float](repeating: 0, count: count)
        for i in 0..<count {
            high[i] = channel[i] - midPlusLow[i]
            mid[i] = midPlusLow[i] - low[i]
        }
        return (low, mid, high)
    }

    // MARK: - Synchronized Warped Metric Depth Stitching

    private static func stitchWarpedDepthFields(
        tiles: [CapturedSurfaceData],
        cropRects: [CGRect],
        outToTile: [Homography],
        seams: MosaicSeams,
        colorTileSize: Int,
        outColorSize: Int
    ) -> DepthField? {
        var minDepthCropSide = Int.max
        for i in 0..<4 {
            guard let df = tiles[i].depthField, df.isValid else { return nil }
            let pxW = Int((cropRects[i].width * CGFloat(df.width)).rounded())
            let pxH = Int((cropRects[i].height * CGFloat(df.height)).rounded())
            minDepthCropSide = min(minDepthCropSide, min(pxW, pxH))
        }

        let depthTileSize = min(256, max(128, minDepthCropSide))
        let tileScale = Float(depthTileSize) / Float(colorTileSize)
        let outDepthSize = min(512, max(128, Int((Float(outColorSize) * tileScale).rounded())))
        let outColorPerDepth = Float(outColorSize) / Float(outDepthSize)

        var reliefs: [[Float]] = []
        reliefs.reserveCapacity(4)
        var baseDistanceMeters: Float = 0.65

        for k in 0..<4 {
            guard let df = tiles[k].depthField else { return nil }
            let (relief, meanD) = extractDetrendedDepthRelief(
                from: df,
                cropRect: cropRects[k],
                targetSize: depthTileSize
            )
            if k == 0 {
                baseDistanceMeters = clamp(meanD, 0.25, 4.0)
            }
            reliefs.append(relief)
        }

        // Match residual DC height offsets across warped overlaps.
        let offsets = computeWarpedDepthOffsets(
            reliefs: reliefs,
            outToTile: outToTile,
            colorTileSize: colorTileSize,
            depthTileSize: depthTileSize,
            outColorSize: outColorSize
        )
        for k in 0..<4 {
            let off = offsets[k]
            for i in 0..<reliefs[k].count { reliefs[k][i] += off }
        }

        let rDepthLow = max(10, depthTileSize / 16)
        var lowBands: [[Float]] = []
        var highBands: [[Float]] = []
        for k in 0..<4 {
            let low = separableBoxBlur(reliefs[k], width: depthTileSize, height: depthTileSize, radius: rDepthLow)
            var high = [Float](repeating: 0, count: reliefs[k].count)
            for i in 0..<reliefs[k].count { high[i] = reliefs[k][i] - low[i] }
            lowBands.append(low)
            highBands.append(high)
        }

        let invSigmaHigh = 1.0 / max(4.0, Float(outColorSize) * 0.006)
        let invSigmaLow = 1.0 / max(32.0, Float(outColorSize) * 0.075)
        let maxDepthCoord = Float(depthTileSize - 1) - 1e-4

        var outDepth = [Float](repeating: baseDistanceMeters, count: outDepthSize * outDepthSize)
        var minD: Float = .greatestFiniteMagnitude
        var maxD: Float = -.greatestFiniteMagnitude

        var tx = [Float](repeating: 0, count: 4)
        var ty = [Float](repeating: 0, count: 4)
        var taper = [Float](repeating: 0, count: 4)
        var wL = [Float](repeating: 0, count: 4)
        var wH = [Float](repeating: 0, count: 4)

        for y in 0..<outDepthSize {
            let cy = (Float(y) + 0.5) * outColorPerDepth
            let seamX = seams.verticalCutX[min(Int(cy), outColorSize - 1)]
            let row = y * outDepthSize

            for x in 0..<outDepthSize {
                let cx = (Float(x) + 0.5) * outColorPerDepth
                let seamY = seams.horizontalCutY[min(Int(cx), outColorSize - 1)]

                var activeMask = 0
                for k in 0..<4 {
                    let ptColor = outToTile[k].applyFloat(cx, cy)
                    let lx = ptColor.x * tileScale
                    let ly = ptColor.y * tileScale
                    if lx >= 0 && lx <= maxDepthCoord && ly >= 0 && ly <= maxDepthCoord {
                        tx[k] = lx
                        ty[k] = ly
                        let dEdge = min(min(lx, maxDepthCoord - lx), min(ly, maxDepthCoord - ly))
                        taper[k] = clamp(dEdge * 0.25, 0.001, 1.0)
                        activeMask |= (1 << k)
                    } else {
                        taper[k] = 0
                    }
                }

                let dX = cx - seamX
                let dY = cy - seamY
                let rH = fastSigmoid(dX * invSigmaHigh)
                let bH = fastSigmoid(dY * invSigmaHigh)
                let rL = fastSigmoid(dX * invSigmaLow)
                let bL = fastSigmoid(dY * invSigmaLow)

                wH[0] = (1 - rH) * (1 - bH) * taper[0]
                wH[1] = rH * (1 - bH) * taper[1]
                wH[2] = rH * bH * taper[2]
                wH[3] = (1 - rH) * bH * taper[3]

                wL[0] = (1 - rL) * (1 - bL) * taper[0]
                wL[1] = rL * (1 - bL) * taper[1]
                wL[2] = rL * bL * taper[2]
                wL[3] = (1 - rL) * bL * taper[3]

                let sumH = wH[0] + wH[1] + wH[2] + wH[3]
                let sumL = wL[0] + wL[1] + wL[2] + wL[3]
                let invSumH = sumH > 1e-6 ? (1.0 / sumH) : 0
                let invSumL = sumL > 1e-6 ? (1.0 / sumL) : 0

                var reliefVal: Float = 0
                for k in 0..<4 where (activeMask & (1 << k)) != 0 {
                    let wl = wL[k] * invSumL
                    let wh = wH[k] * invSumH
                    let lx = tx[k], ly = ty[k]
                    let x0 = Int(lx), y0 = Int(ly)
                    let x1 = min(x0 + 1, depthTileSize - 1)
                    let y1 = min(y0 + 1, depthTileSize - 1)
                    let fx = lx - Float(x0), fy = ly - Float(y0)

                    let i00 = y0 * depthTileSize + x0
                    let i10 = y0 * depthTileSize + x1
                    let i01 = y1 * depthTileSize + x0
                    let i11 = y1 * depthTileSize + x1

                    let b00 = (1 - fx) * (1 - fy)
                    let b10 = fx * (1 - fy)
                    let b01 = (1 - fx) * fy
                    let b11 = fx * fy

                    let vL = lowBands[k][i00] * b00 + lowBands[k][i10] * b10 + lowBands[k][i01] * b01 + lowBands[k][i11] * b11
                    let vH = highBands[k][i00] * b00 + highBands[k][i10] * b10 + highBands[k][i01] * b01 + highBands[k][i11] * b11
                    reliefVal += wl * vL + wh * vH
                }

                let dMeters = max(0.05, baseDistanceMeters - reliefVal)
                outDepth[row + x] = dMeters
                minD = min(minD, dMeters)
                maxD = max(maxD, dMeters)
            }
        }

        guard maxD > minD + 1e-6 else { return nil }
        return DepthField(
            width: outDepthSize,
            height: outDepthSize,
            values: outDepth,
            minValidDepth: minD,
            maxValidDepth: maxD
        )
    }

    private static func computeWarpedDepthOffsets(
        reliefs: [[Float]],
        outToTile: [Homography],
        colorTileSize: Int,
        depthTileSize: Int,
        outColorSize: Int
    ) -> [Float] {
        let pairs = [(0, 1), (1, 2), (0, 3), (3, 2)]
        var observations: [(a: Int, b: Int, diff: Double)] = []
        let tileScale = Float(depthTileSize) / Float(colorTileSize)
        let maxDCoord = Float(depthTileSize - 2)
        let step = max(6, outColorSize / 96)

        for (a, b) in pairs {
            var diffSum = 0.0
            var count = 0.0
            var y = 0
            while y < outColorSize {
                let yf = Float(y)
                var x = 0
                while x < outColorSize {
                    let xf = Float(x)
                    let pa = outToTile[a].applyFloat(xf, yf)
                    let dax = pa.x * tileScale, day = pa.y * tileScale
                    if dax >= 1 && dax <= maxDCoord && day >= 1 && day <= maxDCoord {
                        let pb = outToTile[b].applyFloat(xf, yf)
                        let dbx = pb.x * tileScale, dby = pb.y * tileScale
                        if dbx >= 1 && dbx <= maxDCoord && dby >= 1 && dby <= maxDCoord {
                            let va = reliefs[a][Int(day) * depthTileSize + Int(dax)]
                            let vb = reliefs[b][Int(dby) * depthTileSize + Int(dbx)]
                            diffSum += Double(vb - va)
                            count += 1
                        }
                    }
                    x += step
                }
                y += step
            }
            if count > 16 {
                observations.append((a, b, diffSum / count))
            }
        }

        return solveZeroMeanLogGains(observations: observations).map { Float($0) }
    }

    private static func extractDetrendedDepthRelief(
        from depth: DepthField,
        cropRect: CGRect,
        targetSize: Int
    ) -> (relief: [Float], meanDepth: Float) {
        let count = targetSize * targetSize
        let srcW = depth.width
        let srcH = depth.height

        let cropOriginX = Float(cropRect.minX) * Float(srcW)
        let cropOriginY = Float(cropRect.minY) * Float(srcH)
        let cropSpanX = max(1.0, Float(cropRect.width) * Float(srcW))
        let cropSpanY = max(1.0, Float(cropRect.height) * Float(srcH))

        var samples = [Float](repeating: Float.nan, count: count)
        var validSum: Double = 0
        var validCount = 0

        for y in 0..<targetSize {
            let fy = cropOriginY + ((Float(y) + 0.5) / Float(targetSize)) * cropSpanY - 0.5
            let y0 = min(max(0, Int(floor(fy))), srcH - 1)
            let y1 = min(y0 + 1, srcH - 1)
            let wy = clamp(fy - Float(y0), 0, 1)

            for x in 0..<targetSize {
                let fx = cropOriginX + ((Float(x) + 0.5) / Float(targetSize)) * cropSpanX - 0.5
                let x0 = min(max(0, Int(floor(fx))), srcW - 1)
                let x1 = min(x0 + 1, srcW - 1)
                let wx = clamp(fx - Float(x0), 0, 1)

                let v00 = depth.values[y0 * srcW + x0]
                let v10 = depth.values[y0 * srcW + x1]
                let v01 = depth.values[y1 * srcW + x0]
                let v11 = depth.values[y1 * srcW + x1]

                var num: Float = 0
                var den: Float = 0
                let w00 = (1 - wx) * (1 - wy)
                let w10 = wx * (1 - wy)
                let w01 = (1 - wx) * wy
                let w11 = wx * wy

                if v00.isFinite && v00 > 0 { num += v00 * w00; den += w00 }
                if v10.isFinite && v10 > 0 { num += v10 * w10; den += w10 }
                if v01.isFinite && v01 > 0 { num += v01 * w01; den += w01 }
                if v11.isFinite && v11 > 0 { num += v11 * w11; den += w11 }

                if den > 0.001 {
                    let val = num / den
                    samples[y * targetSize + x] = val
                    validSum += Double(val)
                    validCount += 1
                }
            }
        }

        let meanDepth = validCount > 0 ? Float(validSum / Double(validCount)) : 0.65
        for i in 0..<count where !samples[i].isFinite {
            samples[i] = meanDepth
        }

        var ata = [Double](repeating: 0, count: 36)
        var atb = [Double](repeating: 0, count: 6)
        let invScale = 2.0 / Double(max(1, targetSize - 1))

        for y in stride(from: 0, to: targetSize, by: 2) {
            let v = Double(y) * invScale - 1.0
            let v2 = v * v
            let row = y * targetSize
            for x in stride(from: 0, to: targetSize, by: 2) {
                let u = Double(x) * invScale - 1.0
                let z = Double(samples[row + x])
                let basis = [1.0, u, v, u * u, u * v, v2]
                for r in 0..<6 {
                    let br = basis[r]
                    atb[r] += br * z
                    let rOff = r * 6
                    for c in r..<6 {
                        ata[rOff + c] += br * basis[c]
                    }
                }
            }
        }
        for r in 0..<6 {
            for c in 0..<r { ata[r * 6 + c] = ata[c * 6 + r] }
            ata[r * 6 + r] += 1e-6
        }

        let coeffs = solveLinearSystem(ata, atb, n: 6) ?? [Double(meanDepth), 0, 0, 0, 0, 0]
        var relief = [Float](repeating: 0, count: count)
        for y in 0..<targetSize {
            let v = Double(y) * invScale - 1.0
            let v2 = v * v
            let row = y * targetSize
            for x in 0..<targetSize {
                let u = Double(x) * invScale - 1.0
                let fitted = coeffs[0]
                    + coeffs[1] * u
                    + coeffs[2] * v
                    + coeffs[3] * u * u
                    + coeffs[4] * u * v
                    + coeffs[5] * v2
                relief[row + x] = Float(fitted) - samples[row + x]
            }
        }
        return (relief, meanDepth)
    }

    // MARK: - General Dense Linear Solver (Gaussian Elimination with Partial Pivoting)

    private static func solveLinearSystem(_ matrix: [Double], _ rhs: [Double], n: Int) -> [Double]? {
        var a = matrix
        var b = rhs

        for col in 0..<n {
            var pivotRow = col
            var maxVal = abs(a[col * n + col])
            for row in (col + 1)..<n {
                let v = abs(a[row * n + col])
                if v > maxVal {
                    maxVal = v
                    pivotRow = row
                }
            }
            guard maxVal > 1e-12 else { return nil }

            if pivotRow != col {
                for k in col..<n {
                    a.swapAt(col * n + k, pivotRow * n + k)
                }
                b.swapAt(col, pivotRow)
            }

            let pivot = a[col * n + col]
            for row in (col + 1)..<n {
                let factor = a[row * n + col] / pivot
                if factor == 0 { continue }
                for k in col..<n {
                    a[row * n + k] -= factor * a[col * n + k]
                }
                b[row] -= factor * b[col]
            }
        }

        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = b[row]
            for k in (row + 1)..<n {
                sum -= a[row * n + k] * x[k]
            }
            x[row] = sum / a[row * n + row]
        }
        return x
    }

    // MARK: - Pixel, Color Space & Filter Utilities

    private static let sRGBToLinearLUT: [Float] = (0..<256).map { i in
        let c = Float(i) / 255.0
        return c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
    }

    private static let linearToSRGBLUT: [Float] = (0...4096).map { i in
        let v = Float(i) / 4096.0
        return v <= 0.0031308 ? (v * 12.92) : (1.055 * pow(v, 1.0 / 2.4) - 0.055)
    }

    @inline(__always)
    private static func fastLinearToSRGB(_ c: Float) -> Float {
        let idx = Int(clamp(c, 0, 1) * 4096.0 + 0.5)
        return linearToSRGBLUT[idx]
    }

    @inline(__always)
    private static func fastSigmoid(_ x: Float) -> Float {
        let cx = clamp(x, -16.0, 16.0)
        return 1.0 / (1.0 + exp(-cx))
    }

    @inline(__always)
    private static func clamp(_ x: Float, _ lo: Float, _ hi: Float) -> Float {
        min(max(x, lo), hi)
    }

    private static func resolvedTileCropRect(for capture: CapturedSurfaceData) -> CGRect {
        if let rect = capture.normalizedCropRect,
           rect.width > 0.05, rect.height > 0.05,
           rect.minX.isFinite, rect.minY.isFinite,
           rect.width.isFinite, rect.height.isFinite {
            let x = min(max(0, rect.minX), 0.95)
            let y = min(max(0, rect.minY), 0.95)
            let w = min(rect.width, 1.0 - x)
            let h = min(rect.height, 1.0 - y)
            if w > 0.05 && h > 0.05 {
                return CGRect(x: x, y: y, width: w, height: h)
            }
        }

        let imgW = CGFloat(max(1, capture.colorImage.width))
        let imgH = CGFloat(max(1, capture.colorImage.height))
        let side = min(imgW, imgH)
        let normW = side / imgW
        let normH = side / imgH
        return CGRect(x: (1.0 - normW) * 0.5, y: (1.0 - normH) * 0.5, width: normW, height: normH)
    }

    private static func pixelCropRect(for cropRect: CGRect, width: Int, height: Int) -> CGRect {
        let pxX = min(max(0, Int((cropRect.minX * CGFloat(width)).rounded())), max(0, width - 1))
        let pxY = min(max(0, Int((cropRect.minY * CGFloat(height)).rounded())), max(0, height - 1))
        let pxW = min(max(1, Int((cropRect.width * CGFloat(width)).rounded())), width - pxX)
        let pxH = min(max(1, Int((cropRect.height * CGFloat(height)).rounded())), height - pxY)
        return CGRect(x: pxX, y: pxY, width: pxW, height: pxH)
    }

    private static func extractTileLinearRGB(
        from image: CGImage,
        cropRect: CGRect,
        targetSize: Int,
        tileIndex: Int
    ) throws -> (r: [Float], g: [Float], b: [Float], luma: [Float]) {
        let pxRect = pixelCropRect(for: cropRect, width: image.width, height: image.height)
        let cropped = image.cropping(to: pxRect) ?? image

        let bytesPerRow = targetSize * 4
        var rgba = [UInt8](repeating: 0, count: targetSize * bytesPerRow)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &rgba,
                  width: targetSize,
                  height: targetSize,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            throw StitchError.failedToExtractTile(tileIndex)
        }

        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: targetSize, height: targetSize))

        let count = targetSize * targetSize
        var r = [Float](repeating: 0, count: count)
        var g = [Float](repeating: 0, count: count)
        var b = [Float](repeating: 0, count: count)
        var luma = [Float](repeating: 0, count: count)
        let lut = sRGBToLinearLUT
        let inv255: Float = 1.0 / 255.0

        for i in 0..<count {
            let p = i * 4
            let r8 = rgba[p]
            let g8 = rgba[p + 1]
            let b8 = rgba[p + 2]
            r[i] = lut[Int(r8)]
            g[i] = lut[Int(g8)]
            b[i] = lut[Int(b8)]
            luma[i] = (0.2126 * Float(r8) + 0.7152 * Float(g8) + 0.0722 * Float(b8)) * inv255
        }

        return (r, g, b, luma)
    }

    private static func makeSRGBImage(from rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(rgba) as CFData)
        else {
            return nil
        }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func separableBoxBlur(
        _ input: [Float],
        width: Int,
        height: Int,
        radius: Int
    ) -> [Float] {
        guard radius > 0 else { return input }
        let rx = min(radius, width / 2 - 1)
        let ry = min(radius, height / 2 - 1)
        guard rx > 0 || ry > 0 else { return input }
        let pass1 = boxBlurPass(input, width: width, height: height, rx: max(0, rx), ry: max(0, ry))
        return boxBlurPass(pass1, width: width, height: height, rx: max(0, rx), ry: max(0, ry))
    }

    private static func boxBlurPass(
        _ input: [Float],
        width: Int,
        height: Int,
        rx: Int,
        ry: Int
    ) -> [Float] {
        let count = width * height
        var temp: [Float]

        if rx > 0 {
            temp = [Float](repeating: 0, count: count)
            let invW = 1.0 / Float(rx * 2 + 1)
            for y in 0..<height {
                let row = y * width
                var sum: Float = 0
                for dx in -rx...rx {
                    sum += input[row + min(max(dx, 0), width - 1)]
                }
                temp[row] = sum * invW
                for x in 1..<width {
                    let addX = min(x + rx, width - 1)
                    let remX = max(x - rx - 1, 0)
                    sum += input[row + addX] - input[row + remX]
                    temp[row + x] = sum * invW
                }
            }
        } else {
            temp = input
        }

        guard ry > 0 else { return temp }

        var output = [Float](repeating: 0, count: count)
        let invH = 1.0 / Float(ry * 2 + 1)
        for x in 0..<width {
            var sum: Float = 0
            for dy in -ry...ry {
                sum += temp[min(max(dy, 0), height - 1) * width + x]
            }
            output[x] = sum * invH
            for y in 1..<height {
                let addY = min(y + ry, height - 1)
                let remY = max(y - ry - 1, 0)
                sum += temp[addY * width + x] - temp[remY * width + x]
                output[y * width + x] = sum * invH
            }
        }
        return output
    }
}
