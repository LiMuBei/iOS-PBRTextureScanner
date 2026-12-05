import SwiftUI

/// Precision 1:1 texture framing reticle and parallel-surface spirit level HUD.
struct AlignmentOverlayView: View {
    let guidance: AlignmentGuidanceManager
    let showDepthOverlay: Bool
    let liveDepthOverlay: CGImage?
    var stageCoordinateSpaceName: String = "captureStage"
    var onReticleFrameChange: ((CGRect) -> Void)? = nil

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

                // 1:1 Square capture frame with subtle grid & corner brackets.
                ZStack {
                    // Subtle 2x2 grid lines to help align brick courses / wood planks horizontally.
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

                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            guidance.isAligned ? Color.green.opacity(0.9) : Color.white.opacity(0.55),
                            lineWidth: guidance.isAligned ? 2.5 : 1.25
                        )
                        .animation(.easeInOut(duration: 0.2), value: guidance.isAligned)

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
                    Label(formatDistance(dist), systemImage: "ruler")
                        .monospacedDigit()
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
