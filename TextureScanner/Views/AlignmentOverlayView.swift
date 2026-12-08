import SwiftUI

/// Optional 2×2 mosaic overlay configuration showing translucent edge-ghosts, live optical
/// alignment target guidance, and target distance lock feedback inside the 1:1 reticle.
struct MosaicOverlayGuide {
    let slot: MosaicTileSlot
    let overlapFraction: CGFloat
    let leftGhost: CGImage?
    let topGhost: CGImage?
    let rightGhost: CGImage?
    let targetDistanceMeters: Float?
    let tracking: MosaicTrackingState?
}

/// Precision 1:1 texture framing reticle and parallel-surface spirit level HUD.
struct AlignmentOverlayView: View {
    let guidance: AlignmentGuidanceManager
    let showDepthOverlay: Bool
    let liveDepthOverlay: CGImage?
    var mosaicGuide: MosaicOverlayGuide? = nil
    var stageCoordinateSpaceName: String = "captureStage"
    var onReticleFrameChange: ((CGRect) -> Void)? = nil

    private var reticleBorderColor: Color {
        if let track = mosaicGuide?.tracking, track.isTracking {
            if track.isOvershot {
                return Color.orange.opacity(0.92)
            }
            if track.isPositionAligned && guidance.isAligned {
                return Color.green.opacity(0.95)
            }
            if track.isPositionAligned {
                return Color.cyan.opacity(0.92)
            }
            return Color.white.opacity(0.55)
        }
        return guidance.isAligned ? Color.green.opacity(0.9) : Color.white.opacity(0.55)
    }

    private var reticleBorderWidth: CGFloat {
        if let track = mosaicGuide?.tracking, track.isTracking {
            return (track.isPositionAligned || track.isOvershot) ? 2.75 : 1.5
        }
        return guidance.isAligned ? 2.5 : 1.25
    }

    var body: some View {
        GeometryReader { proxy in
            let squareSide = min(proxy.size.width * 0.84, proxy.size.height * 0.56)
            let accentColor: Color = guidance.isAligned ? .green : .yellow

            ZStack {
                // Dimmed vignette outside the 1:1 square capture zone.
                Color.black.opacity(0.45)
                    .mask(
                        Rectangle()
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .frame(width: squareSide, height: squareSide)
                                    .blendMode(.destinationOut)
                            )
                            .compositingGroup()
                    )
                    .allowsHitTesting(false)

                // Optional live colorized LiDAR/depth heatmap inside the square framing zone.
                if showDepthOverlay, let depthImage = liveDepthOverlay {
                    Image(decorative: depthImage, scale: 1.0)
                        .resizable()
                        .scaledToFill()
                        .frame(width: squareSide, height: squareSide)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .opacity(0.62)
                        .allowsHitTesting(false)
                }

                // 1:1 Square capture frame with optional onion-skin mosaic ghosts, live edge tracker,
                // grid & level reticle.
                ZStack {
                    // Translucent onion-skin edge ghosts & live sweeping previous-edge tracker.
                    if let guide = mosaicGuide {
                        mosaicGhostOverlay(guide: guide, squareSide: squareSide)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    // Subtle 3×3 grid lines to help align brick courses / wood planks horizontally.
                    Path { path in
                        let step = squareSide / 3.0
                        for i in 1...2 {
                            let offset = step * CGFloat(i)
                            path.move(to: CGPoint(x: offset, y: 0))
                            path.addLine(to: CGPoint(x: offset, y: squareSide))
                            path.move(to: CGPoint(x: 0, y: offset))
                            path.addLine(to: CGPoint(x: squareSide, y: offset))
                        }
                    }
                    .stroke(.white.opacity(0.18), lineWidth: 0.75)

                    // Live floating "chase-the-target" ring when optically tracking a 2×2 slide.
                    if let guide = mosaicGuide, let track = guide.tracking, track.isTracking {
                        mosaicLiveTargetOverlay(track: track, squareSide: squareSide)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(reticleBorderColor, lineWidth: reticleBorderWidth)
                        .animation(.easeInOut(duration: 0.18), value: reticleBorderWidth)

                    // Center parallel-surface bubble reticle.
                    levelReticle(accentColor: accentColor)
                }
                .frame(width: squareSide, height: squareSide)
                .onGeometryChange(for: CGRect.self) { geo in
                    geo.frame(in: .named(stageCoordinateSpaceName))
                } action: { newFrame in
                    onReticleFrameChange?(newFrame)
                }
                .allowsHitTesting(false)

                // Guidance status pill anchored just below the capture square.
                VStack(spacing: 8) {
                    Spacer()
                        .frame(height: (proxy.size.height + squareSide) / 2.0 + 16)

                    guidanceBanner(accentColor: accentColor)

                    Spacer()
                }
                .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func mosaicGhostOverlay(guide: MosaicOverlayGuide, squareSide: CGFloat) -> some View {
        let stripSpan = squareSide * guide.overlapFraction
        let track = guide.tracking
        let isAligned = track?.isPositionAligned == true
        let isOvershot = track?.isOvershot == true
        let guideColor: Color = isAligned ? .green : (isOvershot ? .orange : .cyan)
        let dashStyle = isAligned
            ? StrokeStyle(lineWidth: 2.2)
            : StrokeStyle(lineWidth: 1.5, dash: [6, 4])
        let ghostAlpha: Double = isAligned ? 0.42 : 0.30

        ZStack {
            // Left overlap strip (right edge of Tile 1, shown when framing Tile 2).
            if let leftGhost = guide.leftGhost {
                Image(decorative: leftGhost, scale: 1.0)
                    .resizable()
                    .frame(width: stripSpan, height: squareSide)
                    .opacity(ghostAlpha)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)

                Path { path in
                    path.move(to: CGPoint(x: stripSpan, y: 0))
                    path.addLine(to: CGPoint(x: stripSpan, y: squareSide))
                }
                .stroke(guideColor.opacity(0.9), style: dashStyle)
            }

            // Top overlap strip (bottom edge of Tile 2 or Tile 1, shown for Tiles 3 & 4).
            if let topGhost = guide.topGhost {
                Image(decorative: topGhost, scale: 1.0)
                    .resizable()
                    .frame(width: squareSide, height: stripSpan)
                    .opacity(guide.rightGhost != nil ? ghostAlpha * 0.88 : ghostAlpha)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                Path { path in
                    path.move(to: CGPoint(x: 0, y: stripSpan))
                    path.addLine(to: CGPoint(x: squareSide, y: stripSpan))
                }
                .stroke(guideColor.opacity(0.9), style: dashStyle)
            }

            // Right overlap strip (left edge of Tile 3, shown when framing Tile 4).
            if let rightGhost = guide.rightGhost {
                Image(decorative: rightGhost, scale: 1.0)
                    .resizable()
                    .frame(width: stripSpan, height: squareSide)
                    .opacity(ghostAlpha * 0.88)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)

                Path { path in
                    path.move(to: CGPoint(x: squareSide - stripSpan, y: 0))
                    path.addLine(to: CGPoint(x: squareSide - stripSpan, y: squareSide))
                }
                .stroke(guideColor.opacity(0.9), style: dashStyle)
            }

            // Live sweeping bar showing the real physical edge of the previous captured tile
            // gliding across the reticle until it meets the dashed target line.
            if let track, track.isTracking {
                livePreviousEdgeLine(slot: guide.slot, track: track, squareSide: squareSide, color: guideColor)
            }
        }
        .frame(width: squareSide, height: squareSide)
    }

    @ViewBuilder
    private func livePreviousEdgeLine(
        slot: MosaicTileSlot,
        track: MosaicTrackingState,
        squareSide: CGFloat,
        color: Color
    ) -> some View {
        switch slot {
        case .topRight:
            // Right edge of Tile 1 sweeps right-to-left: x = (1 - offsetX) * squareSide -> 0.38 * squareSide
            let rawX = (1.0 - CGFloat(track.offsetX)) * squareSide
            let clampedX = min(max(rawX, 2), squareSide - 2)
            Path { path in
                path.move(to: CGPoint(x: clampedX, y: 0))
                path.addLine(to: CGPoint(x: clampedX, y: squareSide))
            }
            .stroke(color, lineWidth: 2.5)
            .shadow(color: color.opacity(0.65), radius: 4)

        case .bottomRight:
            // Bottom edge of Tile 2 sweeps bottom-to-top: y = (1 - offsetY) * squareSide -> 0.38 * squareSide
            let rawY = (1.0 - CGFloat(track.offsetY)) * squareSide
            let clampedY = min(max(rawY, 2), squareSide - 2)
            Path { path in
                path.move(to: CGPoint(x: 0, y: clampedY))
                path.addLine(to: CGPoint(x: squareSide, y: clampedY))
            }
            .stroke(color, lineWidth: 2.5)
            .shadow(color: color.opacity(0.65), radius: 4)

        case .bottomLeft:
            // Left edge of Tile 3 sweeps left-to-right: x = (-offsetX) * squareSide -> 0.62 * squareSide
            let rawX = CGFloat(-track.offsetX) * squareSide
            let clampedX = min(max(rawX, 2), squareSide - 2)
            Path { path in
                path.move(to: CGPoint(x: clampedX, y: 0))
                path.addLine(to: CGPoint(x: clampedX, y: squareSide))
            }
            .stroke(color, lineWidth: 2.5)
            .shadow(color: color.opacity(0.65), radius: 4)

        case .topLeft:
            EmptyView()
        }
    }

    private func mosaicLiveTargetOverlay(track: MosaicTrackingState, squareSide: CGFloat) -> some View {
        let center = squareSide * 0.5
        let maxShift = squareSide * 0.36
        let dxPx = min(max(CGFloat(track.remainingX) * squareSide * 0.58, -maxShift), maxShift)
        let dyPx = min(max(CGFloat(track.remainingY) * squareSide * 0.58, -maxShift), maxShift)
        let distPx = hypot(dxPx, dyPx)
        let angleRad = atan2(dyPx, dxPx)

        let targetColor: Color = track.isPositionAligned
            ? .green
            : (track.isOvershot ? .orange : .cyan)

        return ZStack {
            // Dashed guide line connecting center reticle to the live target marker.
            if distPx > 14 {
                Path { path in
                    path.move(to: CGPoint(x: center, y: center))
                    path.addLine(to: CGPoint(x: center + dxPx, y: center + dyPx))
                }
                .stroke(
                    targetColor.opacity(0.75),
                    style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [5, 5])
                )
            }

            // Floating target badge: slide the camera toward this ring until it snaps into center!
            ZStack {
                Circle()
                    .fill(targetColor.opacity(track.isPositionAligned ? 0.28 : 0.20))
                    .overlay(
                        Circle()
                            .strokeBorder(targetColor, lineWidth: 2.2)
                    )
                    .frame(width: 40, height: 40)

                if track.isPositionAligned {
                    Image(systemName: "checkmark")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.green)
                } else {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(targetColor)
                        .rotationEffect(.radians(angleRad))
                }
            }
            .position(x: center + dxPx, y: center + dyPx)
            .shadow(color: .black.opacity(0.45), radius: 4)
            .animation(.interactiveSpring(response: 0.16, dampingFraction: 0.82), value: dxPx)
            .animation(.interactiveSpring(response: 0.16, dampingFraction: 0.82), value: dyPx)
        }
        .frame(width: squareSide, height: squareSide)
    }

    private func levelReticle(accentColor: Color) -> some View {
        let travelRadius: CGFloat = 46

        return ZStack {
            // Fixed center target ring.
            Circle()
                .strokeBorder(accentColor.opacity(0.85), lineWidth: 1.75)
                .frame(width: 34, height: 34)

            // Fixed crosshair ticks.
            Path { path in
                path.move(to: CGPoint(x: 24, y: 0))
                path.addLine(to: CGPoint(x: 24, y: 9))
                path.move(to: CGPoint(x: 24, y: 39))
                path.addLine(to: CGPoint(x: 24, y: 48))
                path.move(to: CGPoint(x: 0, y: 24))
                path.addLine(to: CGPoint(x: 9, y: 24))
                path.move(to: CGPoint(x: 39, y: 24))
                path.addLine(to: CGPoint(x: 48, y: 24))
            }
            .stroke(.white.opacity(0.65), lineWidth: 1.2)
            .frame(width: 48, height: 48)

            // Dynamic tilt bubble that centers when phone is parallel to surface.
            Circle()
                .fill(accentColor.opacity(guidance.isAligned ? 0.32 : 0.22))
                .overlay(
                    Circle()
                        .strokeBorder(accentColor, lineWidth: 2)
                )
                .overlay(
                    Circle()
                        .fill(accentColor)
                        .frame(width: 6, height: 6)
                )
                .frame(width: 24, height: 24)
                .offset(
                    x: guidance.tiltOffset.x * travelRadius,
                    y: guidance.tiltOffset.y * travelRadius
                )
                .animation(.interactiveSpring(response: 0.16, dampingFraction: 0.8), value: guidance.tiltOffset)
        }
    }

    private func guidanceBanner(accentColor: Color) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: guidance.isAligned ? "checkmark.circle.fill" : "level")
                    .foregroundStyle(accentColor)
                    .font(.subheadline.weight(.semibold))

                Text(guidance.guidanceMessage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular.tint(guidance.isAligned ? .green.opacity(0.25) : .clear), in: .capsule)

            // Secondary telemetry badges: mode, angle, depth distance.
            HStack(spacing: 12) {
                Label(guidance.activeModeDescription, systemImage: "viewfinder")

                Text(String(format: "%.1f°", guidance.angleErrorDegrees))
                    .monospacedDigit()
                    .foregroundStyle(accentColor)

                if let dist = guidance.surfaceDistanceMeters {
                    let distanceDeltaCm: Int? = mosaicGuide?.targetDistanceMeters.map {
                        Int(((dist - $0) * 100.0).rounded())
                    }
                    let isDistanceOff = distanceDeltaCm.map { abs($0) > 6 } ?? false

                    HStack(spacing: 4) {
                        Label(formatDistance(dist), systemImage: "ruler")
                            .monospacedDigit()
                        if let delta = distanceDeltaCm, abs(delta) > 6 {
                            Text(delta > 0 ? "Closer" : "Back")
                                .font(.caption2.weight(.bold))
                        }
                    }
                    .foregroundStyle(isDistanceOff ? .orange : (distanceDeltaCm != nil ? .green : .white.opacity(0.88)))
                }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.white.opacity(0.88))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(.black.opacity(0.45), in: Capsule())
        }
    }

    private func formatDistance(_ meters: Float) -> String {
        if meters < 1.0 {
            return "\(Int(round(meters * 100))) cm"
        }
        return String(format: "%.2f m", meters)
    }
}
