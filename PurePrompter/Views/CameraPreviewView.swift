import SwiftUI
import AVFoundation

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let isSessionRunning: Bool
    var onTapToFocus: ((CGPoint) -> Void)?

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.onTapToFocus = onTapToFocus
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {
        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
        }
        uiView.onTapToFocus = onTapToFocus
        if isSessionRunning {
            uiView.applyPortraitMirroredConnection()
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
        applyPortraitMirroredConnection()
    }

    func applyPortraitMirroredConnection() {
        guard let connection = previewLayer.connection else { return }
        if connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        // Keep preview mirrored like looking into a natural mirror
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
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
