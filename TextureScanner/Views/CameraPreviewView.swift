import AVFoundation
import SwiftUI

#if os(iOS)
import UIKit

/// Live camera viewfinder backed by `AVCaptureVideoPreviewLayer` with tap-to-focus support.
struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    var onTapToFocus: ((CGPoint) -> Void)?

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.onTapNormalized = onTapToFocus
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        uiView.onTapNormalized = onTapToFocus
    }

    final class PreviewContainerView: UIView {
        var onTapNormalized: ((CGPoint) -> Void)?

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

        @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
            let point = recognizer.location(in: self)
            let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: point)
            onTapNormalized?(devicePoint)
        }
    }
}
#endif
