import PhotosUI
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Primary camera & depth-sensor capture experience with real-time parallel-surface
/// alignment guidance, guided 2×2 multi-shot mosaic stitching, live depth heatmap preview,
/// Photos import, and demo surfaces.
struct CaptureView: View {
    let store: LocalTextureStore

    @Environment(\.openURL) private var openURL
    @State private var camera = DepthCameraController()
    @State private var guidance = AlignmentGuidanceManager()
    @State private var activeCapture: CapturedSurfaceData?
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var captureError: String?
    @State private var isLoadingSample: Bool = false
    @State private var previewFrameInStage: CGRect = .zero
    @State private var reticleFrameInStage: CGRect = .zero

    // 2×2 Mosaic capture state
    @State private var captureMode: CaptureMode = .single
    @State private var mosaicTiles: [CapturedSurfaceData] = []
    @State private var mosaicSquares: [CGImage?] = [nil, nil, nil, nil]
    @State private var mosaicPairHints: [MosaicPairHint?] = [nil, nil, nil]
    @State private var mosaicGhostLeft: CGImage?
    @State private var mosaicGhostTop: CGImage?
    @State private var mosaicGhostRight: CGImage?
    @State private var mosaicTargetDistance: Float?
    @State private var mosaicTracking: MosaicTrackingState?
    @State private var wasPositionAligned: Bool = false
    @State private var isStitchingMosaic: Bool = false

    private let stageCoordinateSpaceName = "captureStage"

    private var currentMosaicSlot: MosaicTileSlot {
        MosaicTileSlot(rawValue: min(mosaicTiles.count, 3)) ?? .topLeft
    }

    private var activeMosaicGuide: MosaicOverlayGuide? {
        guard captureMode == .mosaic2x2, mosaicTiles.count < 4 else { return nil }
        return MosaicOverlayGuide(
            slot: currentMosaicSlot,
            overlapFraction: MosaicStitcher.targetOverlapFraction,
            leftGhost: mosaicGhostLeft,
            topGhost: mosaicGhostTop,
            rightGhost: mosaicGhostRight,
            targetDistanceMeters: mosaicTargetDistance,
            tracking: mosaicTracking
        )
    }

    private var isShutterReady: Bool {
        guard camera.status == .running else { return false }
        if captureMode == .mosaic2x2, let track = mosaicTracking, track.isTracking {
            return guidance.isAligned && track.isPositionAligned
        }
        return guidance.isAligned
    }

    private var reticleRectInPreview: CGRect {
        guard previewFrameInStage.width > 0, reticleFrameInStage.width > 0 else {
            return .zero
        }
        return CGRect(
            x: reticleFrameInStage.minX - previewFrameInStage.minX,
            y: reticleFrameInStage.minY - previewFrameInStage.minY,
            width: reticleFrameInStage.width,
            height: reticleFrameInStage.height
        )
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Live camera preview or Simulator / fallback stage.
            cameraStage

            // 1:1 square reticle, optional 2×2 onion-skin ghosts & parallel-surface level HUD.
            if camera.status == .running {
                AlignmentOverlayView(
                    guidance: guidance,
                    showDepthOverlay: camera.showLiveDepthOverlay,
                    liveDepthOverlay: camera.liveDepthOverlay,
                    mosaicGuide: activeMosaicGuide,
                    stageCoordinateSpaceName: stageCoordinateSpaceName,
                    onReticleFrameChange: { reticleFrameInStage = $0 }
                )
            }

            // Floating Liquid Glass controls.
            VStack(spacing: 10) {
                topBar

                if captureMode == .mosaic2x2 && camera.status == .running {
                    mosaicStatusBar
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                Spacer()

                if let error = captureError {
                    Text(error)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.red.opacity(0.85), in: Capsule())
                        .padding(.bottom, 4)
                }

                bottomDock
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            // Full-screen progress overlay while registering & blending 2×2 tiles.
            if isStitchingMosaic {
                stitchingOverlay
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: captureMode)
        .animation(.easeInOut(duration: 0.2), value: isStitchingMosaic)
        .coordinateSpace(name: stageCoordinateSpaceName)
        .task {
            camera.onDepthPlaneUpdate = { reading in
                guidance.updateDepthPlane(reading)
            }
            camera.onMosaicTrackingUpdate = { state in
                guard captureMode == .mosaic2x2, !mosaicTiles.isEmpty, mosaicTiles.count < 4 else { return }
                let nowAligned = state.isPositionAligned
                if nowAligned && !wasPositionAligned {
                    triggerPositionSnapHaptic()
                }
                wasPositionAligned = nowAligned
                mosaicTracking = state
            }
            guidance.start()
            await camera.startSession()
        }
        .onDisappear {
            camera.stopMosaicTracking()
            camera.setCaptureSettingsLocked(false)
            guidance.stop()
            camera.stopSession()
        }
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            Task {
                await importPhoto(from: newItem)
            }
        }
        #if os(iOS)
        .fullScreenCover(item: $activeCapture) { capture in
            MaterialStudioView(capture: capture, store: store) {
                activeCapture = nil
            }
        }
        #else
        .sheet(item: $activeCapture) { capture in
            MaterialStudioView(capture: capture, store: store) {
                activeCapture = nil
            }
            .frame(minWidth: 520, minHeight: 740)
        }
        #endif
    }

    // MARK: - Camera Stage

    @ViewBuilder
    private var cameraStage: some View {
        switch camera.status {
        case .running:
            #if os(iOS)
            CameraPreviewView(
                session: camera.session,
                reticleRectInView: reticleRectInPreview,
                onTapToFocus: { normalizedPoint in
                    camera.focus(at: normalizedPoint)
                },
                onSensorCropRectChange: { sensorRect in
                    camera.updateLiveSensorCropRect(sensorRect)
                },
                onSensorCropRectProviderReady: { provider in
                    camera.sensorCropRectProvider = provider
                }
            )
            .onGeometryChange(for: CGRect.self) { geo in
                geo.frame(in: .named(stageCoordinateSpaceName))
            } action: { newFrame in
                previewFrameInStage = newFrame
            }
            .ignoresSafeArea()
            #else
            fallbackStage(message: "Camera capture is available on iPhone.")
            #endif

        case .idle, .requestingPermission:
            VStack(spacing: 14) {
                ProgressView()
                    .tint(.white)
                Text("Initializing Camera & Depth Sensor…")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
            }

        case .permissionDenied:
            fallbackStage(
                message: "Camera access is required to scan surfaces with your iPhone camera and depth sensor. Enable access in Settings, or import a photo below.",
                showOpenSettings: true
            )

        case .unavailable(let reason), .error(let reason):
            fallbackStage(message: reason)
        }
    }

    private func fallbackStage(message: String, showOpenSettings: Bool = false) -> some View {
        VStack(spacing: 22) {
            Image(systemName: "camera.metering.matrix")
                .font(.system(size: 54))
                .foregroundStyle(.cyan.gradient)

            VStack(spacing: 8) {
                Text("PBR Surface Scanner")
                    .font(.title2.bold())
                    .foregroundStyle(.white)

                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            }

            #if os(iOS)
            if showOpenSettings, let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                Button {
                    openURL(settingsURL)
                } label: {
                    Label("Open Settings", systemImage: "gear")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.glassProminent)
            }
            #endif

            // Quick-launch realistic demo surfaces with simulated LiDAR depth maps.
            VStack(spacing: 10) {
                Text(captureMode == .mosaic2x2 ? "Try a 2×2 Stitched LiDAR Surface" : "Try a Simulated LiDAR Surface")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.6))
                    .textCase(.uppercase)

                HStack(spacing: 10) {
                    ForEach(DemoSurfaceSample.allCases) { sample in
                        Button {
                            Task { await loadDemoSample(sample) }
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: sample.systemImage)
                                    .font(.title3)
                                Text(sample.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .padding(.horizontal, 8)
                        }
                        .buttonStyle(.glass)
                        .disabled(isLoadingSample || isStitchingMosaic)
                    }
                }
                .frame(maxWidth: 380)
            }
        }
        .padding(24)
    }

    // MARK: - Floating HUD Controls

    private var topBar: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                // Depth sensor status indicator.
                Label(camera.depthSensorLabel, systemImage: camera.hasDepthSensor ? "sensor.tag.radiowaves.forward.fill" : "camera.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .glassEffect(.regular.tint(camera.hasDepthSensor ? .cyan.opacity(0.28) : .clear), in: .capsule)

                Spacer()

                // Alignment mode picker (Auto / Floor / Wall / Depth Sensor).
                Menu {
                    Picker("Alignment Mode", selection: $guidance.selectedMode) {
                        ForEach(SurfaceAlignmentMode.allCases) { mode in
                            Label(mode.rawValue, systemImage: mode.systemImage).tag(mode)
                        }
                    }
                } label: {
                    Image(systemName: guidance.selectedMode.systemImage)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 38)
                }
                .glassEffect(.regular, in: .circle)
                .accessibilityLabel("Surface Alignment Mode")

                // Live depth heatmap overlay toggle (shown when hardware depth is streaming).
                if camera.hasDepthSensor {
                    Button {
                        camera.setShowDepthOverlay(!camera.showLiveDepthOverlay)
                    } label: {
                        Image(systemName: camera.showLiveDepthOverlay ? "square.stack.3d.up.fill" : "square.stack.3d.up")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(camera.showLiveDepthOverlay ? .cyan : .white)
                            .frame(width: 38, height: 38)
                    }
                    .glassEffect(
                        camera.showLiveDepthOverlay ? .regular.tint(.cyan.opacity(0.35)) : .regular,
                        in: .circle
                    )
                    .accessibilityLabel("Toggle Depth Map Overlay")
                }

                // Torch toggle for even surface lighting.
                if camera.status == .running {
                    Button {
                        camera.toggleTorch()
                    } label: {
                        Image(systemName: camera.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(camera.isTorchOn ? .yellow : .white)
                            .frame(width: 38, height: 38)
                    }
                    .glassEffect(
                        camera.isTorchOn ? .regular.tint(.yellow.opacity(0.35)) : .regular,
                        in: .circle
                    )
                    .accessibilityLabel("Toggle Flashlight")
                }
            }
        }
    }

    private var mosaicStatusBar: some View {
        HStack(spacing: 12) {
            // Compact 2×2 visual progress grid (clockwise snake order: TL -> TR -> BR -> BL).
            VStack(spacing: 3) {
                HStack(spacing: 3) {
                    mosaicGridCell(for: .topLeft)
                    mosaicGridCell(for: .topRight)
                }
                HStack(spacing: 3) {
                    mosaicGridCell(for: .bottomLeft)
                    mosaicGridCell(for: .bottomRight)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(currentMosaicSlot.stepTitle)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)

                    if let track = mosaicTracking, track.isTracking {
                        let badgeColor: Color = track.isPositionAligned
                            ? .green
                            : (track.isOvershot ? .orange : .cyan)
                        let pct = Int(min(max(track.progress, 0), 1.5) * 100)
                        Text(track.isPositionAligned ? "Aligned" : "\(pct)%")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(badgeColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(badgeColor.opacity(0.20), in: Capsule())
                    } else if camera.isCaptureLocked {
                        Label("AE/AF Lock", systemImage: "lock.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.cyan)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.cyan.opacity(0.18), in: Capsule())
                    }
                }

                Text(mosaicTracking?.instruction ?? currentMosaicSlot.shortInstruction)
                    .font(.caption2.weight(mosaicTracking?.isPositionAligned == true ? .semibold : .regular))
                    .foregroundStyle(
                        mosaicTracking?.isPositionAligned == true
                            ? Color.green
                            : (mosaicTracking?.isOvershot == true ? Color.orange : Color.white.opacity(0.84))
                    )
                    .lineLimit(1)

                // Live slide progress bar for Shots 2–4 so the user sees exact distance left to move.
                if let track = mosaicTracking, track.isTracking {
                    let barColor: Color = track.isPositionAligned
                        ? .green
                        : (track.isOvershot ? .orange : .cyan)
                    GeometryReader { barGeo in
                        let fillFraction = CGFloat(min(max(track.progress, 0), 1.0))
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(.white.opacity(0.16))
                            Capsule()
                                .fill(barColor)
                                .frame(width: max(4, barGeo.size.width * fillFraction))
                        }
                    }
                    .frame(height: 4)
                    .padding(.top, 1)
                }
            }

            Spacer(minLength: 4)

            if !mosaicTiles.isEmpty {
                HStack(spacing: 6) {
                    Button {
                        undoLastMosaicTile()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(.white.opacity(0.16), in: Circle())
                    }
                    .accessibilityLabel("Undo Last Tile")

                    Button {
                        resetMosaic()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 30, height: 30)
                            .background(.white.opacity(0.16), in: Circle())
                    }
                    .accessibilityLabel("Reset 2×2 Mosaic")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassEffect(.regular.tint(.cyan.opacity(0.16)), in: .rect(cornerRadius: 16))
    }

    private func mosaicGridCell(for slot: MosaicTileSlot) -> some View {
        let index = slot.rawValue
        let isCaptured = index < mosaicTiles.count
        let isCurrent = index == mosaicTiles.count && mosaicTiles.count < 4

        return ZStack {
            if isCaptured, let thumb = mosaicSquares[index] {
                Image(decorative: thumb, scale: 1.0)
                    .resizable()
                    .scaledToFill()
            } else {
                Color.white.opacity(isCurrent ? 0.25 : 0.10)
            }
        }
        .frame(width: 17, height: 17)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(
                    isCaptured ? Color.green : (isCurrent ? Color.cyan : Color.white.opacity(0.28)),
                    lineWidth: isCaptured || isCurrent ? 1.5 : 0.75
                )
        )
    }

    private var captureModePicker: some View {
        HStack(spacing: 4) {
            ForEach(CaptureMode.allCases) { mode in
                let isSelected = captureMode == mode
                Button {
                    guard captureMode != mode else { return }
                    captureMode = mode
                    resetMosaic()
                } label: {
                    Label(mode.rawValue, systemImage: mode.systemImage)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isSelected ? .black : .white.opacity(0.85))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            isSelected ? Color.white : Color.clear,
                            in: Capsule()
                        )
                }
                .disabled(camera.isCapturing || isStitchingMosaic || isLoadingSample)
            }
        }
        .padding(3)
        .glassEffect(.regular, in: .capsule)
    }

    private var stitchingOverlay: some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()

            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                    .tint(.cyan)

                VStack(spacing: 4) {
                    Text("Stitching 2×2 Surface…")
                        .font(.headline)
                        .foregroundStyle(.white)

                    Text("Aligning tiles, matching exposure & blending depth")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.78))
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 26)
            .padding(.vertical, 22)
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
        }
    }

    private var bottomDock: some View {
        VStack(spacing: 12) {
            captureModePicker

            HStack(alignment: .center, spacing: 24) {
                // Import photo (automatically reads embedded Portrait/LiDAR depth if available).
                PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                    VStack(spacing: 4) {
                        Image(systemName: "photo.on.rectangle")
                            .font(.title3)
                        Text("Import")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 64, height: 56)
                    .glassEffect(.regular, in: .rect(cornerRadius: 16))
                }
                .disabled(isStitchingMosaic || isLoadingSample)

                // Primary Shutter Button with parallel-alignment halo & 2×2 shot counter.
                Button {
                    Task { await triggerCapture() }
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(
                                isShutterReady ? Color.green : Color.white,
                                lineWidth: 4
                            )
                            .frame(width: 78, height: 78)
                            .animation(.easeInOut(duration: 0.2), value: isShutterReady)

                        if camera.isCapturing || isLoadingSample {
                            ProgressView()
                                .tint(.white)
                        } else {
                            Circle()
                                .fill(camera.status == .running ? Color.white : Color.white.opacity(0.35))
                                .frame(width: 64, height: 64)
                                .overlay {
                                    if captureMode == .mosaic2x2 {
                                        Text("\(min(mosaicTiles.count + 1, 4))/4")
                                            .font(.subheadline.weight(.bold).monospacedDigit())
                                            .foregroundStyle(.black.opacity(camera.status == .running ? 0.85 : 0.45))
                                    }
                                }
                        }
                    }
                }
                .disabled(camera.status != .running || camera.isCapturing || isStitchingMosaic)
                .accessibilityLabel(
                    captureMode == .mosaic2x2
                        ? "Capture Mosaic Tile \(min(mosaicTiles.count + 1, 4)) of 4"
                        : "Capture Surface Texture"
                )

                // Demo Samples quick menu.
                Menu {
                    ForEach(DemoSurfaceSample.allCases) { sample in
                        Button {
                            Task { await loadDemoSample(sample) }
                        } label: {
                            Label(
                                captureMode == .mosaic2x2 ? "\(sample.rawValue) (2×2)" : sample.rawValue,
                                systemImage: sample.systemImage
                            )
                        }
                    }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "cube.fill")
                            .font(.title3)
                        Text("Samples")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(.white)
                    .frame(width: 64, height: 56)
                    .glassEffect(.regular, in: .rect(cornerRadius: 16))
                }
                .disabled(isStitchingMosaic || isLoadingSample)
            }
        }
        .padding(.bottom, 8)
    }

    // MARK: - Actions

    private func triggerCapture() async {
        captureError = nil
        do {
            let captured = try await camera.capturePhotoWithDepth()

            if captureMode == .single {
                activeCapture = captured
                return
            }

            // Guided 2×2 Mosaic capture flow.
            let slotIndex = mosaicTiles.count
            guard slotIndex < 4 else { return }

            // Snapshot live-tracked slide offset before advancing to the next tile so the stitcher
            // starts locked onto the exact brick/plank course.
            if slotIndex >= 1, let track = mosaicTracking, track.isTracking, track.confidence >= 0.45 {
                switch slotIndex {
                case 1:
                    // Shot 2 (0 -> 1)
                    mosaicPairHints[0] = MosaicPairHint(dx: track.offsetX, dy: track.offsetY)
                case 2:
                    // Shot 3 (1 -> 2)
                    mosaicPairHints[1] = MosaicPairHint(dx: track.offsetX, dy: track.offsetY)
                case 3:
                    // Shot 4 slides 2 -> 3 (left), so edge 3 -> 2 is the negated offset.
                    mosaicPairHints[2] = MosaicPairHint(dx: -track.offsetX, dy: -track.offsetY)
                default:
                    break
                }
            }

            let squarePreview = await Task.detached(priority: .userInitiated) {
                MosaicStitcher.extractReticleSquare(from: captured, maxSize: 640)
            }.value

            mosaicTiles.append(captured)
            mosaicSquares[slotIndex] = squarePreview

            if slotIndex == 0 {
                // Lock exposure, white balance & focus after Shot 1 so all 4 tiles match seamlessly.
                camera.setCaptureSettingsLocked(true)
                mosaicTargetDistance = guidance.surfaceDistanceMeters
            }

            triggerTileHaptic(completedMosaic: mosaicTiles.count == 4)
            refreshMosaicGhosts()

            if mosaicTiles.count == 4 {
                await stitchCurrentMosaic()
            }
        } catch {
            captureError = error.localizedDescription
        }
    }

    private func stitchCurrentMosaic() async {
        guard mosaicTiles.count == 4 else { return }
        let tilesToStitch = mosaicTiles
        let hintsToUse = mosaicPairHints
        camera.stopMosaicTracking()
        mosaicTracking = nil
        wasPositionAligned = false
        camera.setCaptureSettingsLocked(false)
        isStitchingMosaic = true
        captureError = nil

        do {
            let stitched = try await MosaicStitcher.stitch(tiles: tilesToStitch, pairHints: hintsToUse)
            isStitchingMosaic = false
            resetMosaic()
            activeCapture = stitched
        } catch {
            isStitchingMosaic = false
            // Pop only the 4th tile so the user can re-frame Shot 4 or Undo/Reset without losing shots 1–3.
            if mosaicTiles.count == 4 {
                mosaicTiles.removeLast()
                mosaicSquares[3] = nil
                mosaicPairHints[2] = nil
                camera.setCaptureSettingsLocked(true)
                refreshMosaicGhosts()
            }
            captureError = error.localizedDescription
        }
    }

    private func undoLastMosaicTile() {
        guard !mosaicTiles.isEmpty else { return }
        captureError = nil
        let removedIdx = mosaicTiles.count - 1
        mosaicTiles.removeLast()
        mosaicSquares[removedIdx] = nil
        if removedIdx >= 1 && removedIdx <= 3 {
            mosaicPairHints[removedIdx - 1] = nil
        }

        if mosaicTiles.isEmpty {
            camera.setCaptureSettingsLocked(false)
            mosaicTargetDistance = nil
        }
        refreshMosaicGhosts()
    }

    private func resetMosaic() {
        captureError = nil
        mosaicTiles.removeAll()
        mosaicSquares = [nil, nil, nil, nil]
        mosaicPairHints = [nil, nil, nil]
        mosaicGhostLeft = nil
        mosaicGhostTop = nil
        mosaicGhostRight = nil
        mosaicTargetDistance = nil
        mosaicTracking = nil
        wasPositionAligned = false
        camera.stopMosaicTracking()
        camera.setCaptureSettingsLocked(false)
    }

    private func refreshMosaicGhosts() {
        wasPositionAligned = false
        switch mosaicTiles.count {
        case 1:
            // Shot 2 (Top-Right): align left edge with right strip of Shot 1 (Top-Left).
            mosaicGhostLeft = mosaicSquares[0].flatMap {
                MosaicStitcher.extractEdgeGhostStrip(from: $0, edge: .right)
            }
            mosaicGhostTop = nil
            mosaicGhostRight = nil
            if let ref = mosaicSquares[0] {
                mosaicTracking = .idle(for: .topRight)
                camera.startMosaicTracking(for: .topRight, referenceSquare: ref)
            } else {
                mosaicTracking = nil
                camera.stopMosaicTracking()
            }

        case 2:
            // Shot 3 (Bottom-Right): align top edge with bottom strip of Shot 2 (Top-Right).
            mosaicGhostLeft = nil
            mosaicGhostTop = mosaicSquares[1].flatMap {
                MosaicStitcher.extractEdgeGhostStrip(from: $0, edge: .bottom)
            }
            mosaicGhostRight = nil
            if let ref = mosaicSquares[1] {
                mosaicTracking = .idle(for: .bottomRight)
                camera.startMosaicTracking(for: .bottomRight, referenceSquare: ref)
            } else {
                mosaicTracking = nil
                camera.stopMosaicTracking()
            }

        case 3:
            // Shot 4 (Bottom-Left): align top edge with Shot 1's bottom & right edge with Shot 3's left.
            mosaicGhostLeft = nil
            mosaicGhostTop = mosaicSquares[0].flatMap {
                MosaicStitcher.extractEdgeGhostStrip(from: $0, edge: .bottom)
            }
            mosaicGhostRight = mosaicSquares[2].flatMap {
                MosaicStitcher.extractEdgeGhostStrip(from: $0, edge: .left)
            }
            if let ref = mosaicSquares[2] {
                mosaicTracking = .idle(for: .bottomLeft)
                camera.startMosaicTracking(for: .bottomLeft, referenceSquare: ref)
            } else {
                mosaicTracking = nil
                camera.stopMosaicTracking()
            }

        default:
            mosaicGhostLeft = nil
            mosaicGhostTop = nil
            mosaicGhostRight = nil
            mosaicTracking = nil
            camera.stopMosaicTracking()
        }
    }

    private func triggerPositionSnapHaptic() {
        #if os(iOS)
        let gen = UISelectionFeedbackGenerator()
        gen.selectionChanged()
        #endif
    }

    private func triggerTileHaptic(completedMosaic: Bool) {
        #if os(iOS)
        if completedMosaic {
            let gen = UINotificationFeedbackGenerator()
            gen.notificationOccurred(.success)
        } else {
            let gen = UIImpactFeedbackGenerator(style: .medium)
            gen.impactOccurred()
        }
        #endif
    }

    private func importPhoto(from item: PhotosPickerItem) async {
        captureError = nil
        isLoadingSample = true
        defer {
            isLoadingSample = false
            selectedPhotoItem = nil
        }

        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                captureError = "Could not load selected photo."
                return
            }
            let captured = await Task.detached(priority: .userInitiated) {
                DepthCameraController.loadCapturedSurface(from: data)
            }.value

            if let captured {
                activeCapture = captured
            } else {
                captureError = "Unsupported image format."
            }
        } catch {
            captureError = error.localizedDescription
        }
    }

    private func loadDemoSample(_ sample: DemoSurfaceSample) async {
        captureError = nil
        if captureMode == .mosaic2x2 {
            isStitchingMosaic = true
            do {
                let tiles = await sample.generateMosaicCapture()
                let stitched = try await MosaicStitcher.stitch(tiles: tiles)
                isStitchingMosaic = false
                activeCapture = stitched
            } catch {
                isStitchingMosaic = false
                captureError = error.localizedDescription
            }
        } else {
            isLoadingSample = true
            let captured = await sample.generateCapture()
            isLoadingSample = false
            activeCapture = captured
        }
    }
}
