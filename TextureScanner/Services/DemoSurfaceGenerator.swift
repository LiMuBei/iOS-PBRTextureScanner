import CoreGraphics
import Foundation

/// Procedural surface captures with realistic simulated LiDAR depth maps.
/// Enables full PBR pipeline testing on iOS Simulator or devices without a camera.
nonisolated enum DemoSurfaceSample: String, CaseIterable, Identifiable, Sendable {
    case terracottaBrick = "Terracotta Brick"
    case cobblestone = "Cobblestone"
    case oakWoodPlanks = "Oak Planks"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .terracottaBrick: "Masonry wall with mortar depth"
        case .cobblestone: "Rounded pavers & crevices"
        case .oakWoodPlanks: "Grained timber with plank seams"
        }
    }

    var systemImage: String {
        switch self {
        case .terracottaBrick: "square.grid.3x3.topleft.filled"
        case .cobblestone: "circle.hexagongrid.fill"
        case .oakWoodPlanks: "line.3.horizontal"
        }
    }

    /// Generates a photorealistic synthetic color image paired with a metric depth buffer (in meters).
    func generateCapture() async -> CapturedSurfaceData {
        await Task.detached(priority: .userInitiated) {
            self.renderTile(
                originU: 0,
                originV: 0,
                span: 1.0,
                size: 512,
                depthSize: 192,
                exposureScale: 1.0,
                tiltX: 0.025,
                tiltY: 0.015,
                suggestedName: self.rawValue.replacingOccurrences(of: " ", with: "_")
            )
        }.value
    }

    /// Generates 4 overlapping synthetic tiles ordered `[topLeft, topRight, bottomRight, bottomLeft]`
    /// with realistic handheld framing jitter, subtle per-shot exposure drift, and varying camera tilt
    /// so the 2×2 stitcher can be verified end-to-end on macOS and the iOS Simulator.
    func generateMosaicCapture() async -> [CapturedSurfaceData] {
        await Task.detached(priority: .userInitiated) {
            let baseName = self.rawValue.replacingOccurrences(of: " ", with: "_")
            // Nominal step 0.62 (~38% overlap) plus realistic handheld X/Y jitter (~10–20 px at 768 px).
            let specs: [(u: Float, v: Float, exp: Float, tx: Float, ty: Float)] = [
                (0.000, 0.000, 1.000,  0.020,  0.012), // Top-Left
                (0.642, 0.024, 0.955, -0.014,  0.018), // Top-Right
                (0.608, 0.635, 1.045,  0.016, -0.015), // Bottom-Right
                (0.022, 0.612, 0.975, -0.018, -0.012)  // Bottom-Left
            ]

            return specs.enumerated().map { idx, spec in
                self.renderTile(
                    originU: spec.u,
                    originV: spec.v,
                    span: 1.0,
                    size: 768,
                    depthSize: 192,
                    exposureScale: spec.exp,
                    tiltX: spec.tx,
                    tiltY: spec.ty,
                    suggestedName: idx == 0 ? baseName : "\(baseName)_tile\(idx + 1)"
                )
            }
        }.value
    }

    private func renderTile(
        originU: Float,
        originV: Float,
        span: Float,
        size: Int,
        depthSize: Int,
        exposureScale: Float,
        tiltX: Float,
        tiltY: Float,
        suggestedName: String
    ) -> CapturedSurfaceData {
        var rgba = [UInt8](repeating: 255, count: size * size * 4)
        var depthValues = [Float](repeating: 0.65, count: depthSize * depthSize)
        let baseDistance: Float = 0.65

        for y in 0..<size {
            let fy = Float(y) / Float(size)
            let v = originV + fy * span
            let row = y * size * 4
            for x in 0..<size {
                let fx = Float(x) / Float(size)
                let u = originU + fx * span
                let (color, _) = evaluate(u: u, v: v)
                let idx = row + x * 4
                rgba[idx]     = UInt8(min(max(color.0 * exposureScale * 255, 0), 255))
                rgba[idx + 1] = UInt8(min(max(color.1 * exposureScale * 255, 0), 255))
                rgba[idx + 2] = UInt8(min(max(color.2 * exposureScale * 255, 0), 255))
                rgba[idx + 3] = 255
            }
        }

        var minD: Float = .greatestFiniteMagnitude
        var maxD: Float = -.greatestFiniteMagnitude
        for y in 0..<depthSize {
            let fy = Float(y) / Float(depthSize)
            let v = originV + fy * span
            for x in 0..<depthSize {
                let fx = Float(x) / Float(depthSize)
                let u = originU + fx * span
                let (_, height) = evaluate(u: u, v: v)
                let tilt = (fx - 0.5) * tiltX + (fy - 0.5) * tiltY
                let reliefMeters = height * 0.018
                let d = baseDistance + tilt - reliefMeters
                depthValues[y * depthSize + x] = d
                minD = min(minD, d)
                maxD = max(maxD, d)
            }
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let provider = CGDataProvider(data: Data(rgba) as CFData)
        let createdImage = provider.flatMap {
            CGImage(
                width: size,
                height: size,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: size * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: $0,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        }

        let image: CGImage
        if let createdImage {
            image = createdImage
        } else {
            let fallbackCtx = CGContext(
                data: nil,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
            guard let fallback = fallbackCtx?.makeImage() else {
                preconditionFailure("Unable to allocate CoreGraphics image.")
            }
            image = fallback
        }

        let depthField = DepthField(
            width: depthSize,
            height: depthSize,
            values: depthValues,
            minValidDepth: minD,
            maxValidDepth: maxD
        )

        return CapturedSurfaceData(
            colorImage: image,
            depthField: depthField,
            depthSourceLabel: "Simulated LiDAR Depth",
            suggestedName: suggestedName
        )
    }

    private func evaluate(u: Float, v: Float) -> ((Float, Float, Float), Float) {
        switch self {
        case .terracottaBrick:
            return evaluateBrick(u: u, v: v)
        case .cobblestone:
            return evaluateCobblestone(u: u, v: v)
        case .oakWoodPlanks:
            return evaluateOakPlanks(u: u, v: v)
        }
    }

    private func evaluateBrick(u: Float, v: Float) -> ((Float, Float, Float), Float) {
        let rows: Float = 8.0
        let cols: Float = 4.0
        let rowIdx = floor(v * rows)
        let rowOffset: Float = Int(rowIdx) % 2 == 0 ? 0.0 : 0.5
        let localU = fract(u * cols + rowOffset)
        let localV = fract(v * rows)
        let cellId = rowIdx * 17.0 + floor(u * cols + rowOffset)

        let mortarU: Float = 0.055
        let mortarV: Float = 0.10

        let edgeU = min(localU, 1.0 - localU)
        let edgeV = min(localV, 1.0 - localV)
        let bevelU = smoothstep(mortarU * 0.5, mortarU * 1.4, edgeU)
        let bevelV = smoothstep(mortarV * 0.5, mortarV * 1.4, edgeV)
        let brickMask = bevelU * bevelV

        let grain = fbm(u * 26, v * 26)
        let fineGrain = valueNoise(u * 90, v * 90)
        let brickTone = hash2(cellId, 3.1)

        // Subtle vignette illumination gradient (exercises delighting).
        let lightGrad = 0.90 + 0.16 * (1.0 - u * 0.6 - v * 0.4)

        let brickR = (0.58 + 0.14 * brickTone + 0.08 * grain) * lightGrad
        let brickG = (0.24 + 0.07 * brickTone + 0.05 * grain) * lightGrad
        let brickB = (0.17 + 0.05 * brickTone + 0.04 * grain) * lightGrad

        let mortarVal = (0.64 + 0.10 * fineGrain) * lightGrad
        let r = mix(mortarVal * 0.96, brickR, brickMask)
        let g = mix(mortarVal * 0.93, brickG, brickMask)
        let b = mix(mortarVal * 0.87, brickB, brickMask)

        let height = brickMask * (0.78 + 0.14 * grain + 0.08 * fineGrain) + (1.0 - brickMask) * (0.12 + 0.08 * fineGrain)
        return ((r, g, b), height)
    }

    private func evaluateCobblestone(u: Float, v: Float) -> ((Float, Float, Float), Float) {
        let cells: Float = 6.0
        let gx = u * cells
        let gy = v * cells
        let ix = floor(gx)
        let iy = floor(gy)

        var minDist1: Float = 10.0
        var minDist2: Float = 10.0
        var bestId: Float = 0.0

        for oy in -1...1 {
            for ox in -1...1 {
                let nx = ix + Float(ox)
                let ny = iy + Float(oy)
                let px = nx + 0.18 + 0.64 * hash2(nx, ny)
                let py = ny + 0.18 + 0.64 * hash2(nx + 41.3, ny + 19.7)
                let dx = gx - px
                let dy = gy - py
                let dist = sqrt(dx * dx + dy * dy)
                if dist < minDist1 {
                    minDist2 = minDist1
                    minDist1 = dist
                    bestId = hash2(nx * 7.3, ny * 13.1)
                } else if dist < minDist2 {
                    minDist2 = dist
                }
            }
        }

        let border = minDist2 - minDist1
        let stoneMask = smoothstep(0.05, 0.16, border)
        let dome = max(0, 1.0 - minDist1 * 1.15)
        let micro = fbm(u * 28, v * 28)

        let stoneBase = 0.36 + 0.24 * bestId + 0.12 * micro
        let warm = 0.04 * (bestId - 0.5)
        let dirt = 0.20 + 0.08 * micro

        let r = mix(dirt * 1.05, stoneBase + warm, stoneMask)
        let g = mix(dirt * 0.98, stoneBase, stoneMask)
        let b = mix(dirt * 0.88, stoneBase - warm * 0.8, stoneMask)

        let height = stoneMask * (0.45 + 0.45 * sqrt(dome) + 0.10 * micro) + (1.0 - stoneMask) * (0.08 + 0.05 * micro)
        return ((r, g, b), height)
    }

    private func evaluateOakPlanks(u: Float, v: Float) -> ((Float, Float, Float), Float) {
        let planks: Float = 5.0
        let plankIdx = floor(v * planks)
        let localV = fract(v * planks)
        let seam = smoothstep(0.012, 0.045, min(localV, 1.0 - localV))

        let plankSeed = hash2(plankIdx, 9.2)
        let warp = fbm(u * 4.0 + plankSeed * 7.0, v * 16.0) * 0.6
        let ringVal = sin((localV * 14.0 + warp * 5.0 + u * 2.5) * .pi) * 0.5 + 0.5
        let fibers = valueNoise(u * 12.0, v * 140.0)
        let grain = ringVal * 0.65 + fibers * 0.35

        let tone = 0.82 + 0.26 * plankSeed
        let woodR = (0.46 + 0.18 * grain) * tone
        let woodG = (0.31 + 0.14 * grain) * tone
        let woodB = (0.17 + 0.08 * grain) * tone

        let r = mix(0.11, woodR, seam)
        let g = mix(0.08, woodG, seam)
        let b = mix(0.05, woodB, seam)

        let height = seam * (0.72 + 0.18 * grain + 0.10 * fibers) + (1.0 - seam) * 0.10
        return ((r, g, b), height)
    }

    // MARK: - Deterministic Procedural Noise Helpers

    private func fract(_ x: Float) -> Float {
        x - floor(x)
    }

    private func mix(_ a: Float, _ b: Float, _ t: Float) -> Float {
        a + (b - a) * t
    }

    private func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = min(max((x - edge0) / max(edge1 - edge0, 1e-5), 0), 1)
        return t * t * (3.0 - 2.0 * t)
    }

    private func hash2(_ x: Float, _ y: Float) -> Float {
        let s = sin(x * 127.1 + y * 311.7) * 43758.5453
        return fract(s)
    }

    private func valueNoise(_ x: Float, _ y: Float) -> Float {
        let ix = floor(x)
        let iy = floor(y)
        let fx = x - ix
        let fy = y - iy
        let ux = fx * fx * (3.0 - 2.0 * fx)
        let uy = fy * fy * (3.0 - 2.0 * fy)

        let a = hash2(ix, iy)
        let b = hash2(ix + 1, iy)
        let c = hash2(ix, iy + 1)
        let d = hash2(ix + 1, iy + 1)

        return mix(mix(a, b, ux), mix(c, d, ux), uy)
    }

    private func fbm(_ x: Float, _ y: Float) -> Float {
        var value: Float = 0
        var amplitude: Float = 0.5
        var freq: Float = 1.0
        for _ in 0..<4 {
            value += amplitude * valueNoise(x * freq, y * freq)
            freq *= 2.05
            amplitude *= 0.5
        }
        return value
    }
}
