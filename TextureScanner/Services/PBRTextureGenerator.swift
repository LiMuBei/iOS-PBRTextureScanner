import CoreGraphics
import Foundation

/// High-performance CPU/CoreGraphics pipeline that converts a captured surface photo
/// and optional LiDAR/depth sensor buffer into a full set of Blender-ready PBR maps.
nonisolated struct PBRTextureGenerator: Sendable {

    enum GenerationError: LocalizedError {
        case failedToExtractPixels
        case failedToCreateImage(PBRMapType)

        var errorDescription: String? {
            switch self {
            case .failedToExtractPixels:
                "Could not extract pixel buffer from captured image."
            case .failedToCreateImage(let type):
                "Failed to render \(type.fullTitle) texture map."
            }
        }
    }

    /// Generates all 6 PBR texture maps off the main actor.
    func generate(
        from capture: CapturedSurfaceData,
        name: String,
        settings: PBRGenerationSettings
    ) async throws -> GeneratedPBRMaterial {
        try await Task.detached(priority: .userInitiated) {
            try Self.generateSync(from: capture, name: name, settings: settings)
        }.value
    }

    // MARK: - Core Pipeline

    private static func generateSync(
        from capture: CapturedSurfaceData,
        name: String,
        settings: PBRGenerationSettings
    ) throws -> GeneratedPBRMaterial {
        let size = settings.resolution.rawValue
        let count = size * size
        let wrap = settings.makeSeamless

        // When seamless tiling is enabled, oversample by the quilting overlap margin so
        // overlap-crop quilting outputs native `size x size` pixels with zero upscaling blur.
        let overlap: Int
        if wrap {
            let fraction = clamp(settings.seamlessBlendWidth, 0.10, 0.36)
            overlap = max(24, min(size / 2, Int((Float(size) * fraction).rounded())))
        } else {
            overlap = 0
        }
        let workSize = size + overlap
        let workCount = workSize * workSize

        try Task.checkCancellation()

        // 1. Resolve normalized crop rect (expanded symmetrically by the quilting overlap margin
        //    when seamless tiling is enabled so the post-quilt output matches the framed reticle)
        //    and resample the color photo into float RGB buffers at `workSize`.
        let expansionFactor = CGFloat(workSize) / CGFloat(size)
        let sampleCropRect = resolvedNormalizedCropRect(
            for: capture,
            expansionFactor: expansionFactor
        )
        let rgb = try extractSquareRGB(
            from: capture.colorImage,
            cropRect: sampleCropRect,
            targetSize: workSize
        )
        var rWork = rgb.r
        var gWork = rgb.g
        var bWork = rgb.b

        // 2. Pre-tiling flat-field illumination & color-cast equalization when seamless.
        // Eliminates large-scale lamp/window lighting ramps BEFORE quilting so tiled views
        // do not exhibit repeating bright/dark bands or checkerboard waves.
        if wrap && settings.seamlessLightingBalance > 0.01 {
            equalizeMacroIllumination(
                r: &rWork,
                g: &gWork,
                b: &bWork,
                size: workSize,
                strength: clamp(settings.seamlessLightingBalance, 0, 1)
            )
        }

        // Compute luminance in [0, 1].
        var workLuma = [Float](repeating: 0, count: workCount)
        for i in 0..<workCount {
            workLuma[i] = 0.2126 * rWork[i] + 0.7152 * gWork[i] + 0.0722 * bWork[i]
        }

        try Task.checkCancellation()

        // 3. Build fused height field combining quadratic-detrended sensor depth + micro-detail.
        let microRadius = max(3, workSize / 64)
        let lumaLow = separableBoxBlur(
            workLuma,
            width: workSize,
            height: workSize,
            radius: microRadius,
            wrapX: false,
            wrapY: false
        )
        var microDetail = [Float](repeating: 0, count: workCount)
        for i in 0..<workCount {
            microDetail[i] = workLuma[i] - lumaLow[i]
        }
        microDetail = normalizeRobust(microDetail, targetContrast: 1.0)

        var heightWork: [Float]
        if let depthField = capture.depthField, depthField.isValid {
            let detrended = detrendAndResampleDepth(
                depthField,
                cropRect: sampleCropRect,
                targetSize: workSize
            )
            var smoothDepth = separableBoxBlur(
                detrended,
                width: workSize,
                height: workSize,
                radius: max(1, workSize / 256),
                wrapX: false,
                wrapY: false
            )
            // Remove residual macro elevation drift so depth tiles without pillowing.
            if wrap {
                let macroDepth = separableBoxBlur(
                    smoothDepth,
                    width: workSize,
                    height: workSize,
                    radius: max(16, workSize / 6),
                    wrapX: false,
                    wrapY: false
                )
                for i in 0..<workCount {
                    smoothDepth[i] -= macroDepth[i]
                }
            }
            let normDepth = normalizeRobust(smoothDepth, targetContrast: 1.0)
            let weight = clamp(settings.depthWeight, 0, 1)
            heightWork = [Float](repeating: 0, count: workCount)
            for i in 0..<workCount {
                heightWork[i] = normDepth[i] * weight + microDetail[i] * (1.0 - weight)
            }
        } else {
            // Fallback when no depth sensor data is present: multi-scale luminance relief.
            let midRadius = max(8, workSize / 20)
            let lumaMid = separableBoxBlur(
                workLuma,
                width: workSize,
                height: workSize,
                radius: midRadius,
                wrapX: false,
                wrapY: false
            )
            var macroEst = [Float](repeating: 0, count: workCount)
            for i in 0..<workCount {
                macroEst[i] = workLuma[i] - lumaMid[i]
            }
            macroEst = normalizeRobust(macroEst, targetContrast: 1.0)
            heightWork = [Float](repeating: 0, count: workCount)
            for i in 0..<workCount {
                heightWork[i] = 0.65 * macroEst[i] + 0.35 * microDetail[i]
            }
        }

        try Task.checkCancellation()

        // 4. Seamless tiling via Efros & Freeman minimum-error quilting + 2-band Laplacian blend.
        // Applied identically to RGB and height so all 6 PBR maps remain 100% pixel-aligned
        // with zero ghosting, zero contrast collapse, and zero half-tile echo.
        var rChan: [Float]
        var gChan: [Float]
        var bChan: [Float]
        var height: [Float]

        if wrap {
            let quilted = makeSeamlessQuilt(
                r: rWork,
                g: gWork,
                b: bWork,
                height: heightWork,
                outputSize: size,
                overlap: overlap
            )
            rChan = quilted.r
            gChan = quilted.g
            bChan = quilted.b
            height = quilted.height
        } else {
            rChan = rWork
            gChan = gWork
            bChan = bWork
            height = heightWork
        }

        try Task.checkCancellation()

        // Recompute luminance on final `size x size` buffers.
        var luma = [Float](repeating: 0, count: count)
        for i in 0..<count {
            luma[i] = 0.2126 * rChan[i] + 0.7152 * gChan[i] + 0.0722 * bChan[i]
        }

        // 5. Medium-scale de-lighting to soften residual directional shadows on diffuse/albedo.
        if settings.delightStrength > 0.01 {
            let delightRadius = max(16, size / 12)
            let lowIllum = separableBoxBlur(
                luma,
                width: size,
                height: size,
                radius: delightRadius,
                wrapX: wrap,
                wrapY: wrap
            )
            var meanLuma: Float = 0
            for i in 0..<count { meanLuma += luma[i] }
            meanLuma /= Float(count)
            let strength = clamp(settings.delightStrength, 0, 1)

            for i in 0..<count {
                let targetRatio = meanLuma / max(lowIllum[i], 0.08)
                let clampedRatio = clamp(targetRatio, 0.55, 1.75)
                let gain = 1.0 + (clampedRatio - 1.0) * strength
                rChan[i] = clamp(rChan[i] * gain, 0, 1)
                gChan[i] = clamp(gChan[i] * gain, 0, 1)
                bChan[i] = clamp(bChan[i] * gain, 0, 1)
            }

            // Refresh luminance after de-lighting for roughness/specular consistency.
            for i in 0..<count {
                luma[i] = 0.2126 * rChan[i] + 0.7152 * gChan[i] + 0.0722 * bChan[i]
            }
        }

        // Normalize height with user bump contrast.
        let bump = normalizeRobust(height, targetContrast: settings.bumpContrast)

        try Task.checkCancellation()

        // 6. Generate Tangent-Space Normal Map (OpenGL +Y convention for Blender & RealityKit).
        let normalBytes = computeNormalMap(
            height: bump,
            size: size,
            strength: settings.normalStrength,
            wrap: wrap
        )

        try Task.checkCancellation()

        // 7. Generate Multi-Scale Cavity Ambient Occlusion Map.
        let ao = computeAmbientOcclusion(
            height: bump,
            size: size,
            strength: settings.aoStrength,
            wrap: wrap
        )

        try Task.checkCancellation()

        // 8. Generate Roughness & Specular Maps.
        let (roughness, specular) = computeRoughnessAndSpecular(
            height: bump,
            luma: luma,
            ao: ao,
            size: size,
            roughnessBase: settings.roughnessBase,
            roughnessContrast: settings.roughnessContrast,
            specularIntensity: settings.specularIntensity,
            wrap: wrap
        )

        try Task.checkCancellation()

        // 9. Convert all buffers into CGImages.
        let diffuseImage = try makeRGBImage(r: rChan, g: gChan, b: bChan, size: size, useSRGB: true)
        let normalImage = try makeRGBImage(fromInterleavedRGBA: normalBytes, size: size, useSRGB: false, mapType: .normal)
        let bumpImage = try makeGrayscaleImage(from: bump, size: size, mapType: .bump)
        let roughnessImage = try makeGrayscaleImage(from: roughness, size: size, mapType: .roughness)
        let specularImage = try makeGrayscaleImage(from: specular, size: size, mapType: .specular)
        let aoImage = try makeGrayscaleImage(from: ao, size: size, mapType: .ambientOcclusion)

        let maps: [PBRMapType: CGImage] = [
            .diffuse: diffuseImage,
            .normal: normalImage,
            .bump: bumpImage,
            .roughness: roughnessImage,
            .specular: specularImage,
            .ambientOcclusion: aoImage
        ]

        return GeneratedPBRMaterial(
            name: name,
            settings: settings,
            maps: maps,
            depthSourceLabel: capture.depthSourceLabel
        )
    }

    // MARK: - Pre-Tiling Flat-Field Illumination Equalization

    /// Removes low-frequency illumination ramps and directional color casts across the frame
    /// while preserving all fine and medium surface details.
    private static func equalizeMacroIllumination(
        r: inout [Float],
        g: inout [Float],
        b: inout [Float],
        size: Int,
        strength: Float
    ) {
        let count = size * size
        let macroRadius = max(24, size / 6)

        let rLow = separableBoxBlur(r, width: size, height: size, radius: macroRadius, wrapX: false, wrapY: false)
        let gLow = separableBoxBlur(g, width: size, height: size, radius: macroRadius, wrapX: false, wrapY: false)
        let bLow = separableBoxBlur(b, width: size, height: size, radius: macroRadius, wrapX: false, wrapY: false)

        var meanR: Double = 0
        var meanG: Double = 0
        var meanB: Double = 0
        for i in 0..<count {
            meanR += Double(r[i])
            meanG += Double(g[i])
            meanB += Double(b[i])
        }
        let invCount = 1.0 / Double(max(count, 1))
        let avgR = Float(meanR * invCount)
        let avgG = Float(meanG * invCount)
        let avgB = Float(meanB * invCount)
        let avgLuma = max(0.04, 0.2126 * avgR + 0.7152 * avgG + 0.0722 * avgB)

        let chromaStrength = strength * 0.70

        for i in 0..<count {
            let localLuma = max(0.04, 0.2126 * rLow[i] + 0.7152 * gLow[i] + 0.0722 * bLow[i])
            let lumaRatio = clamp(avgLuma / localLuma, 0.42, 2.35)
            let lumaGain = 1.0 + (lumaRatio - 1.0) * strength

            // Gentle per-channel white-balance leveling so warm/cool gradients don't repeat.
            let invLumaRatio = 1.0 / max(lumaRatio, 0.2)
            let rChroma = clamp((avgR / max(rLow[i], 0.04)) * invLumaRatio, 0.72, 1.38)
            let gChroma = clamp((avgG / max(gLow[i], 0.04)) * invLumaRatio, 0.72, 1.38)
            let bChroma = clamp((avgB / max(bLow[i], 0.04)) * invLumaRatio, 0.72, 1.38)

            let rGain = lumaGain * (1.0 + (rChroma - 1.0) * chromaStrength)
            let gGain = lumaGain * (1.0 + (gChroma - 1.0) * chromaStrength)
            let bGain = lumaGain * (1.0 + (bChroma - 1.0) * chromaStrength)

            r[i] = clamp(r[i] * rGain, 0, 1)
            g[i] = clamp(g[i] * gGain, 0, 1)
            b[i] = clamp(b[i] * bGain, 0, 1)
        }
    }

    // MARK: - Quadratic Depth Surface Detrending & Resampling

    /// Resolves the normalized `[0, 1] × [0, 1]` crop rectangle in upright image space.
    /// Uses `capture.normalizedCropRect` when present (live reticle capture) or the centered
    /// largest 1:1 square otherwise, expanding symmetrically around its center by `expansionFactor`
    /// while preserving the 1:1 aspect ratio and clamping inside `[0, 1] × [0, 1]`.
    static func resolvedNormalizedCropRect(
        for capture: CapturedSurfaceData,
        expansionFactor: CGFloat
    ) -> CGRect {
        let srcW = CGFloat(max(capture.colorImage.width, 1))
        let srcH = CGFloat(max(capture.colorImage.height, 1))

        let baseRect: CGRect
        if let rect = capture.normalizedCropRect,
           rect.minX.isFinite, rect.minY.isFinite,
           rect.width.isFinite, rect.height.isFinite,
           rect.width > 0.05, rect.height > 0.05 {
            baseRect = rect
        } else {
            let side = min(srcW, srcH)
            let nw = side / srcW
            let nh = side / srcH
            baseRect = CGRect(x: (1.0 - nw) * 0.5, y: (1.0 - nh) * 0.5, width: nw, height: nh)
        }

        let factor = max(1.0, expansionFactor)
        var ew = baseRect.width * factor
        var eh = baseRect.height * factor
        if ew > 1.0 || eh > 1.0 {
            let scale = min(1.0 / max(ew, 1e-6), 1.0 / max(eh, 1e-6))
            ew *= scale
            eh *= scale
        }

        let cx = baseRect.midX
        let cy = baseRect.midY
        let ex = min(max(0.0, cx - ew * 0.5), 1.0 - ew)
        let ey = min(max(0.0, cy - eh * 0.5), 1.0 - eh)
        return CGRect(x: ex, y: ey, width: ew, height: eh)
    }

    /// Fits a best-fit 2D quadratic surface z(u, v) = c0 + c1*u + c2*v + c3*u² + c4*u*v + c5*v²
    /// to the cropped region of the depth map to remove both camera tilt AND radial depth dome
    /// curvature (common in Dual-Wide stereo and LiDAR depth), inverts sign so protrusions are
    /// positive, and bilinearly resamples to `targetSize`.
    private static func detrendAndResampleDepth(
        _ depth: DepthField,
        cropRect: CGRect,
        targetSize: Int
    ) -> [Float] {
        let w = depth.width
        let h = depth.height
        let startX = Float(cropRect.minX) * Float(w)
        let startY = Float(cropRect.minY) * Float(h)
        let cropW = max(1.0, Float(cropRect.width) * Float(w))
        let cropH = max(1.0, Float(cropRect.height) * Float(h))

        let ix0 = max(0, min(w - 1, Int(floor(startX))))
        let iy0 = max(0, min(h - 1, Int(floor(startY))))
        let ix1 = max(ix0 + 1, min(w, Int(ceil(startX + cropW))))
        let iy1 = max(iy0 + 1, min(h, Int(ceil(startY + cropH))))
        let subW = ix1 - ix0
        let subH = iy1 - iy0

        // Accumulate 6x6 symmetric normal equations for least-squares quadratic surface fit.
        var normalMatrix = [[Double]](repeating: [Double](repeating: 0, count: 6), count: 6)
        var rhs = [Double](repeating: 0, count: 6)
        var validCount: Double = 0
        var sumZ: Double = 0

        let invSubW = 2.0 / Double(max(subW - 1, 1))
        let invSubH = 2.0 / Double(max(subH - 1, 1))
        for y in 0..<subH {
            let v = Double(y) * invSubH - 1.0
            let v2 = v * v
            let rowStart = (y + iy0) * w + ix0
            for x in 0..<subW {
                let z = depth.values[rowStart + x]
                guard z.isFinite, z > 0.02, z < 15.0 else { continue }
                let u = Double(x) * invSubW - 1.0
                let zd = Double(z)
                let basis = [1.0, u, v, u * u, u * v, v2]
                validCount += 1.0
                sumZ += zd
                for r in 0..<6 {
                    let br = basis[r]
                    rhs[r] += br * zd
                    for c in r..<6 {
                        normalMatrix[r][c] += br * basis[c]
                    }
                }
            }
        }
        for r in 0..<6 {
            for c in 0..<r {
                normalMatrix[r][c] = normalMatrix[c][r]
            }
        }

        let meanZ = validCount > 0 ? sumZ / validCount : 0
        let coeffs = solveLinearSystem(matrix: normalMatrix, rhs: rhs)
            ?? [meanZ, 0, 0, 0, 0, 0]

        // Detrend the cropped depth region.
        var detrendedSub = [Float](repeating: 0, count: subW * subH)
        for y in 0..<subH {
            let v = Double(y) * invSubH - 1.0
            let v2 = v * v
            let rowStart = (y + iy0) * w + ix0
            let dstRow = y * subW
            for x in 0..<subW {
                let z = depth.values[rowStart + x]
                if z.isFinite, z > 0.02, z < 15.0 {
                    let u = Double(x) * invSubW - 1.0
                    let fitZ =
                        coeffs[0]
                        + coeffs[1] * u
                        + coeffs[2] * v
                        + coeffs[3] * u * u
                        + coeffs[4] * u * v
                        + coeffs[5] * v2
                    // Closer points have smaller z -> higher relief -> negate residual.
                    detrendedSub[dstRow + x] = Float(fitZ - Double(z))
                } else {
                    detrendedSub[dstRow + x] = 0
                }
            }
        }

        // Bilinearly resample the cropped depth region to targetSize x targetSize using pixel-center alignment.
        var output = [Float](repeating: 0, count: targetSize * targetSize)
        let invTarget = 1.0 / Float(max(targetSize, 1))
        let maxLX = Float(subW - 1)
        let maxLY = Float(subH - 1)
        for ty in 0..<targetSize {
            let sy = startY + (Float(ty) + 0.5) * invTarget * cropH - 0.5
            let ly = clamp(sy - Float(iy0), 0, maxLY)
            let y0 = Int(ly)
            let y1 = min(y0 + 1, subH - 1)
            let fy = ly - Float(y0)
            let row0 = y0 * subW
            let row1 = y1 * subW
            let dstRow = ty * targetSize

            for tx in 0..<targetSize {
                let sx = startX + (Float(tx) + 0.5) * invTarget * cropW - 0.5
                let lx = clamp(sx - Float(ix0), 0, maxLX)
                let x0 = Int(lx)
                let x1 = min(x0 + 1, subW - 1)
                let fx = lx - Float(x0)

                let top = detrendedSub[row0 + x0] * (1 - fx) + detrendedSub[row0 + x1] * fx
                let bottom = detrendedSub[row1 + x0] * (1 - fx) + detrendedSub[row1 + x1] * fx
                output[dstRow + tx] = top * (1 - fy) + bottom * fy
            }
        }

        return output
    }

    /// Gaussian elimination with partial pivoting for small dense systems (e.g., 6x6 quadratic fit).
    private static func solveLinearSystem(matrix: [[Double]], rhs: [Double]) -> [Double]? {
        let n = rhs.count
        var a = matrix
        var b = rhs

        for col in 0..<n {
            var pivotRow = col
            var maxAbs = abs(a[col][col])
            for row in (col + 1)..<n {
                let v = abs(a[row][col])
                if v > maxAbs {
                    maxAbs = v
                    pivotRow = row
                }
            }
            guard maxAbs > 1e-11 else { return nil }
            if pivotRow != col {
                a.swapAt(col, pivotRow)
                b.swapAt(col, pivotRow)
            }

            let pivot = a[col][col]
            for row in (col + 1)..<n {
                let factor = a[row][col] / pivot
                for k in col..<n {
                    a[row][k] -= factor * a[col][k]
                }
                b[row] -= factor * b[col]
            }
        }

        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = b[row]
            for col in (row + 1)..<n {
                sum -= a[row][col] * x[col]
            }
            x[row] = sum / a[row][row]
        }
        return x
    }

    // MARK: - Overlap-Crop Minimum-Error Quilting + Multi-Band Seamless Tiling

    /// Produces a 100% seamlessly tileable `outputSize x outputSize` texture from an oversampled
    /// `(outputSize + overlap) x (outputSize + overlap)` source using Efros & Freeman minimum-error
    /// boundary cuts paired with 2-band Laplacian multi-band blending.
    ///
    /// Why this eliminates visible tiling artifacts:
    /// 1. Only ONE seam per axis (no half-tile echo or doubled features).
    /// 2. Dynamic programming routes each cut organically around surface features (wood grain,
    ///    stones, crevices) where both sides naturally match.
    /// 3. Low frequencies blend smoothly across the overlap while high-frequency detail switches
    ///    cleanly across a narrow 3–6px ribbon along the jagged cut — zero ghosting or blur bands.
    /// 4. Pass 2 enforces horizontal periodicity on the vertical cut (`|cutY[0] - cutY[W-1]| <= 1`)
    ///    so all four corners meet seamlessly.
    private static func makeSeamlessQuilt(
        r: [Float],
        g: [Float],
        b: [Float],
        height: [Float],
        outputSize: Int,
        overlap: Int
    ) -> (r: [Float], g: [Float], b: [Float], height: [Float]) {
        let workSize = outputSize + overlap

        // Pass 1: Horizontal quilt (`workSize x workSize` -> `outputSize x workSize`).
        let mid = quiltHorizontal(
            r: r,
            g: g,
            b: b,
            height: height,
            srcWidth: workSize,
            srcHeight: workSize,
            outputWidth: outputSize,
            overlap: overlap
        )

        // Pass 2: Periodic vertical quilt (`outputSize x workSize` -> `outputSize x outputSize`).
        return quiltVerticalPeriodic(
            r: mid.r,
            g: mid.g,
            b: mid.b,
            height: mid.height,
            width: outputSize,
            srcHeight: workSize,
            outputHeight: outputSize,
            overlap: overlap
        )
    }

    private static func quiltHorizontal(
        r: [Float],
        g: [Float],
        b: [Float],
        height: [Float],
        srcWidth: Int,
        srcHeight: Int,
        outputWidth: Int,
        overlap: Int
    ) -> (r: [Float], g: [Float], b: [Float], height: [Float]) {
        let stripCount = overlap * srcHeight

        // Extract left overlap strip A (`0 ..< overlap`) and right overlap strip B (`outputWidth ..< srcWidth`).
        // Output column 0 matches B(0, y) = I(outputWidth, y) which is adjacent to I(outputWidth - 1, y).
        // Output column overlap - 1 matches A(overlap - 1, y) = I(overlap - 1, y) which is adjacent to I(overlap, y).
        var aR = [Float](repeating: 0, count: stripCount)
        var aG = [Float](repeating: 0, count: stripCount)
        var aB = [Float](repeating: 0, count: stripCount)
        var aH = [Float](repeating: 0, count: stripCount)

        var bR = [Float](repeating: 0, count: stripCount)
        var bG = [Float](repeating: 0, count: stripCount)
        var bB = [Float](repeating: 0, count: stripCount)
        var bH = [Float](repeating: 0, count: stripCount)

        var rawCost = [Float](repeating: 0, count: stripCount)
        let invHalfOverlap = 2.0 / Float(max(overlap, 1))
        let halfOverlap = Float(overlap) * 0.5

        for y in 0..<srcHeight {
            let srcRow = y * srcWidth
            let stripRow = y * overlap
            for x in 0..<overlap {
                let idxA = srcRow + x
                let idxB = srcRow + outputWidth + x
                let sIdx = stripRow + x

                let ar = r[idxA]; let ag = g[idxA]; let ab = b[idxA]; let ah = height[idxA]
                let br = r[idxB]; let bg = g[idxB]; let bb = b[idxB]; let bh = height[idxB]

                aR[sIdx] = ar; aG[sIdx] = ag; aB[sIdx] = ab; aH[sIdx] = ah
                bR[sIdx] = br; bG[sIdx] = bg; bB[sIdx] = bb; bH[sIdx] = bh

                let dr = ar - br
                let dg = ag - bg
                let db = ab - bb
                let dh = ah - bh
                let centered = (Float(x) - halfOverlap) * invHalfOverlap
                rawCost[sIdx] = dr * dr + dg * dg + db * db + 0.35 * dh * dh + 0.0025 * centered * centered
            }
        }

        // Lightly smooth the mismatch cost so the cut aligns with coherent surface regions rather than sensor noise.
        let cost = separableBoxBlur(rawCost, width: overlap, height: srcHeight, radius: 1, wrapX: false, wrapY: false)

        // Dynamic programming minimum-error vertical seam `cutX[y]`.
        let margin = max(6, min(overlap / 5, overlap / 10 + 3))
        let xMin = margin
        let xMax = max(margin, overlap - 1 - margin)

        var dp = [Float](repeating: .greatestFiniteMagnitude, count: stripCount)
        var prevX = [Int](repeating: xMin, count: stripCount)

        for x in xMin...xMax {
            dp[x] = cost[x]
        }

        for y in 1..<srcHeight {
            let row = y * overlap
            let prevRow = (y - 1) * overlap
            for x in xMin...xMax {
                var bestVal = dp[prevRow + x]
                var bestPrev = x
                if x > xMin && dp[prevRow + x - 1] < bestVal {
                    bestVal = dp[prevRow + x - 1]
                    bestPrev = x - 1
                }
                if x < xMax && dp[prevRow + x + 1] < bestVal {
                    bestVal = dp[prevRow + x + 1]
                    bestPrev = x + 1
                }
                dp[row + x] = cost[row + x] + bestVal
                prevX[row + x] = bestPrev
            }
        }

        var cutX = [Int](repeating: overlap / 2, count: srcHeight)
        var bestEndX = xMin
        var bestEndCost = Float.greatestFiniteMagnitude
        let lastRow = (srcHeight - 1) * overlap
        for x in xMin...xMax {
            if dp[lastRow + x] < bestEndCost {
                bestEndCost = dp[lastRow + x]
                bestEndX = x
            }
        }
        cutX[srcHeight - 1] = bestEndX
        for y in stride(from: srcHeight - 1, through: 1, by: -1) {
            cutX[y - 1] = prevX[y * overlap + cutX[y]]
        }

        // 2-Band Laplacian multi-band blend inside `[0 ..< overlap]`.
        let bandRadius = max(6, overlap / 6)
        let aRLow = separableBoxBlur(aR, width: overlap, height: srcHeight, radius: bandRadius, wrapX: false, wrapY: false)
        let aGLow = separableBoxBlur(aG, width: overlap, height: srcHeight, radius: bandRadius, wrapX: false, wrapY: false)
        let aBLow = separableBoxBlur(aB, width: overlap, height: srcHeight, radius: bandRadius, wrapX: false, wrapY: false)
        let aHLow = separableBoxBlur(aH, width: overlap, height: srcHeight, radius: bandRadius, wrapX: false, wrapY: false)

        let bRLow = separableBoxBlur(bR, width: overlap, height: srcHeight, radius: bandRadius, wrapX: false, wrapY: false)
        let bGLow = separableBoxBlur(bG, width: overlap, height: srcHeight, radius: bandRadius, wrapX: false, wrapY: false)
        let bBLow = separableBoxBlur(bB, width: overlap, height: srcHeight, radius: bandRadius, wrapX: false, wrapY: false)
        let bHLow = separableBoxBlur(bH, width: overlap, height: srcHeight, radius: bandRadius, wrapX: false, wrapY: false)

        let highHalf = max(2.5, min(6.0, Float(margin) * 0.6))
        let lowSpan = max(Float(overlap) * 0.42, highHalf + 4.0)
        let maxPos = Float(overlap - 1)

        let outCount = outputWidth * srcHeight
        var outR = [Float](repeating: 0, count: outCount)
        var outG = [Float](repeating: 0, count: outCount)
        var outB = [Float](repeating: 0, count: outCount)
        var outH = [Float](repeating: 0, count: outCount)

        for y in 0..<srcHeight {
            let cut = Float(cutX[y])
            let srcRow = y * srcWidth
            let stripRow = y * overlap
            let dstRow = y * outputWidth

            let highL = max(0, cut - highHalf)
            let highR = min(maxPos, cut + highHalf)
            let lowL = max(0, cut - lowSpan)
            let lowR = min(maxPos, cut + lowSpan)

            for x in 0..<overlap {
                let fx = Float(x)
                let wHigh = smoothstep(edge0: highL, edge1: highR, x: fx)
                let wLow: Float
                if fx <= cut {
                    wLow = 0.5 * smoothstep(edge0: lowL, edge1: cut, x: fx)
                } else {
                    wLow = 0.5 + 0.5 * smoothstep(edge0: cut, edge1: lowR, x: fx)
                }

                let sIdx = stripRow + x
                let dIdx = dstRow + x

                let rVal = blendTwoBand(a: aR[sIdx], aLow: aRLow[sIdx], b: bR[sIdx], bLow: bRLow[sIdx], wLow: wLow, wHigh: wHigh)
                let gVal = blendTwoBand(a: aG[sIdx], aLow: aGLow[sIdx], b: bG[sIdx], bLow: bGLow[sIdx], wLow: wLow, wHigh: wHigh)
                let bVal = blendTwoBand(a: aB[sIdx], aLow: aBLow[sIdx], b: bB[sIdx], bLow: bBLow[sIdx], wLow: wLow, wHigh: wHigh)
                let hVal = blendTwoBand(a: aH[sIdx], aLow: aHLow[sIdx], b: bH[sIdx], bLow: bHLow[sIdx], wLow: wLow, wHigh: wHigh)

                outR[dIdx] = clamp(rVal, 0, 1)
                outG[dIdx] = clamp(gVal, 0, 1)
                outB[dIdx] = clamp(bVal, 0, 1)
                outH[dIdx] = hVal
            }

            // Copy remaining interior columns untouched.
            for x in overlap..<outputWidth {
                let dIdx = dstRow + x
                let sIdx = srcRow + x
                outR[dIdx] = r[sIdx]
                outG[dIdx] = g[sIdx]
                outB[dIdx] = b[sIdx]
                outH[dIdx] = height[sIdx]
            }
        }

        return (outR, outG, outB, outH)
    }

    private static func quiltVerticalPeriodic(
        r: [Float],
        g: [Float],
        b: [Float],
        height: [Float],
        width: Int,
        srcHeight: Int,
        outputHeight: Int,
        overlap: Int
    ) -> (r: [Float], g: [Float], b: [Float], height: [Float]) {
        let stripCount = width * overlap

        // Extract top overlap strip A (`0 ..< overlap`) and bottom overlap strip B (`outputHeight ..< srcHeight`).
        // Output row 0 matches B(x, 0) = mid(x, outputHeight) which is adjacent to mid(x, outputHeight - 1).
        // Output row overlap - 1 matches A(x, overlap - 1) which is adjacent to mid(x, overlap).
        var aR = [Float](repeating: 0, count: stripCount)
        var aG = [Float](repeating: 0, count: stripCount)
        var aB = [Float](repeating: 0, count: stripCount)
        var aH = [Float](repeating: 0, count: stripCount)

        var bR = [Float](repeating: 0, count: stripCount)
        var bG = [Float](repeating: 0, count: stripCount)
        var bB = [Float](repeating: 0, count: stripCount)
        var bH = [Float](repeating: 0, count: stripCount)

        var rawCost = [Float](repeating: 0, count: stripCount)
        let invHalfOverlap = 2.0 / Float(max(overlap, 1))
        let halfOverlap = Float(overlap) * 0.5

        for y in 0..<overlap {
            let srcRowA = y * width
            let srcRowB = (outputHeight + y) * width
            let stripRow = y * width
            let centered = (Float(y) - halfOverlap) * invHalfOverlap
            let bias = 0.0025 * centered * centered

            for x in 0..<width {
                let idxA = srcRowA + x
                let idxB = srcRowB + x
                let sIdx = stripRow + x

                let ar = r[idxA]; let ag = g[idxA]; let ab = b[idxA]; let ah = height[idxA]
                let br = r[idxB]; let bg = g[idxB]; let bb = b[idxB]; let bh = height[idxB]

                aR[sIdx] = ar; aG[sIdx] = ag; aB[sIdx] = ab; aH[sIdx] = ah
                bR[sIdx] = br; bG[sIdx] = bg; bB[sIdx] = bb; bH[sIdx] = bh

                let dr = ar - br
                let dg = ag - bg
                let db = ab - bb
                let dh = ah - bh
                rawCost[sIdx] = dr * dr + dg * dg + db * db + 0.35 * dh * dh + bias
            }
        }

        // Wrap horizontally when smoothing the cost so seam decisions stay periodic across corners.
        let cost = separableBoxBlur(rawCost, width: width, height: overlap, radius: 1, wrapX: true, wrapY: false)

        let margin = max(6, min(overlap / 5, overlap / 10 + 3))
        let yMin = margin
        let yMax = max(margin, overlap - 1 - margin)

        // Stage A: Two-cycle circular warm-up DP to find the globally optimal periodic seam height `yStar` at x = 0.
        var prevCol = [Float](repeating: .greatestFiniteMagnitude, count: overlap)
        var currCol = [Float](repeating: .greatestFiniteMagnitude, count: overlap)
        for y in yMin...yMax {
            prevCol[y] = cost[y * width]
        }

        let totalWarmupSteps = width * 2
        for step in 1..<totalWarmupSteps {
            let x = step % width
            for y in yMin...yMax {
                var best = prevCol[y]
                if y > yMin && prevCol[y - 1] < best { best = prevCol[y - 1] }
                if y < yMax && prevCol[y + 1] < best { best = prevCol[y + 1] }
                currCol[y] = cost[y * width + x] + best
            }
            swap(&prevCol, &currCol)
        }

        var yStar = yMin
        var bestWarmupCost = Float.greatestFiniteMagnitude
        for y in yMin...yMax {
            if prevCol[y] < bestWarmupCost {
                bestWarmupCost = prevCol[y]
                yStar = y
            }
        }

        // Stage B: Pinned periodic DP from `cutY[0] == yStar` to `cutY[width - 1] ∈ [yStar - 1, yStar + 1]`.
        var dp = [Float](repeating: .greatestFiniteMagnitude, count: width * overlap)
        var prevY = [Int](repeating: yStar, count: width * overlap)
        dp[yStar] = cost[yStar * width]

        for x in 1..<width {
            let colOffset = x * overlap
            let prevOffset = (x - 1) * overlap
            for y in yMin...yMax {
                var bestVal = dp[prevOffset + y]
                var bestPrev = y
                if y > yMin && dp[prevOffset + y - 1] < bestVal {
                    bestVal = dp[prevOffset + y - 1]
                    bestPrev = y - 1
                }
                if y < yMax && dp[prevOffset + y + 1] < bestVal {
                    bestVal = dp[prevOffset + y + 1]
                    bestPrev = y + 1
                }
                if bestVal < .greatestFiniteMagnitude * 0.5 {
                    dp[colOffset + y] = cost[y * width + x] + bestVal
                    prevY[colOffset + y] = bestPrev
                }
            }
        }

        var cutY = [Int](repeating: yStar, count: width)
        let lastColOffset = (width - 1) * overlap
        var bestEndY = yStar
        var bestEndCost = Float.greatestFiniteMagnitude
        for candidate in max(yMin, yStar - 1)...min(yMax, yStar + 1) {
            if dp[lastColOffset + candidate] < bestEndCost {
                bestEndCost = dp[lastColOffset + candidate]
                bestEndY = candidate
            }
        }
        cutY[width - 1] = bestEndY
        for x in stride(from: width - 1, through: 1, by: -1) {
            cutY[x - 1] = prevY[x * overlap + cutY[x]]
        }

        // 2-Band Laplacian multi-band blend with `wrapX: true` so horizontal corners stay 100% seamless.
        let bandRadius = max(6, overlap / 6)
        let aRLow = separableBoxBlur(aR, width: width, height: overlap, radius: bandRadius, wrapX: true, wrapY: false)
        let aGLow = separableBoxBlur(aG, width: width, height: overlap, radius: bandRadius, wrapX: true, wrapY: false)
        let aBLow = separableBoxBlur(aB, width: width, height: overlap, radius: bandRadius, wrapX: true, wrapY: false)
        let aHLow = separableBoxBlur(aH, width: width, height: overlap, radius: bandRadius, wrapX: true, wrapY: false)

        let bRLow = separableBoxBlur(bR, width: width, height: overlap, radius: bandRadius, wrapX: true, wrapY: false)
        let bGLow = separableBoxBlur(bG, width: width, height: overlap, radius: bandRadius, wrapX: true, wrapY: false)
        let bBLow = separableBoxBlur(bB, width: width, height: overlap, radius: bandRadius, wrapX: true, wrapY: false)
        let bHLow = separableBoxBlur(bH, width: width, height: overlap, radius: bandRadius, wrapX: true, wrapY: false)

        let highHalf = max(2.5, min(6.0, Float(margin) * 0.6))
        let lowSpan = max(Float(overlap) * 0.42, highHalf + 4.0)
        let maxPos = Float(overlap - 1)

        let outCount = width * outputHeight
        var outR = [Float](repeating: 0, count: outCount)
        var outG = [Float](repeating: 0, count: outCount)
        var outB = [Float](repeating: 0, count: outCount)
        var outH = [Float](repeating: 0, count: outCount)

        for y in 0..<overlap {
            let fy = Float(y)
            let row = y * width
            for x in 0..<width {
                let cut = Float(cutY[x])
                let highL = max(0, cut - highHalf)
                let highR = min(maxPos, cut + highHalf)
                let lowL = max(0, cut - lowSpan)
                let lowR = min(maxPos, cut + lowSpan)

                let wHigh = smoothstep(edge0: highL, edge1: highR, x: fy)
                let wLow: Float
                if fy <= cut {
                    wLow = 0.5 * smoothstep(edge0: lowL, edge1: cut, x: fy)
                } else {
                    wLow = 0.5 + 0.5 * smoothstep(edge0: cut, edge1: lowR, x: fy)
                }

                let idx = row + x
                let rVal = blendTwoBand(a: aR[idx], aLow: aRLow[idx], b: bR[idx], bLow: bRLow[idx], wLow: wLow, wHigh: wHigh)
                let gVal = blendTwoBand(a: aG[idx], aLow: aGLow[idx], b: bG[idx], bLow: bGLow[idx], wLow: wLow, wHigh: wHigh)
                let bVal = blendTwoBand(a: aB[idx], aLow: aBLow[idx], b: bB[idx], bLow: bBLow[idx], wLow: wLow, wHigh: wHigh)
                let hVal = blendTwoBand(a: aH[idx], aLow: aHLow[idx], b: bH[idx], bLow: bHLow[idx], wLow: wLow, wHigh: wHigh)

                outR[idx] = clamp(rVal, 0, 1)
                outG[idx] = clamp(gVal, 0, 1)
                outB[idx] = clamp(bVal, 0, 1)
                outH[idx] = hVal
            }
        }

        // Copy remaining interior rows untouched.
        for y in overlap..<outputHeight {
            let row = y * width
            for x in 0..<width {
                let idx = row + x
                outR[idx] = r[idx]
                outG[idx] = g[idx]
                outB[idx] = b[idx]
                outH[idx] = height[idx]
            }
        }

        return (outR, outG, outB, outH)
    }

    @inline(__always)
    private static func blendTwoBand(
        a: Float,
        aLow: Float,
        b: Float,
        bLow: Float,
        wLow: Float,
        wHigh: Float
    ) -> Float {
        let low = bLow * (1.0 - wLow) + aLow * wLow
        let high = (b - bLow) * (1.0 - wHigh) + (a - aLow) * wHigh
        return low + high
    }

    // MARK: - PBR Map Derivations

    /// Computes a tangent-space OpenGL (+Y) normal map using a 3x3 Scharr gradient operator.
    private static func computeNormalMap(
        height: [Float],
        size: Int,
        strength: Float,
        wrap: Bool
    ) -> [UInt8] {
        var bytes = [UInt8](repeating: 255, count: size * size * 4)
        let scale = strength * (Float(size) / 512.0) * 0.45

        @inline(__always)
        func sample(_ x: Int, _ y: Int) -> Float {
            let sx: Int
            let sy: Int
            if wrap {
                sx = (x + size) % size
                sy = (y + size) % size
            } else {
                sx = min(max(x, 0), size - 1)
                sy = min(max(y, 0), size - 1)
            }
            return height[sy * size + sx]
        }

        for y in 0..<size {
            let rowOffset = y * size * 4
            for x in 0..<size {
                let tl = sample(x - 1, y - 1)
                let t  = sample(x,     y - 1)
                let tr = sample(x + 1, y - 1)
                let l  = sample(x - 1, y)
                let r  = sample(x + 1, y)
                let bl = sample(x - 1, y + 1)
                let b  = sample(x,     y + 1)
                let br = sample(x + 1, y + 1)

                // Scharr 3x3 derivative (normalized by 1/32).
                let dx = ((3 * tr + 10 * r + 3 * br) - (3 * tl + 10 * l + 3 * bl)) * (1.0 / 32.0)
                let dy = ((3 * bl + 10 * b + 3 * br) - (3 * tl + 10 * t + 3 * tr)) * (1.0 / 32.0)

                // OpenGL +Y convention: +X right, +Y up (opposite of image +y downward).
                var nx = -dx * scale
                var ny = dy * scale
                var nz: Float = 1.0

                let invLen = 1.0 / sqrt(nx * nx + ny * ny + nz * nz)
                nx *= invLen
                ny *= invLen
                nz *= invLen

                let idx = rowOffset + x * 4
                bytes[idx]     = UInt8(clamp((nx * 0.5 + 0.5) * 255.0, 0, 255))
                bytes[idx + 1] = UInt8(clamp((ny * 0.5 + 0.5) * 255.0, 0, 255))
                bytes[idx + 2] = UInt8(clamp((nz * 0.5 + 0.5) * 255.0, 0, 255))
                bytes[idx + 3] = 255
            }
        }
        return bytes
    }

    /// Computes multi-scale cavity ambient occlusion by comparing pixel height against
    /// small and medium neighborhood averages.
    private static func computeAmbientOcclusion(
        height: [Float],
        size: Int,
        strength: Float,
        wrap: Bool
    ) -> [Float] {
        let smallRadius = max(2, size / 128)
        let largeRadius = max(6, size / 32)
        let blurSmall = separableBoxBlur(height, width: size, height: size, radius: smallRadius, wrapX: wrap, wrapY: wrap)
        let blurLarge = separableBoxBlur(height, width: size, height: size, radius: largeRadius, wrapX: wrap, wrapY: wrap)

        let count = size * size
        var ao = [Float](repeating: 1, count: count)
        let s = clamp(strength, 0, 1.5)

        for i in 0..<count {
            let localCrevice = max(0, blurSmall[i] - height[i])
            let broadCavity = max(0, blurLarge[i] - height[i])
            let occlusion = (localCrevice * 2.4 + broadCavity * 1.8) * s
            ao[i] = clamp(1.0 - occlusion, 0.08, 1.0)
        }
        return ao
    }

    /// Estimates surface roughness from local micro-slope variance and cavity occlusion,
    /// then derives a physically consistent specular reflectance map.
    private static func computeRoughnessAndSpecular(
        height: [Float],
        luma: [Float],
        ao: [Float],
        size: Int,
        roughnessBase: Float,
        roughnessContrast: Float,
        specularIntensity: Float,
        wrap: Bool
    ) -> (roughness: [Float], specular: [Float]) {
        let count = size * size

        // Measure local high-frequency surface roughness via micro-gradient magnitude.
        var gradientEnergy = [Float](repeating: 0, count: count)
        for y in 0..<size {
            let yNext = wrap ? (y + 1) % size : min(y + 1, size - 1)
            let row = y * size
            let rowNext = yNext * size
            for x in 0..<size {
                let xNext = wrap ? (x + 1) % size : min(x + 1, size - 1)
                let dhx = height[row + xNext] - height[row + x]
                let dhy = height[rowNext + x] - height[row + x]
                let dlx = luma[row + xNext] - luma[row + x]
                let dly = luma[rowNext + x] - luma[row + x]
                let mag = sqrt(dhx * dhx + dhy * dhy) * 0.65 + sqrt(dlx * dlx + dly * dly) * 0.35
                gradientEnergy[row + x] = mag
            }
        }

        let smoothEnergy = separableBoxBlur(
            gradientEnergy,
            width: size,
            height: size,
            radius: max(2, size / 128),
            wrapX: wrap,
            wrapY: wrap
        )
        let normEnergy = normalizeRobust(smoothEnergy, targetContrast: 1.0)

        var roughness = [Float](repeating: 0.5, count: count)
        var specular = [Float](repeating: 0.5, count: count)

        let baseR = clamp(roughnessBase, 0.05, 0.95)
        let contrastR = clamp(roughnessContrast, 0.0, 2.0)
        let specScale = clamp(specularIntensity, 0.0, 1.0)

        for i in 0..<count {
            // Rougher in high-frequency grainy areas and recessed crevices (low AO).
            let cavityRough = (1.0 - ao[i]) * 0.35
            let centered = (normEnergy[i] - 0.5) * contrastR * 0.55
            let rVal = clamp(baseR + centered + cavityRough, 0.04, 0.98)
            roughness[i] = rVal

            // Specular reflectance is inverse-correlated with roughness and attenuated in cavities.
            let gloss = 1.0 - rVal
            let lumaLift = 0.85 + 0.3 * luma[i]
            specular[i] = clamp(gloss * ao[i] * lumaLift * specScale * 1.45, 0.02, 1.0)
        }

        return (roughness, specular)
    }

    // MARK: - Image & Filter Utilities

    /// Crops the source CGImage to `cropRect` (normalized `[0, 1] × [0, 1]`, top-left origin)
    /// and draws into an RGBA8 buffer of `targetSize × targetSize`.
    private static func extractSquareRGB(
        from image: CGImage,
        cropRect: CGRect,
        targetSize: Int
    ) throws -> (r: [Float], g: [Float], b: [Float]) {
        let srcW = image.width
        let srcH = image.height
        let pxX = min(max(0, Int((cropRect.minX * CGFloat(srcW)).rounded())), max(0, srcW - 1))
        let pxY = min(max(0, Int((cropRect.minY * CGFloat(srcH)).rounded())), max(0, srcH - 1))
        let pxW = min(max(1, Int((cropRect.width * CGFloat(srcW)).rounded())), srcW - pxX)
        let pxH = min(max(1, Int((cropRect.height * CGFloat(srcH)).rounded())), srcH - pxY)
        let pixelCropRect = CGRect(x: pxX, y: pxY, width: pxW, height: pxH)

        let cropped = image.cropping(to: pixelCropRect) ?? image
        let bytesPerRow = targetSize * 4
        var rgba = [UInt8](repeating: 0, count: targetSize * bytesPerRow)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: &rgba,
                  width: targetSize,
                  height: targetSize,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            throw GenerationError.failedToExtractPixels
        }

        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: targetSize, height: targetSize))

        let count = targetSize * targetSize
        var r = [Float](repeating: 0, count: count)
        var g = [Float](repeating: 0, count: count)
        var b = [Float](repeating: 0, count: count)
        let inv255: Float = 1.0 / 255.0

        for i in 0..<count {
            let p = i * 4
            r[i] = Float(rgba[p]) * inv255
            g[i] = Float(rgba[p + 1]) * inv255
            b[i] = Float(rgba[p + 2]) * inv255
        }

        return (r, g, b)
    }

    /// Fast O(N) sliding-window separable box blur (2 passes approximate Gaussian cleanly)
    /// with independent horizontal and vertical wrap controls.
    private static func separableBoxBlur(
        _ input: [Float],
        width: Int,
        height: Int,
        radius: Int,
        wrapX: Bool,
        wrapY: Bool
    ) -> [Float] {
        guard radius > 0 else { return input }
        let rx = min(radius, width / 2 - 1)
        let ry = min(radius, height / 2 - 1)
        guard rx > 0 || ry > 0 else { return input }

        let pass1 = boxBlurSinglePass(input, width: width, height: height, radiusX: max(0, rx), radiusY: max(0, ry), wrapX: wrapX, wrapY: wrapY)
        return boxBlurSinglePass(pass1, width: width, height: height, radiusX: max(0, rx), radiusY: max(0, ry), wrapX: wrapX, wrapY: wrapY)
    }

    private static func boxBlurSinglePass(
        _ input: [Float],
        width: Int,
        height: Int,
        radiusX: Int,
        radiusY: Int,
        wrapX: Bool,
        wrapY: Bool
    ) -> [Float] {
        let count = width * height
        var temp: [Float]

        if radiusX > 0 {
            temp = [Float](repeating: 0, count: count)
            let invWindowX = 1.0 / Float(radiusX * 2 + 1)

            for y in 0..<height {
                let row = y * width
                var sum: Float = 0
                for dx in -radiusX...radiusX {
                    let sx = wrapX ? (dx + width) % width : min(max(dx, 0), width - 1)
                    sum += input[row + sx]
                }
                temp[row] = sum * invWindowX

                for x in 1..<width {
                    let addX = wrapX ? (x + radiusX) % width : min(x + radiusX, width - 1)
                    let remX = wrapX ? (x - radiusX - 1 + width) % width : max(x - radiusX - 1, 0)
                    sum += input[row + addX] - input[row + remX]
                    temp[row + x] = sum * invWindowX
                }
            }
        } else {
            temp = input
        }

        guard radiusY > 0 else { return temp }

        var output = [Float](repeating: 0, count: count)
        let invWindowY = 1.0 / Float(radiusY * 2 + 1)

        for x in 0..<width {
            var sum: Float = 0
            for dy in -radiusY...radiusY {
                let sy = wrapY ? (dy + height) % height : min(max(dy, 0), height - 1)
                sum += temp[sy * width + x]
            }
            output[x] = sum * invWindowY

            for y in 1..<height {
                let addY = wrapY ? (y + radiusY) % height : min(y + radiusY, height - 1)
                let remY = wrapY ? (y - radiusY - 1 + height) % height : max(y - radiusY - 1, 0)
                sum += temp[addY * width + x] - temp[remY * width + x]
                output[y * width + x] = sum * invWindowY
            }
        }

        return output
    }

    /// Robustly normalizes a scalar field to [0, 1] using mean ± 2.4*stdDev to ignore sensor outliers.
    private static func normalizeRobust(_ input: [Float], targetContrast: Float) -> [Float] {
        let count = input.count
        guard count > 0 else { return [] }

        var mean: Double = 0
        for v in input { mean += Double(v) }
        mean /= Double(count)

        var variance: Double = 0
        for v in input {
            let d = Double(v) - mean
            variance += d * d
        }
        let stdDev = sqrt(variance / Double(count))
        let denom = max(Float(stdDev * 4.8), 1e-5)
        let meanF = Float(mean)

        var output = [Float](repeating: 0.5, count: count)
        for i in 0..<count {
            let normalized = ((input[i] - meanF) / denom) * targetContrast + 0.5
            output[i] = clamp(normalized, 0, 1)
        }
        return output
    }

    private static func makeRGBImage(
        r: [Float],
        g: [Float],
        b: [Float],
        size: Int,
        useSRGB: Bool
    ) throws -> CGImage {
        let count = size * size
        var rgba = [UInt8](repeating: 255, count: count * 4)
        for i in 0..<count {
            let p = i * 4
            rgba[p]     = UInt8(clamp(r[i] * 255.0, 0, 255))
            rgba[p + 1] = UInt8(clamp(g[i] * 255.0, 0, 255))
            rgba[p + 2] = UInt8(clamp(b[i] * 255.0, 0, 255))
            rgba[p + 3] = 255
        }
        return try makeRGBImage(fromInterleavedRGBA: rgba, size: size, useSRGB: useSRGB, mapType: .diffuse)
    }

    private static func makeRGBImage(
        fromInterleavedRGBA rgba: [UInt8],
        size: Int,
        useSRGB: Bool,
        mapType: PBRMapType
    ) throws -> CGImage {
        let colorSpaceName = useSRGB ? CGColorSpace.sRGB : CGColorSpace.linearSRGB
        guard let colorSpace = CGColorSpace(name: colorSpaceName),
              let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(
                  width: size,
                  height: size,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: size * 4,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              )
        else {
            throw GenerationError.failedToCreateImage(mapType)
        }
        return image
    }

    private static func makeGrayscaleImage(
        from values: [Float],
        size: Int,
        mapType: PBRMapType
    ) throws -> CGImage {
        let count = size * size
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            bytes[i] = UInt8(clamp(values[i] * 255.0, 0, 255))
        }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.linearGray),
              let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(
                  width: size,
                  height: size,
                  bitsPerComponent: 8,
                  bitsPerPixel: 8,
                  bytesPerRow: size,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              )
        else {
            throw GenerationError.failedToCreateImage(mapType)
        }
        return image
    }

    @inline(__always)
    private static func clamp(_ value: Float, _ lo: Float, _ hi: Float) -> Float {
        min(max(value, lo), hi)
    }

    @inline(__always)
    private static func smoothstep(edge0: Float, edge1: Float, x: Float) -> Float {
        let denom = max(edge1 - edge0, 1e-5)
        let t = clamp((x - edge0) / denom, 0, 1)
        return t * t * (3.0 - 2.0 * t)
    }
}
