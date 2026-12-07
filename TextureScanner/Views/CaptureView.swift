import PhotosUI
import SwiftUI

/// Primary camera & depth-sensor capture experience with real-time parallel-surface
/// alignment guidance, live depth heatmap preview, Photos import, and demo surfaces.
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

    private let stageCoordinateSpaceName = "captureStage"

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

            // 1:1 square reticle & parallel-surface level guidance overlay when camera is running.
            if camera.status == .running {
                AlignmentOverlayView(
                    guidance: guidance,
                    showDepthOverlay: camera.showLiveDepthOverlay,
                    liveDepthOverlay: camera.liveDepthOverlay,
                    stageCoordinateSpaceName: stageCoordinateSpaceName,
                    onReticleFrameChange: { reticleFrameInStage = $0 }
                )
            }

            // Floating Liquid Glass controls.
            VStack {
                topBar
                Spacer()
                if let error = captureError {
                    Text(error)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.red.opacity(0.85), in: Capsule())
                        .padding(.bottom, 8)
                }
                bottomDock
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .coordinateSpace(name: stageCoordinateSpaceName)
        .task {
            camera.onDepthPlaneUpdate = { reading in
                guidance.updateDepthPlane(reading)
            }
            guidance.start()
            await camera.startSession()
        }
        .onDisappear {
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
                Text("Try a Simulated LiDAR Surface")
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
                        .disabled(isLoadingSample)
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

    private var bottomDock: some View {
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

            // Primary Shutter Button with parallel-alignment halo.
            Button {
                Task { await triggerCapture() }
            } label: {
                ZStack {
                    Circle()
                        .strokeBorder(
                            guidance.isAligned && camera.status == .running ? Color.green : Color.white,
                            lineWidth: 4
                        )
                        .frame(width: 78, height: 78)
                        .animation(.easeInOut(duration: 0.2), value: guidance.isAligned)

                    if camera.isCapturing || isLoadingSample {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Circle()
                            .fill(camera.status == .running ? Color.white : Color.white.opacity(0.35))
                            .frame(width: 64, height: 64)
                    }
                }
            }
            .disabled(camera.status != .running || camera.isCapturing)
            .accessibilityLabel("Capture Surface Texture")

            // Demo Samples quick menu.
            Menu {
                ForEach(DemoSurfaceSample.allCases) { sample in
                    Button {
                        Task { await loadDemoSample(sample) }
                    } label: {
                        Label(sample.rawValue, systemImage: sample.systemImage)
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
        }
        .padding(.bottom, 8)
    }

    // MARK: - Actions

    private func triggerCapture() async {
        captureError = nil
        do {
            let captured = try await camera.capturePhotoWithDepth()
            activeCapture = captured
        } catch {
            captureError = error.localizedDescription
        }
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
        isLoadingSample = true
        let captured = await sample.generateCapture()
        isLoadingSample = false
        activeCapture = captured
    }
}
