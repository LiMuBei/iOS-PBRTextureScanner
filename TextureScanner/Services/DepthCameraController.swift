import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Observation

#if os(iOS)
import UIKit

/// Thread-confined mutable state for AVFoundation capture session, depth streaming,
/// and live 2×2 mosaic optical tracking, accessed from `sessionQueue`, `depthQueue`, and `trackingQueue`.
private nonisolated final class CameraPipelineState: @unchecked Sendable {
    let session = AVCaptureSession()
    let photoOutput = AVCapturePhotoOutput()
    let depthDataOutput = AVCaptureDepthDataOutput()
    let videoDataOutput = AVCaptureVideoDataOutput()
    let mosaicTracker = MosaicLiveTracker()
    let ciContext = CIContext()

    var videoDevice: AVCaptureDevice?
    var isConfigured = false
    var wantsDepthOverlay = false
    var lastDepthOverlayTime: CFTimeInterval = 0
    var lastMosaicTrackTime: CFTimeInterval = 0
    var activeDepthSensorLabel: String = "Photo Depth Estimate"
    var pendingCaptureSensorCropRect: CGRect?
    var liveDepthCropRect: CGRect?
    var liveVideoCropRect: CGRect?
}
#endif

/// Manages the iPhone camera & LiDAR / Dual-Camera depth capture session,
/// live depth-plane estimation, depth heatmap preview, and high-res photo+depth capture.
@MainActor
@Observable
final class DepthCameraController: NSObject {

    enum CameraStatus: Equatable {
        case idle
        case requestingPermission
        case running
        case permissionDenied
        case unavailable(String)
        case error(String)
    }

    private(set) var status: CameraStatus = .idle
    private(set) var depthSensorLabel: String = "Checking sensors…"
    private(set) var hasDepthSensor: Bool = false
    private(set) var isTorchOn: Bool = false
    private(set) var isCapturing: Bool = false
    private(set) var isCaptureLocked: Bool = false
    /// Optional colorized live depth preview overlay rendered from streaming depth frames.
    private(set) var liveDepthOverlay: CGImage?
    var showLiveDepthOverlay: Bool = false

    /// Called on the main actor when live streaming depth computes a surface plane reading.
    var onDepthPlaneUpdate: ((DepthPlaneReading) -> Void)?

    /// Called on the main actor (~15 Hz) while guiding a 2×2 mosaic slide between consecutive shots.
    var onMosaicTrackingUpdate: ((MosaicTrackingState) -> Void)?

    /// Queries the live preview layer for the current reticle crop rect in raw sensor space (`[0, 1] × [0, 1]`).
    @ObservationIgnored var sensorCropRectProvider: (() -> CGRect?)?

    #if os(iOS)
    @ObservationIgnored private nonisolated let pipeline = CameraPipelineState()
    @ObservationIgnored private let sessionQueue = DispatchQueue(label: "com.pbrtexture.camera.session", qos: .userInitiated)
    @ObservationIgnored private let depthQueue = DispatchQueue(label: "com.pbrtexture.camera.depth", qos: .userInitiated)
    @ObservationIgnored private let trackingQueue = DispatchQueue(label: "com.pbrtexture.camera.tracking", qos: .userInitiated)
    @ObservationIgnored private var photoContinuation: CheckedContinuation<CapturedSurfaceData, any Error>?

    var session: AVCaptureSession { pipeline.session }
    #endif

    func updateLiveSensorCropRect(_ sensorRect: CGRect?) {
        #if os(iOS)
        let uprightRect = sensorRect.flatMap { Self.transformSensorRect($0, applying: .right) }
        let pipelineRef = pipeline
        depthQueue.async {
            pipelineRef.liveDepthCropRect = uprightRect
        }
        trackingQueue.async {
            pipelineRef.liveVideoCropRect = uprightRect
        }
        #endif
    }

    /// Starts live optical tracking from a just-captured square reference tile toward `nextSlot`.
    func startMosaicTracking(for nextSlot: MosaicTileSlot, referenceSquare: CGImage) {
        #if os(iOS) && !targetEnvironment(simulator)
        let pipelineRef = pipeline
        trackingQueue.async {
            pipelineRef.mosaicTracker.configure(nextSlot: nextSlot, referenceSquare: referenceSquare)
            pipelineRef.lastMosaicTrackTime = 0
        }
        #endif
    }

    /// Stops live optical mosaic tracking (zero CPU cost when inactive).
    func stopMosaicTracking() {
        #if os(iOS) && !targetEnvironment(simulator)
        let pipelineRef = pipeline
        trackingQueue.async {
            pipelineRef.mosaicTracker.reset()
        }
        #endif
    }

    func setShowDepthOverlay(_ show: Bool) {
        showLiveDepthOverlay = show
        #if os(iOS)
        let pipelineRef = pipeline
        depthQueue.async {
            pipelineRef.wantsDepthOverlay = show
        }
        if !show {
            liveDepthOverlay = nil
        }
        #endif
    }

    func startSession() async {
        #if os(iOS)
        #if targetEnvironment(simulator)
        status = .unavailable("Live camera & LiDAR require a physical iPhone. Use Demo Samples or Import Photo below to test the full PBR workflow.")
        depthSensorLabel = "Simulator Mode"
        hasDepthSensor = false
        return
        #else
        status = .requestingPermission
        let authorized = await requestCameraAuthorization()
        guard authorized else {
            status = .permissionDenied
            depthSensorLabel = "No Camera Access"
            return
        }

        do {
            let info = try await configureSessionIfNeeded()
            depthSensorLabel = info.label
            hasDepthSensor = info.supportsDepth
            await runSessionOnQueue(start: true)
            status = .running
        } catch {
            status = .error(error.localizedDescription)
            depthSensorLabel = "Camera Unavailable"
        }
        #endif
        #else
        status = .unavailable("Live depth camera capture is available on iPhone. Use Demo Samples or Import Photo to generate PBR textures.")
        depthSensorLabel = "Demo Mode"
        hasDepthSensor = false
        #endif
    }

    func stopSession() {
        #if os(iOS) && !targetEnvironment(simulator)
        stopMosaicTracking()
        setCaptureSettingsLocked(false)
        Task {
            await runSessionOnQueue(start: false)
        }
        #endif
    }

    /// Locks or unlocks exposure, white balance, and focus across multi-shot mosaic captures
    /// so all 4 tiles share consistent brightness, color temperature, and focal plane.
    func setCaptureSettingsLocked(_ locked: Bool) {
        #if os(iOS) && !targetEnvironment(simulator)
        let pipelineRef = pipeline
        sessionQueue.async { [weak self] in
            guard let device = pipelineRef.videoDevice else { return }
            do {
                try device.lockForConfiguration()
                if locked {
                    if device.isExposureModeSupported(.locked) {
                        device.exposureMode = .locked
                    }
                    if device.isWhiteBalanceModeSupported(.locked) {
                        device.whiteBalanceMode = .locked
                    }
                    if device.isFocusModeSupported(.locked) {
                        device.focusMode = .locked
                    }
                } else {
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                    if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                        device.whiteBalanceMode = .continuousAutoWhiteBalance
                    }
                    if device.isFocusModeSupported(.continuousAutoFocus) {
                        device.focusMode = .continuousAutoFocus
                    }
                }
                device.unlockForConfiguration()
                Task { @MainActor [weak self] in
                    self?.isCaptureLocked = locked
                }
            } catch {
                // Ignore lock failures on unsupported hardware states.
            }
        }
        #else
        isCaptureLocked = locked
        #endif
    }

    func toggleTorch() {
        #if os(iOS) && !targetEnvironment(simulator)
        let targetState = !isTorchOn
        let pipelineRef = pipeline
        sessionQueue.async { [weak self] in
            guard let device = pipelineRef.videoDevice, device.hasTorch else { return }
            do {
                try device.lockForConfiguration()
                if targetState {
                    try device.setTorchModeOn(level: 0.7)
                } else {
                    device.torchMode = .off
                }
                device.unlockForConfiguration()
                Task { @MainActor [weak self] in
                    self?.isTorchOn = targetState
                }
            } catch {
                // Ignore torch errors on unsupported hardware states.
            }
        }
        #endif
    }

    func focus(at normalizedPoint: CGPoint) {
        #if os(iOS) && !targetEnvironment(simulator)
        guard !isCaptureLocked else { return }
        let pipelineRef = pipeline
        sessionQueue.async {
            guard let device = pipelineRef.videoDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = normalizedPoint
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = normalizedPoint
                    device.exposureMode = .autoExpose
                }
                device.unlockForConfiguration()
            } catch {
                // Ignore focus lock failures.
            }
        }
        #endif
    }

    /// Captures a high-resolution photo together with synchronized depth sensor data.
    func capturePhotoWithDepth() async throws -> CapturedSurfaceData {
        #if os(iOS) && !targetEnvironment(simulator)
        guard status == .running, !isCapturing else {
            throw CaptureError.sessionNotReady
        }
        isCapturing = true
        defer { isCapturing = false }

        let sensorCropRect = sensorCropRectProvider?()
        updateLiveSensorCropRect(sensorCropRect)

        let pipelineRef = pipeline
        return try await withCheckedThrowingContinuation { continuation in
            self.photoContinuation = continuation
            sessionQueue.async { [weak self] in
                guard let self else { return }
                pipelineRef.pendingCaptureSensorCropRect = sensorCropRect
                let settings = AVCapturePhotoSettings()
                settings.photoQualityPrioritization = .quality
                if pipelineRef.photoOutput.isDepthDataDeliveryEnabled {
                    settings.isDepthDataDeliveryEnabled = true
                    settings.embedsDepthDataInPhoto = true
                    settings.isDepthDataFiltered = true
                }
                pipelineRef.photoOutput.capturePhoto(with: settings, delegate: self)
            }
        }
        #else
        throw CaptureError.cameraUnavailable
        #endif
    }

    /// Imports image data (e.g. from PhotosPicker) and extracts embedded iPhone depth data if present.
    nonisolated static func loadCapturedSurface(from imageData: Data) -> CapturedSurfaceData? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else {
            return nil
        }

        // Apply EXIF orientation so the resulting CGImage is upright.
        let ciImage = CIImage(data: imageData, options: [.applyOrientationProperty: true])
        let context = CIContext()
        let colorImage: CGImage?
        if let ciImage {
            colorImage = context.createCGImage(ciImage, from: ciImage.extent)
        } else {
            colorImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }

        guard let finalColor = colorImage else { return nil }

        // Read EXIF orientation to align any auxiliary depth map identically.
        var exifOrientation: CGImagePropertyOrientation = .up
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let rawOrient = props[kCGImagePropertyOrientation] as? UInt32,
           let parsed = CGImagePropertyOrientation(rawValue: rawOrient) {
            exifOrientation = parsed
        }

        // Check for embedded depth or disparity auxiliary data (from Portrait/LiDAR photos).
        var depthField: DepthField?
        var depthLabel = "Estimated from Photo"

        let auxTypes: [CFString] = [
            kCGImageAuxiliaryDataTypeDepth,
            kCGImageAuxiliaryDataTypeDisparity
        ]
        for auxType in auxTypes {
            if let auxDict = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, auxType) as? [AnyHashable: Any],
               let rawDepthData = try? AVDepthData(fromDictionaryRepresentation: auxDict) {
                let oriented = rawDepthData.applyingExifOrientation(exifOrientation)
                if let extracted = extractDepthField(from: oriented) {
                    depthField = extracted
                    depthLabel = auxType == kCGImageAuxiliaryDataTypeDepth ? "Embedded Depth Map" : "Embedded Disparity Depth"
                    break
                }
            }
        }

        return CapturedSurfaceData(
            colorImage: finalColor,
            depthField: depthField,
            depthSourceLabel: depthLabel
        )
    }

    /// Transforms a normalized rect in raw camera sensor space (`[0, 1] × [0, 1]`, top-left origin)
    /// into upright image space matching `applyingExifOrientation(orientation)`.
    nonisolated static func transformSensorRect(
        _ rect: CGRect,
        applying orientation: CGImagePropertyOrientation
    ) -> CGRect? {
        guard rect.minX.isFinite, rect.minY.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0.01, rect.height > 0.01
        else {
            return nil
        }

        let transformed: CGRect
        switch orientation {
        case .up:
            transformed = rect
        case .upMirrored:
            transformed = CGRect(x: 1.0 - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
        case .down:
            transformed = CGRect(x: 1.0 - rect.maxX, y: 1.0 - rect.maxY, width: rect.width, height: rect.height)
        case .downMirrored:
            transformed = CGRect(x: rect.minX, y: 1.0 - rect.maxY, width: rect.width, height: rect.height)
        case .leftMirrored:
            transformed = CGRect(x: rect.minY, y: rect.minX, width: rect.height, height: rect.width)
        case .right:
            transformed = CGRect(x: 1.0 - rect.maxY, y: rect.minX, width: rect.height, height: rect.width)
        case .rightMirrored:
            transformed = CGRect(x: 1.0 - rect.maxY, y: 1.0 - rect.maxX, width: rect.height, height: rect.width)
        case .left:
            transformed = CGRect(x: rect.minY, y: 1.0 - rect.maxX, width: rect.height, height: rect.width)
        }

        let minX = min(max(transformed.minX, 0.0), 1.0)
        let minY = min(max(transformed.minY, 0.0), 1.0)
        let maxX = min(max(transformed.maxX, 0.0), 1.0)
        let maxY = min(max(transformed.maxY, 0.0), 1.0)
        let clamped = CGRect(x: minX, y: minY, width: max(0.0, maxX - minX), height: max(0.0, maxY - minY))
        guard clamped.width > 0.05, clamped.height > 0.05 else {
            return nil
        }
        return clamped
    }

    // MARK: - Depth Buffer Extraction

    nonisolated static func extractDepthField(from depthData: AVDepthData) -> DepthField? {
        let converted: AVDepthData
        if depthData.depthDataType == kCVPixelFormatType_DepthFloat32 {
            converted = depthData
        } else if depthData.availableDepthDataTypes.contains(kCVPixelFormatType_DepthFloat32) {
            converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        } else if depthData.availableDepthDataTypes.contains(kCVPixelFormatType_DisparityFloat32) {
            converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
        } else {
            converted = depthData
        }

        let pixelBuffer = converted.depthDataMap
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let isDisparity = (pixelFormat == kCVPixelFormatType_DisparityFloat32 || pixelFormat == kCVPixelFormatType_DisparityFloat16)

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 4, height > 4, let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }

        var values = [Float](repeating: .nan, count: width * height)
        var minD: Float = .greatestFiniteMagnitude
        var maxD: Float = -.greatestFiniteMagnitude

        if pixelFormat == kCVPixelFormatType_DepthFloat32 || pixelFormat == kCVPixelFormatType_DisparityFloat32 {
            for y in 0..<height {
                let rowPtr = baseAddress.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float32.self)
                let dstRow = y * width
                for x in 0..<width {
                    var val = rowPtr[x]
                    if isDisparity, val.isFinite, val > 0.001 {
                        val = 1.0 / val
                    }
                    if val.isFinite, val > 0.02, val < 20.0 {
                        values[dstRow + x] = val
                        minD = min(minD, val)
                        maxD = max(maxD, val)
                    }
                }
            }
        } else if pixelFormat == kCVPixelFormatType_DepthFloat16 || pixelFormat == kCVPixelFormatType_DisparityFloat16 {
            for y in 0..<height {
                let rowPtr = baseAddress.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float16.self)
                let dstRow = y * width
                for x in 0..<width {
                    var val = Float(rowPtr[x])
                    if isDisparity, val.isFinite, val > 0.001 {
                        val = 1.0 / val
                    }
                    if val.isFinite, val > 0.02, val < 20.0 {
                        values[dstRow + x] = val
                        minD = min(minD, val)
                        maxD = max(maxD, val)
                    }
                }
            }
        } else {
            return nil
        }

        guard maxD > minD else { return nil }
        return DepthField(
            width: width,
            height: height,
            values: values,
            minValidDepth: minD,
            maxValidDepth: maxD
        )
    }

    nonisolated enum CaptureError: LocalizedError {
        case sessionNotReady
        case cameraUnavailable
        case failedToDecodePhoto

        var errorDescription: String? {
            switch self {
            case .sessionNotReady: "Camera session is not ready yet."
            case .cameraUnavailable: "No camera hardware is available on this device."
            case .failedToDecodePhoto: "Could not decode captured photo."
            }
        }
    }

    // MARK: - iOS Session Configuration

    #if os(iOS)
    private func requestCameraAuthorization() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        default:
            return false
        }
    }

    private func configureSessionIfNeeded() async throws -> (label: String, supportsDepth: Bool) {
        let pipelineRef = pipeline
        let depthQueueRef = depthQueue
        let trackingQueueRef = trackingQueue
        return try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async { [weak self] in
                guard let self else { return }
                if pipelineRef.isConfigured {
                    continuation.resume(returning: (
                        pipelineRef.activeDepthSensorLabel,
                        pipelineRef.photoOutput.isDepthDataDeliveryEnabled
                    ))
                    return
                }

                // Prefer LiDAR depth camera first, then dual/triple stereo depth, then standard wide.
                let preferredTypes: [(AVCaptureDevice.DeviceType, String)] = [
                    (.builtInLiDARDepthCamera, "LiDAR Depth"),
                    (.builtInDualWideCamera, "Dual-Wide Depth"),
                    (.builtInDualCamera, "Dual-Cam Depth"),
                    (.builtInTripleCamera, "Triple-Cam"),
                    (.builtInWideAngleCamera, "Wide Camera")
                ]

                var selectedDevice: AVCaptureDevice?
                var selectedLabel = "Camera"

                for (deviceType, label) in preferredTypes {
                    if let dev = AVCaptureDevice.default(deviceType, for: .video, position: .back) {
                        selectedDevice = dev
                        selectedLabel = label
                        break
                    }
                }

                guard let device = selectedDevice else {
                    continuation.resume(throwing: CaptureError.cameraUnavailable)
                    return
                }

                do {
                    let input = try AVCaptureDeviceInput(device: device)
                    pipelineRef.session.beginConfiguration()
                    pipelineRef.session.sessionPreset = .photo

                    guard pipelineRef.session.canAddInput(input) else {
                        pipelineRef.session.commitConfiguration()
                        continuation.resume(throwing: CaptureError.cameraUnavailable)
                        return
                    }
                    pipelineRef.session.addInput(input)
                    pipelineRef.videoDevice = device

                    // Configure best available DepthFloat format on the device if supported.
                    let depthFormats = device.activeFormat.supportedDepthDataFormats
                    let preferredDepthFormat = depthFormats.first { format in
                        let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
                        return subType == kCVPixelFormatType_DepthFloat32 || subType == kCVPixelFormatType_DepthFloat16
                    } ?? depthFormats.first

                    if let depthFormat = preferredDepthFormat {
                        try device.lockForConfiguration()
                        device.activeDepthDataFormat = depthFormat
                        device.unlockForConfiguration()
                    }

                    // Add photo output and enable depth delivery.
                    pipelineRef.photoOutput.maxPhotoQualityPrioritization = .quality
                    if pipelineRef.session.canAddOutput(pipelineRef.photoOutput) {
                        pipelineRef.session.addOutput(pipelineRef.photoOutput)
                    }
                    let supportsDepth = pipelineRef.photoOutput.isDepthDataDeliverySupported
                    if supportsDepth {
                        pipelineRef.photoOutput.isDepthDataDeliveryEnabled = true
                    }

                    // Add live streaming depth output for real-time surface distance & plane alignment.
                    if supportsDepth, pipelineRef.session.canAddOutput(pipelineRef.depthDataOutput) {
                        pipelineRef.depthDataOutput.isFilteringEnabled = true
                        pipelineRef.depthDataOutput.setDelegate(self, callbackQueue: depthQueueRef)
                        pipelineRef.session.addOutput(pipelineRef.depthDataOutput)
                    }

                    // Add lightweight Y-plane video output for real-time 2×2 mosaic slide guidance.
                    pipelineRef.videoDataOutput.alwaysDiscardsLateVideoFrames = true
                    pipelineRef.videoDataOutput.videoSettings = [
                        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                    ]
                    if pipelineRef.session.canAddOutput(pipelineRef.videoDataOutput) {
                        pipelineRef.videoDataOutput.setSampleBufferDelegate(self, queue: trackingQueueRef)
                        pipelineRef.session.addOutput(pipelineRef.videoDataOutput)
                    }

                    pipelineRef.session.commitConfiguration()
                    pipelineRef.isConfigured = true
                    let finalLabel = supportsDepth ? selectedLabel : "Photo Depth Estimate"
                    pipelineRef.activeDepthSensorLabel = finalLabel
                    continuation.resume(returning: (finalLabel, supportsDepth))
                } catch {
                    pipelineRef.session.commitConfiguration()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func runSessionOnQueue(start: Bool) async {
        let pipelineRef = pipeline
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                if start, !pipelineRef.session.isRunning {
                    pipelineRef.session.startRunning()
                } else if !start, pipelineRef.session.isRunning {
                    pipelineRef.session.stopRunning()
                }
                continuation.resume()
            }
        }
    }
    #endif
}

// MARK: - iOS Delegates

#if os(iOS)
extension DepthCameraController: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: (any Error)?
    ) {
        if let error {
            Task { @MainActor [weak self] in
                self?.photoContinuation?.resume(throwing: error)
                self?.photoContinuation = nil
            }
            return
        }

        // Extract upright CGImage from photo file data representation.
        var colorImage: CGImage?
        var exifOrientation: CGImagePropertyOrientation = .right

        if let rawOrient = photo.metadata[kCGImagePropertyOrientation as String] as? UInt32,
           let parsed = CGImagePropertyOrientation(rawValue: rawOrient) {
            exifOrientation = parsed
        }

        if let fileData = photo.fileDataRepresentation(),
           let ciImage = CIImage(data: fileData, options: [.applyOrientationProperty: true]) {
            colorImage = pipeline.ciContext.createCGImage(ciImage, from: ciImage.extent)
        } else if let rawCG = photo.cgImageRepresentation() {
            let orientedCI = CIImage(cgImage: rawCG).oriented(exifOrientation)
            colorImage = pipeline.ciContext.createCGImage(orientedCI, from: orientedCI.extent)
        }

        guard let finalColor = colorImage else {
            Task { @MainActor [weak self] in
                self?.photoContinuation?.resume(throwing: CaptureError.failedToDecodePhoto)
                self?.photoContinuation = nil
            }
            return
        }

        var depthField: DepthField?
        var depthLabel = "Photo Depth Estimate"
        if let rawDepth = photo.depthData {
            let orientedDepth = rawDepth.applyingExifOrientation(exifOrientation)
            if let extracted = Self.extractDepthField(from: orientedDepth) {
                depthField = extracted
                depthLabel = pipeline.activeDepthSensorLabel
            }
        }

        let sensorCropRect = pipeline.pendingCaptureSensorCropRect
        pipeline.pendingCaptureSensorCropRect = nil
        let uprightCropRect = sensorCropRect.flatMap {
            Self.transformSensorRect($0, applying: exifOrientation)
        }

        let captured = CapturedSurfaceData(
            colorImage: finalColor,
            depthField: depthField,
            depthSourceLabel: depthLabel,
            normalizedCropRect: uprightCropRect
        )

        Task { @MainActor [weak self] in
            self?.photoContinuation?.resume(returning: captured)
            self?.photoContinuation = nil
        }
    }
}

extension DepthCameraController: AVCaptureDepthDataOutputDelegate {
    nonisolated func depthDataOutput(
        _ output: AVCaptureDepthDataOutput,
        didOutput depthData: AVDepthData,
        timestamp: CMTime,
        connection: AVCaptureConnection
    ) {
        let now = CACurrentMediaTime()
        // Throttle live UI telemetry updates to ~10 Hz to keep CPU & battery usage low.
        guard now - pipeline.lastDepthOverlayTime >= 0.1 else { return }
        pipeline.lastDepthOverlayTime = now

        let oriented = depthData.applyingExifOrientation(.right)
        guard let field = Self.extractDepthField(from: oriented) else { return }

        let cropRect = pipeline.liveDepthCropRect
        let reading = Self.estimateDepthPlane(from: field, cropRect: cropRect)
        let overlay: CGImage? = pipeline.wantsDepthOverlay
            ? Self.renderDepthHeatmap(from: field, cropRect: cropRect)
            : nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            if let reading {
                self.onDepthPlaneUpdate?(reading)
            }
            if self.showLiveDepthOverlay {
                self.liveDepthOverlay = overlay
            }
        }
    }

    /// Samples the center patch of the framed surface region to estimate distance and tilt angle vs camera axis.
    private nonisolated static func estimateDepthPlane(
        from field: DepthField,
        cropRect: CGRect?
    ) -> DepthPlaneReading? {
        let w = field.width
        let h = field.height

        let regionX0: Int
        let regionY0: Int
        let regionW: Int
        let regionH: Int
        if let cropRect, cropRect.width > 0.05, cropRect.height > 0.05 {
            regionX0 = max(0, min(w - 1, Int((cropRect.minX * CGFloat(w)).rounded())))
            regionY0 = max(0, min(h - 1, Int((cropRect.minY * CGFloat(h)).rounded())))
            let x1 = max(regionX0 + 1, min(w, Int((cropRect.maxX * CGFloat(w)).rounded())))
            let y1 = max(regionY0 + 1, min(h, Int((cropRect.maxY * CGFloat(h)).rounded())))
            regionW = x1 - regionX0
            regionH = y1 - regionY0
        } else {
            regionX0 = 0
            regionY0 = 0
            regionW = w
            regionH = h
        }

        let cx = regionX0 + regionW / 2
        let cy = regionY0 + regionH / 2
        let span = max(4, min(regionW, regionH) / 4)

        func avgDepth(x0: Int, y0: Int, radius: Int) -> Float? {
            var sum: Float = 0
            var count = 0
            for y in max(0, y0 - radius)...min(h - 1, y0 + radius) {
                for x in max(0, x0 - radius)...min(w - 1, x0 + radius) {
                    let v = field.values[y * w + x]
                    if v.isFinite, v > 0.05, v < 10.0 {
                        sum += v
                        count += 1
                    }
                }
            }
            return count > 0 ? sum / Float(count) : nil
        }

        let r = max(2, span / 3)
        guard let zCenter = avgDepth(x0: cx, y0: cy, radius: r),
              let zLeft = avgDepth(x0: cx - span, y0: cy, radius: r),
              let zRight = avgDepth(x0: cx + span, y0: cy, radius: r),
              let zTop = avgDepth(x0: cx, y0: cy - span, radius: r),
              let zBottom = avgDepth(x0: cx, y0: cy + span, radius: r)
        else {
            return nil
        }

        // Approximate physical span across the sampled patch assuming ~60° horizontal FOV.
        let halfPhysicalSpan = zCenter * tan(Float.pi / 6.0) * (Float(span) / Float(max(w / 2, 1)))
        let baseline = max(halfPhysicalSpan * 2.0, 0.02)

        let tiltX = atan2(zRight - zLeft, baseline)
        let tiltY = atan2(zBottom - zTop, baseline)

        let expectedCenter = (zLeft + zRight + zTop + zBottom) * 0.25
        let curvature = abs(zCenter - expectedCenter) / max(zCenter, 0.1)
        let flatness = max(0, min(1, 1.0 - curvature * 12.0))

        return DepthPlaneReading(
            centerDistanceMeters: zCenter,
            tiltXRadians: tiltX,
            tiltYRadians: tiltY,
            flatnessScore: flatness
        )
    }

    /// Renders a translucent Turbo/Plasma-inspired heatmap cropped to the framed reticle region.
    private nonisolated static func renderDepthHeatmap(
        from field: DepthField,
        cropRect: CGRect?
    ) -> CGImage? {
        let w = field.width
        let h = field.height

        let x0: Int
        let y0: Int
        let outW: Int
        let outH: Int
        if let cropRect, cropRect.width > 0.05, cropRect.height > 0.05 {
            x0 = max(0, min(w - 1, Int(floor(cropRect.minX * CGFloat(w)))))
            y0 = max(0, min(h - 1, Int(floor(cropRect.minY * CGFloat(h)))))
            let x1 = max(x0 + 1, min(w, Int(ceil(cropRect.maxX * CGFloat(w)))))
            let y1 = max(y0 + 1, min(h, Int(ceil(cropRect.maxY * CGFloat(h)))))
            outW = x1 - x0
            outH = y1 - y0
        } else {
            x0 = 0
            y0 = 0
            outW = w
            outH = h
        }

        var localMin: Float = .greatestFiniteMagnitude
        var localMax: Float = -.greatestFiniteMagnitude
        for y in 0..<outH {
            let srcRow = (y0 + y) * w + x0
            for x in 0..<outW {
                let z = field.values[srcRow + x]
                if z.isFinite, z > 0.02 {
                    localMin = min(localMin, z)
                    localMax = max(localMax, z)
                }
            }
        }
        let minD = localMin.isFinite && localMax > localMin ? localMin : field.minValidDepth
        let range = max((localMax > localMin ? localMax : field.maxValidDepth) - minD, 0.05)

        var rgba = [UInt8](repeating: 0, count: outW * outH * 4)

        for y in 0..<outH {
            let srcRow = (y0 + y) * w + x0
            let dstRow = y * outW
            for x in 0..<outW {
                let z = field.values[srcRow + x]
                let p = (dstRow + x) * 4
                guard z.isFinite, z > 0.02 else {
                    rgba[p + 3] = 0
                    continue
                }
                // Invert so closer surfaces glow warm cyan/amber and farther areas are deep indigo.
                let t = 1.0 - min(max((z - minD) / range, 0), 1)
                let r = min(max(1.5 - abs(4.0 * t - 3.0), 0), 1)
                let g = min(max(1.5 - abs(4.0 * t - 2.0), 0), 1)
                let b = min(max(1.5 - abs(4.0 * t - 1.0), 0), 1)
                rgba[p]     = UInt8(r * 255)
                rgba[p + 1] = UInt8(g * 255)
                rgba[p + 2] = UInt8(b * 255)
                rgba[p + 3] = 170
            }
        }

        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(rgba) as CFData)
        else { return nil }

        return CGImage(
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: outW * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

extension DepthCameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        // Zero overhead when not actively guiding a 2×2 mosaic slide.
        guard pipeline.mosaicTracker.isActive else { return }

        let now = CFAbsoluteTimeGetCurrent()
        guard now - pipeline.lastMosaicTrackTime >= 0.065 else { return }
        pipeline.lastMosaicTrackTime = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 1 else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let rawW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let rawH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        guard rawW > 16, rawH > 16,
              let baseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)
        else { return }

        let yPlane = baseAddress.assumingMemoryBound(to: UInt8.self)

        // Resolve upright reticle crop rect (fallback to centered 1:1 square if preview hasn't reported yet).
        let isLandscapeSensor = rawW >= rawH
        let uprightW = isLandscapeSensor ? Float(rawH) : Float(rawW)
        let uprightH = isLandscapeSensor ? Float(rawW) : Float(rawH)
        let cropRect: CGRect
        if let liveRect = pipeline.liveVideoCropRect, liveRect.width > 0.05, liveRect.height > 0.05 {
            cropRect = liveRect
        } else {
            let side = min(uprightW, uprightH)
            let nw = CGFloat(side / uprightW)
            let nh = CGFloat(side / uprightH)
            cropRect = CGRect(x: (1.0 - nw) * 0.5, y: (1.0 - nh) * 0.5, width: nw, height: nh)
        }

        // Sample a 64×64 upright luma grid directly from the camera's Y-plane (zero allocation).
        let trackSize = MosaicLiveTracker.trackSize
        var luma64 = [Float](repeating: 0, count: trackSize * trackSize)
        let minX = Float(cropRect.minX)
        let minY = Float(cropRect.minY)
        let spanX = Float(cropRect.width)
        let spanY = Float(cropRect.height)
        let invTrack = 1.0 / Float(trackSize)
        let inv255: Float = 1.0 / 255.0
        let maxRawX = rawW - 1
        let maxRawY = rawH - 1
        let rawWF = Float(rawW)
        let rawHF = Float(rawH)

        if isLandscapeSensor {
            // Raw camera sensor is rotated 90° CCW relative to portrait upright (.right):
            //   sx = uy,  sy = 1.0 - ux
            for y in 0..<trackSize {
                let uy = minY + (Float(y) + 0.5) * invTrack * spanY
                let sx = min(max(0, Int(uy * rawWF)), maxRawX)
                let dstRow = y * trackSize
                for x in 0..<trackSize {
                    let ux = minX + (Float(x) + 0.5) * invTrack * spanX
                    let sy = min(max(0, Int((1.0 - ux) * rawHF)), maxRawY)
                    luma64[dstRow + x] = Float(yPlane[sy * bytesPerRow + sx]) * inv255
                }
            }
        } else {
            for y in 0..<trackSize {
                let uy = minY + (Float(y) + 0.5) * invTrack * spanY
                let sy = min(max(0, Int(uy * rawHF)), maxRawY)
                let srcRow = sy * bytesPerRow
                let dstRow = y * trackSize
                for x in 0..<trackSize {
                    let ux = minX + (Float(x) + 0.5) * invTrack * spanX
                    let sx = min(max(0, Int(ux * rawWF)), maxRawX)
                    luma64[dstRow + x] = Float(yPlane[srcRow + sx]) * inv255
                }
            }
        }

        let state = pipeline.mosaicTracker.processFrame(luma64: luma64)
        Task { @MainActor [weak self] in
            self?.onMosaicTrackingUpdate?(state)
        }
    }
}
#endif
