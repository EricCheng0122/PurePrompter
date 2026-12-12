import SwiftUI
import AVFoundation

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let isSessionRunning: Bool
    var onPreviewLayerReady: ((AVCaptureVideoPreviewLayer) -> Void)?
    var onTapToFocus: ((CGPoint) -> Void)?

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.onTapToFocus = onTapToFocus
        onPreviewLayerReady?(view.previewLayer)
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        uiView.onTapToFocus = onTapToFocus
        if isSessionRunning {
            onPreviewLayerReady?(uiView.previewLayer)
        }
    }
}

final class PreviewContainerView: UIView {
    var onTapToFocus: ((CGPoint) -> Void)?

    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }

    var previewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        previewLayer.frame = bounds
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let pointInView = gesture.location(in: self)
        let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: pointInView)
        showFocusIndicator(at: pointInView)
        onTapToFocus?(devicePoint)
    }

    private func showFocusIndicator(at point: CGPoint) {
        let box = UIView(frame: CGRect(x: 0, y: 0, width: 72, height: 72))
        box.center = point
        box.layer.borderColor = UIColor.systemYellow.cgColor
        box.layer.borderWidth = 1.8
        box.layer.cornerRadius = 8
        box.transform = CGAffineTransform(scaleX: 1.25, y: 1.25)
        box.alpha = 0
        addSubview(box)

        UIView.animate(withDuration: 0.16, animations: {
            box.alpha = 1
            box.transform = .identity
        }) { _ in
            UIView.animate(withDuration: 0.25, delay: 0.65, options: [], animations: {
                box.alpha = 0
            }) { _ in
                box.removeFromSuperview()
            }
        }
    }
}
