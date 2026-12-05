import AVFoundation
import SwiftUI

#if os(iOS)
import UIKit

/// Live camera viewfinder backed by `AVCaptureVideoPreviewLayer` with tap-to-focus
/// and sensor-space framing rect conversion for WYSIWYG reticle capture.
struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    var reticleRectInView: CGRect = .zero
    var onTapToFocus: ((CGPoint) -> Void)?
    var onSensorCropRectChange: ((CGRect?) -> Void)?
    var onSensorCropRectProviderReady: ((@escaping @MainActor () -> CGRect?) -> Void)?

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.reticleRectInView = reticleRectInView
        view.onTapNormalized = onTapToFocus
        view.onSensorCropRectChange = onSensorCropRectChange
        onSensorCropRectProviderReady?({ [weak view] in
            view?.computeSensorCropRect()
        })
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        uiView.onTapNormalized = onTapToFocus
        uiView.onSensorCropRectChange = onSensorCropRectChange
        if uiView.reticleRectInView != reticleRectInView {
            uiView.reticleRectInView = reticleRectInView
        }
        uiView.reportSensorCropRectIfNeeded()
    }

    final class PreviewContainerView: UIView {
        var onTapNormalized: ((CGPoint) -> Void)?
        var onSensorCropRectChange: ((CGRect?) -> Void)?
        var reticleRectInView: CGRect = .zero
        private var lastReportedSensorRect: CGRect?

        override class var layerClass: AnyClass {
            AVCaptureVideoPreviewLayer.self
        }

        var previewLayer: AVCaptureVideoPreviewLayer {
            // Safe cast guaranteed by `layerClass`.
            (layer as? AVCaptureVideoPreviewLayer) ?? AVCaptureVideoPreviewLayer()
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            addGestureRecognizer(tap)
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            backgroundColor = .black
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportSensorCropRectIfNeeded()
        }

        func computeSensorCropRect() -> CGRect? {
            guard bounds.width > 1, bounds.height > 1,
                  reticleRectInView.width > 1, reticleRectInView.height > 1
            else {
                return nil
            }
            let rect = previewLayer.metadataOutputRectConverted(fromLayerRect: reticleRectInView)
            guard rect.minX.isFinite, rect.minY.isFinite,
                  rect.width.isFinite, rect.height.isFinite,
                  rect.width > 0.05, rect.height > 0.05
            else {
                return nil
            }
            return rect
        }

        func reportSensorCropRectIfNeeded() {
            let current = computeSensorCropRect()
            if !rectsApproximatelyEqual(current, lastReportedSensorRect) {
                lastReportedSensorRect = current
                onSensorCropRectChange?(current)
            }
        }

        private func rectsApproximatelyEqual(_ lhs: CGRect?, _ rhs: CGRect?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil):
                return true
            case let (a?, b?):
                let eps: CGFloat = 0.001
                return abs(a.minX - b.minX) < eps
                    && abs(a.minY - b.minY) < eps
                    && abs(a.width - b.width) < eps
                    && abs(a.height - b.height) < eps
            default:
                return false
            }
        }

        @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
            let point = recognizer.location(in: self)
            let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: point)
            onTapNormalized?(devicePoint)
        }
    }
}
#endif
