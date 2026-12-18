import SwiftUI
import AVFoundation
import UIKit

/// Native 4K camera preview with professional touch gestures:
/// - Tap: Focus & Expose (only renders reticle when hardware actually accepts the point — zero fake feedback)
/// - Long Press (0.45s): Lock AE/AF with double-box reticle & standby-only haptic (never vibrates while recording)
/// - Vertical Pan after Focus: Live EV exposure bias slider next to focus reticle
/// - Two-Finger Pinch (rear lenses): Smooth hardware zoom
struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let isSessionRunning: Bool
    let isRecording: Bool
    let isRearLens: Bool
    let isAEAFLocked: Bool
    let currentEVBias: Float
    let lensChangeToken: CameraLensOption
    var onPreviewLayerReady: ((AVCaptureVideoPreviewLayer) -> Void)?
    var onTapToFocus: ((CGPoint) -> Bool)?
    var onLongPressToLock: ((CGPoint) -> Bool)?
    var onAdjustEV: ((Float) -> Void)?
    var onQueryCurrentZoom: (() -> CGFloat)?
    var onPinchZoom: ((CGFloat) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        syncViewProps(view, context: context)
        context.coordinator.lastSession = session
        context.coordinator.lastIsSessionRunning = isSessionRunning
        context.coordinator.lastLens = lensChangeToken
        onPreviewLayerReady?(view.previewLayer)
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {
        let coord = context.coordinator
        var shouldNotifyLayerReady = false

        if uiView.previewLayer.session !== session {
            uiView.previewLayer.session = session
            coord.lastSession = session
            shouldNotifyLayerReady = true
        }

        if isSessionRunning && !coord.lastIsSessionRunning {
            shouldNotifyLayerReady = true
        }
        coord.lastIsSessionRunning = isSessionRunning

        if coord.lastLens != lensChangeToken {
            coord.lastLens = lensChangeToken
            uiView.resetZoomTracking(for: lensChangeToken)
        }

        syncViewProps(uiView, context: context)

        if shouldNotifyLayerReady {
            onPreviewLayerReady?(uiView.previewLayer)
        }
    }

    private func syncViewProps(_ view: PreviewContainerView, context: Context) {
        view.isRecording = isRecording
        view.isRearLens = isRearLens
        view.syncAEAFLockedState(isAEAFLocked)
        view.currentEVBias = currentEVBias
        view.onTapToFocus = onTapToFocus
        view.onLongPressToLock = onLongPressToLock
        view.onAdjustEV = onAdjustEV
        view.onQueryCurrentZoom = onQueryCurrentZoom
        view.onPinchZoom = onPinchZoom
    }

    final class Coordinator {
        weak var lastSession: AVCaptureSession?
        var lastIsSessionRunning: Bool = false
        var lastLens: CameraLensOption = .front
    }
}

final class PreviewContainerView: UIView, UIGestureRecognizerDelegate {
    var isRecording: Bool = false
    var isRearLens: Bool = false
    var currentEVBias: Float = 0.0

    var onTapToFocus: ((CGPoint) -> Bool)?
    var onLongPressToLock: ((CGPoint) -> Bool)?
    var onAdjustEV: ((Float) -> Void)?
    var onQueryCurrentZoom: (() -> CGFloat)?
    var onPinchZoom: ((CGFloat) -> Void)?

    private var isAEAFLockedState: Bool = false
    private var activeFocusContainer: UIView?
    private var evSliderTrackView: UIView?
    private var evSunThumbView: UIImageView?
    private var evValueLabel: UILabel?
    private var fadeWorkItem: DispatchWorkItem?
    private var isEVAdjustActive: Bool = false
    private var evDragStartBias: Float = 0.0

    // Pinch zoom tracking
    private var trackedZoomFactor: CGFloat = 1.0
    private var pinchBaseZoomFactor: CGFloat = 1.0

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
        tap.cancelsTouchesInView = false
        tap.delegate = self
        addGestureRecognizer(tap)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        longPress.allowableMovement = 14
        longPress.delegate = self
        addGestureRecognizer(longPress)

        tap.require(toFail: longPress)

        let evPan = UIPanGestureRecognizer(target: self, action: #selector(handleEVPan(_:)))
        evPan.maximumNumberOfTouches = 1
        evPan.delegate = self
        addGestureRecognizer(evPan)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        previewLayer.frame = bounds
    }

    func resetZoomTracking(for lens: CameraLensOption) {
        trackedZoomFactor = lens.targetZoomFactor
        pinchBaseZoomFactor = trackedZoomFactor
    }

    func syncAEAFLockedState(_ locked: Bool) {
        if isAEAFLockedState && !locked {
            clearFocusReticle(animated: true)
        }
        isAEAFLockedState = locked
    }

    // MARK: - Focus Safe-Zone Guard (Prevents Accidental Focus Taps Near Record Dock & Top Bar!)
    private func isPointInFocusAllowedZone(_ point: CGPoint) -> Bool {
        let topExclusion = safeAreaInsets.top + 48.0
        // Generous bottom exclusion covering the record button, surrounding thumb gaps, lens bar & review pill
        let bottomExclusion = safeAreaInsets.bottom + (isRecording ? 136.0 : 184.0)
        return point.y > topExclusion && point.y < (bounds.height - bottomExclusion)
    }

    // MARK: - Gesture Handlers
    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        let pointInView = gesture.location(in: self)
        guard isPointInFocusAllowedZone(pointInView) else { return }
        let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: pointInView)

        let accepted = onTapToFocus?(devicePoint) ?? false
        if accepted {
            isAEAFLockedState = false
            showFocusReticle(at: pointInView, locked: false)
        } else if isAEAFLockedState {
            isAEAFLockedState = false
            clearFocusReticle(animated: true)
        }
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let pointInView = gesture.location(in: self)
        guard isPointInFocusAllowedZone(pointInView) else { return }
        let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: pointInView)

        let locked = onLongPressToLock?(devicePoint) ?? false
        guard locked else { return }

        isAEAFLockedState = true
        if !isRecording {
            // Iron Rule #8: standby-only haptic, NEVER vibrate while recording
            let gen = UIImpactFeedbackGenerator(style: .medium)
            gen.impactOccurred()
        }
        showFocusReticle(at: pointInView, locked: true)
    }

    @objc private func handleEVPan(_ gesture: UIPanGestureRecognizer) {
        guard activeFocusContainer != nil else { return }
        switch gesture.state {
        case .began:
            isEVAdjustActive = true
            evDragStartBias = currentEVBias
            fadeWorkItem?.cancel()
            activeFocusContainer?.alpha = 1.0
            evValueLabel?.isHidden = false
        case .changed:
            let translationY = gesture.translation(in: self).y
            // Dragging UP increases brightness (+EV); dragging DOWN decreases (-EV)
            let deltaEV = Float(-translationY / 85.0)
            let raw = min(max(evDragStartBias + deltaEV, -2.0), 2.0)
            let stepped = (raw * 10.0).rounded() / 10.0
            if abs(stepped - currentEVBias) >= 0.05 {
                currentEVBias = stepped
                updateEVSliderVisual(ev: stepped)
                onAdjustEV?(stepped)
            }
        case .ended, .cancelled, .failed:
            isEVAdjustActive = false
            scheduleReticleFadeIfUnlocked()
        default:
            break
        }
    }

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard isRearLens else { return }
        switch gesture.state {
        case .began:
            if let hardwareZoom = onQueryCurrentZoom?(), hardwareZoom >= 1.0 {
                trackedZoomFactor = hardwareZoom
            }
            pinchBaseZoomFactor = trackedZoomFactor
        case .changed:
            let nextZoom = min(max(pinchBaseZoomFactor * gesture.scale, 1.0), 10.0)
            trackedZoomFactor = nextZoom
            onPinchZoom?(nextZoom)
        default:
            break
        }
    }

    // MARK: - UIGestureRecognizerDelegate
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UITapGestureRecognizer || gestureRecognizer is UILongPressGestureRecognizer {
            let point = gestureRecognizer.location(in: self)
            return isPointInFocusAllowedZone(point)
        }
        if let pan = gestureRecognizer as? UIPanGestureRecognizer {
            guard activeFocusContainer != nil else { return false }
            let vel = pan.velocity(in: self)
            return abs(vel.y) > abs(vel.x) * 1.15
        }
        if gestureRecognizer is UIPinchGestureRecognizer {
            return isRearLens
        }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    // MARK: - Focus Reticle & Live EV Slider UI
    private func showFocusReticle(at point: CGPoint, locked: Bool) {
        clearFocusReticle(animated: false)

        let boxSize: CGFloat = locked ? 78 : 72
        let sliderWidth: CGFloat = 34
        let containerWidth = boxSize + sliderWidth + 12
        let containerHeight = max(boxSize + 28, 124)

        let container = UIView(frame: CGRect(x: 0, y: 0, width: containerWidth, height: containerHeight))
        // Place EV slider on left side if tap is near right edge of screen
        let placeSliderOnLeft = (point.x > bounds.width - 96)
        let boxCenterX = placeSliderOnLeft ? (sliderWidth + 12 + boxSize / 2.0) : (boxSize / 2.0)
        let boxCenterY = containerHeight / 2.0

        container.center = CGPoint(
            x: point.x - (boxCenterX - containerWidth / 2.0),
            y: point.y
        )
        container.isUserInteractionEnabled = false

        // Outer yellow focus square
        let box = UIView(frame: CGRect(x: 0, y: 0, width: boxSize, height: boxSize))
        box.center = CGPoint(x: boxCenterX, y: boxCenterY)
        box.layer.borderColor = UIColor.systemYellow.cgColor
        box.layer.borderWidth = locked ? 2.0 : 1.7
        box.layer.cornerRadius = 8
        container.addSubview(box)

        if locked {
            // Crisp inner frame for AE/AF lock visual distinction
            let innerBox = UIView(frame: box.bounds.insetBy(dx: 5, dy: 5))
            innerBox.layer.borderColor = UIColor.systemYellow.withAlphaComponent(0.75).cgColor
            innerBox.layer.borderWidth = 1.2
            innerBox.layer.cornerRadius = 5
            box.addSubview(innerBox)

            let lockLabel = UILabel()
            lockLabel.text = " AE/AF 锁定 "
            lockLabel.font = .systemFont(ofSize: 10, weight: .bold)
            lockLabel.textColor = .black
            lockLabel.backgroundColor = .systemYellow
            lockLabel.layer.cornerRadius = 6
            lockLabel.clipsToBounds = true
            lockLabel.sizeToFit()
            lockLabel.frame = CGRect(
                x: boxCenterX - (lockLabel.bounds.width + 6) / 2.0,
                y: box.frame.minY - 22,
                width: lockLabel.bounds.width + 6,
                height: 17
            )
            lockLabel.textAlignment = .center
            container.addSubview(lockLabel)
        }

        // Vertical EV Sun Slider Track beside the focus reticle
        let sliderX = placeSliderOnLeft ? (sliderWidth / 2.0) : (box.frame.maxX + 16)
        let trackHeight: CGFloat = 96
        let track = UIView(frame: CGRect(x: sliderX - 1, y: boxCenterY - trackHeight / 2.0, width: 2, height: trackHeight))
        track.backgroundColor = UIColor.systemYellow.withAlphaComponent(0.42)
        track.layer.cornerRadius = 1
        container.addSubview(track)
        self.evSliderTrackView = track

        let sunIcon = UIImageView(image: UIImage(systemName: "sun.max.fill"))
        sunIcon.tintColor = .systemYellow
        sunIcon.contentMode = .scaleAspectFit
        sunIcon.frame = CGRect(x: 0, y: 0, width: 18, height: 18)
        container.addSubview(sunIcon)
        self.evSunThumbView = sunIcon

        let evLabel = UILabel()
        evLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        evLabel.textColor = .systemYellow
        evLabel.backgroundColor = UIColor.black.withAlphaComponent(0.62)
        evLabel.layer.cornerRadius = 5
        evLabel.clipsToBounds = true
        evLabel.textAlignment = .center
        evLabel.frame = CGRect(x: sliderX - 24, y: track.frame.maxY + 4, width: 48, height: 16)
        evLabel.isHidden = (abs(currentEVBias) < 0.05)
        container.addSubview(evLabel)
        self.evValueLabel = evLabel

        addSubview(container)
        self.activeFocusContainer = container
        updateEVSliderVisual(ev: currentEVBias)

        // Snappy spring-in animation
        container.transform = CGAffineTransform(scaleX: locked ? 1.32 : 1.22, y: locked ? 1.32 : 1.22)
        container.alpha = 0
        UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut]) {
            container.alpha = 1
            container.transform = .identity
        }

        scheduleReticleFadeIfUnlocked()
    }

    private func updateEVSliderVisual(ev: Float) {
        guard let track = evSliderTrackView, let sun = evSunThumbView else { return }
        let normalized = CGFloat((2.0 - min(max(ev, -2.0), 2.0)) / 4.0) // +2.0 -> top (0), -2.0 -> bottom (1)
        let y = track.frame.minY + normalized * track.frame.height
        sun.center = CGPoint(x: track.center.x, y: y)
        evValueLabel?.text = String(format: "%+.1f", ev)
        if abs(ev) >= 0.05 {
            evValueLabel?.isHidden = false
        }
    }

    private func scheduleReticleFadeIfUnlocked() {
        fadeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isEVAdjustActive else { return }
            if self.isAEAFLockedState {
                // Keep subtle locked reticle visible so user knows AE/AF lock is active
                UIView.animate(withDuration: 0.25) {
                    self.activeFocusContainer?.alpha = 0.45
                }
            } else {
                self.clearFocusReticle(animated: true)
            }
        }
        fadeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: item)
    }

    private func clearFocusReticle(animated: Bool) {
        fadeWorkItem?.cancel()
        fadeWorkItem = nil
        guard let existing = activeFocusContainer else { return }
        activeFocusContainer = nil
        evSliderTrackView = nil
        evSunThumbView = nil
        evValueLabel = nil

        if animated {
            UIView.animate(withDuration: 0.22, animations: {
                existing.alpha = 0
            }) { _ in
                existing.removeFromSuperview()
            }
        } else {
            existing.removeFromSuperview()
        }
    }
}
