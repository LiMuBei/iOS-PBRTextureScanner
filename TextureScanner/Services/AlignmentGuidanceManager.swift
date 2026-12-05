import CoreGraphics
import Foundation
import Observation

#if os(iOS)
import CoreMotion
import UIKit
#endif

/// Surface orientation mode for camera parallel-alignment guidance.
enum SurfaceAlignmentMode: String, CaseIterable, Identifiable, Sendable {
    case auto = "Auto"
    case horizontal = "Floor / Table"
    case vertical = "Wall"
    case depthPlane = "Depth Sensor"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .auto: "sparkles.rectangle.stack"
        case .horizontal: "square.grid.2x2"
        case .vertical: "rectangle.portrait"
        case .depthPlane: "sensor.tag.radiowaves.forward"
        }
    }
}

/// Depth plane telemetry fed from the live depth camera stream.
nonisolated struct DepthPlaneReading: Sendable {
    /// Center surface distance in meters.
    let centerDistanceMeters: Float
    /// Estimated surface pitch tilt (radians) relative to the camera optical axis.
    let tiltXRadians: Float
    /// Estimated surface yaw/vertical tilt (radians) relative to the camera optical axis.
    let tiltYRadians: Float
    /// Surface flatness score in [0, 1].
    let flatnessScore: Float
}

/// Tracks phone orientation via CoreMotion and live depth-plane normals to guide
/// the user into holding the iPhone parallel to a flat surface before capture.
@MainActor
@Observable
final class AlignmentGuidanceManager {
    var selectedMode: SurfaceAlignmentMode = .auto
    private(set) var activeModeDescription: String = "Flat Surface"
    /// Normalized offset in [-1, 1] for rendering the alignment reticle bubble.
    private(set) var tiltOffset: CGPoint = .zero
    /// Total angular deviation from parallel in degrees.
    private(set) var angleErrorDegrees: Double = 0
    /// True when the phone is held within the parallel tolerance threshold.
    private(set) var isAligned: Bool = false
    /// Distance to center of the surface from the depth sensor, if available.
    private(set) var surfaceDistanceMeters: Float?
    /// Actionable guidance cue displayed to the user.
    private(set) var guidanceMessage: String = "Aim parallel to a flat surface"
    private(set) var isMotionAvailable: Bool = false

    /// Alignment threshold in degrees.
    private let alignedThresholdDegrees: Double = 3.5
    private var lastDepthReading: DepthPlaneReading?
    private var lastDepthTimestamp: Date = .distantPast
    private var wasAligned: Bool = false

    #if os(iOS)
    private let motionManager = CMMotionManager()
    private let hapticGenerator = UIImpactFeedbackGenerator(style: .light)
    #endif

    func start() {
        #if os(iOS)
        isMotionAvailable = motionManager.isDeviceMotionAvailable
        guard motionManager.isDeviceMotionAvailable else {
            guidanceMessage = "Hold camera parallel to the surface"
            return
        }
        hapticGenerator.prepare()
        motionManager.deviceMotionUpdateInterval = 1.0 / 30.0
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let motion else { return }
            Task { @MainActor [weak self] in
                self?.processGravity(
                    gx: motion.gravity.x,
                    gy: motion.gravity.y,
                    gz: motion.gravity.z
                )
            }
        }
        #else
        isMotionAvailable = false
        isAligned = true
        guidanceMessage = "Ready to capture or load sample"
        #endif
    }

    func stop() {
        #if os(iOS)
        if motionManager.isDeviceMotionActive {
            motionManager.stopDeviceMotionUpdates()
        }
        #endif
    }

    /// Feeds live depth-plane tilt and distance readings from `DepthCameraController`.
    func updateDepthPlane(_ reading: DepthPlaneReading) {
        lastDepthReading = reading
        lastDepthTimestamp = .now
        surfaceDistanceMeters = reading.centerDistanceMeters

        if selectedMode == .depthPlane || !isMotionAvailable {
            applyDepthPlaneGuidance(reading)
        }
    }

    // MARK: - Orientation Processing

    private func processGravity(gx: Double, gy: Double, gz: Double) {
        let hasFreshDepth = Date().timeIntervalSince(lastDepthTimestamp) < 0.75

        // If the user explicitly chose Depth Sensor alignment and we have fresh depth data, use it.
        if selectedMode == .depthPlane, hasFreshDepth, let reading = lastDepthReading {
            applyDepthPlaneGuidance(reading)
            return
        }

        // Determine whether the user is aiming at a horizontal or vertical surface.
        let resolvedMode: SurfaceAlignmentMode
        switch selectedMode {
        case .horizontal:
            resolvedMode = .horizontal
        case .vertical:
            resolvedMode = .vertical
        case .auto, .depthPlane:
            // When |gz| > 0.65, the phone faces down (floor/table) or up (ceiling).
            resolvedMode = abs(gz) > 0.65 ? .horizontal : .vertical
        }

        let errX: Double
        let errY: Double
        let angleDeg: Double

        if resolvedMode == .horizontal {
            activeModeDescription = gz < 0 ? "Table / Floor" : "Ceiling"
            // Parallel to horizontal plane means gx == 0 and gy == 0.
            errX = gx
            errY = -gy
            angleDeg = acos(min(max(abs(gz), 0), 1)) * 180.0 / .pi
        } else {
            activeModeDescription = "Vertical Wall"
            // Parallel to vertical wall in portrait means gz == 0 and gx == 0 (roll = 0).
            errX = gx
            errY = gz
            let tiltForwardRad = asin(min(max(abs(gz), 0), 1))
            let rollRad = atan2(abs(gx), max(abs(gy), 0.001))
            angleDeg = hypot(tiltForwardRad, rollRad) * 180.0 / .pi
        }

        updateState(
            rawOffsetX: errX / 0.45,
            rawOffsetY: errY / 0.45,
            angleDeg: angleDeg,
            mode: resolvedMode
        )
    }

    private func applyDepthPlaneGuidance(_ reading: DepthPlaneReading) {
        activeModeDescription = "Depth Plane"
        let angleRad = hypot(Double(reading.tiltXRadians), Double(reading.tiltYRadians))
        let angleDeg = angleRad * 180.0 / .pi
        let maxRad = 25.0 * .pi / 180.0
        updateState(
            rawOffsetX: Double(reading.tiltXRadians) / maxRad,
            rawOffsetY: Double(reading.tiltYRadians) / maxRad,
            angleDeg: angleDeg,
            mode: .depthPlane
        )
    }

    private func updateState(
        rawOffsetX: Double,
        rawOffsetY: Double,
        angleDeg: Double,
        mode: SurfaceAlignmentMode
    ) {
        // Exponential smoothing for responsive, jitter-free bubble movement.
        let alpha: Double = 0.25
        let clampedX = min(max(rawOffsetX, -1.0), 1.0)
        let clampedY = min(max(rawOffsetY, -1.0), 1.0)

        let smoothX = tiltOffset.x + (clampedX - tiltOffset.x) * alpha
        let smoothY = tiltOffset.y + (clampedY - tiltOffset.y) * alpha
        tiltOffset = CGPoint(x: smoothX, y: smoothY)

        angleErrorDegrees = angleErrorDegrees + (angleDeg - angleErrorDegrees) * alpha
        let nowAligned = angleErrorDegrees <= alignedThresholdDegrees

        #if os(iOS)
        if nowAligned && !wasAligned {
            hapticGenerator.impactOccurred(intensity: 0.7)
            hapticGenerator.prepare()
        }
        #endif
        wasAligned = nowAligned
        isAligned = nowAligned

        guidanceMessage = buildGuidanceMessage(
            isAligned: nowAligned,
            offsetX: clampedX,
            offsetY: clampedY,
            mode: mode
        )
    }

    private func buildGuidanceMessage(
        isAligned: Bool,
        offsetX: Double,
        offsetY: Double,
        mode: SurfaceAlignmentMode
    ) -> String {
        if let dist = surfaceDistanceMeters {
            if dist < 0.22 {
                return "Move slightly back (\(Int(dist * 100)) cm)"
            }
            if dist > 1.8 {
                return String(format: "Move closer for crisp relief (%.1f m)", dist)
            }
        }

        if isAligned {
            return "Parallel — Ready to Capture"
        }

        if abs(offsetX) > abs(offsetY) {
            if mode == .vertical {
                return offsetX > 0 ? "Rotate slightly left" : "Rotate slightly right"
            }
            return offsetX > 0 ? "Tilt slightly left" : "Tilt slightly right"
        } else {
            if mode == .vertical {
                return offsetY > 0 ? "Tilt top back" : "Tilt top forward"
            }
            return offsetY > 0 ? "Tilt top down" : "Tilt top up"
        }
    }
}
