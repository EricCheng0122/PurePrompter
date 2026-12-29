import SwiftUI
import AVFoundation
import UIKit

/// Native 4K camera preview with professional touch gestures:
/// - Tap: Focus & Expose (only renders reticle when hardware actually accepts the point — zero fake feedback)
/// - Long Press (0.45s): Lock AE/AF with double-box reticle & standby-only haptic (never vibrates while recording)
/// - Vertical Pan after Focus: Live EV exposure bias slider next to focus reticle (disabled when 50Hz + ISO locked)
/// - Two-Finger Pinch (rear lenses): Smooth hardware zoom aligned to active device zoom cap
struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    let isSessionRunning: Bool
    let isRecording: Bool
    let isRearLens: Bool
    let isAEAFLocked: Bool
    let isEVAdjustDisabled: Bool
    let isInteractionDisabled: Bool
    let bottomExclusionHeight: CGFloat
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
        // WYSIWYG framing: match exact recorded 9:16 video aspect without 19.5:9 side cropping
        view.previewLayer.videoGravity = .resizeAspect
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
        view.isEVAdjustDisabled = isEVAdjustDisabled
        view.isInteractionDisabled = isInteractionDisabled
        view.bottomExclusionHeight = bottomExclusionHeight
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
    private enum Constants {
        static let longPressDuration: TimeInterval = 0.45
        static let longPressAllowableMovement: CGFloat = 14
        static let evPointsPerStop: CGFloat = 85.0
        static let evMinBias: Float = -2.0
        static let evMaxBias: Float = 2.0
        static let evStepThreshold: Float = 0.05
        static let defaultMaxZoomFactor: CGFloat = 12.0
        static let panVerticalDominanceRatio: CGFloat = 1.15
        static let reticleFadeDelaySeconds: TimeInterval = 1.9
        static let lockedBoxSize: CGFloat = 74
        static let unlockedBoxSize: CGFloat = 68
        static let tickLength: CGFloat = 5.5
        static let tickThickness: CGFloat = 1.5
        static let evSliderWidth: CGFloat = 34
        static let evSliderGap: CGFloat = 12
        static let evTrackHeight: CGFloat = 92
        static let rightEdgeFlipMargin: CGFloat = 96
        static let edgeClampMargin: CGFloat = 6
        static let cameraYellow = UIColor(red: 1.0, green: 214.0 / 255.0, blue: 10.0 / 255.0, alpha: 1.0)
    }

    var isRecording: Bool = false
    var isRearLens: Bool = false
    var isEVAdjustDisabled: Bool = false
    var isInteractionDisabled: Bool = false
    var bottomExclusionHeight: CGFloat = CameraPreviewLayout.minStandbyBottomExclusion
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
    private var pinchMaxZoomFactor: CGFloat = Constants.defaultMaxZoomFactor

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
        longPress.minimumPressDuration = Constants.longPressDuration
        longPress.allowableMovement = Constants.longPressAllowableMovement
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

    deinit {
        fadeWorkItem?.cancel()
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

    // MARK: - Focus Safe-Zone Guard (Iron Rule #11: >= 184pt standby / >= 136pt recording in screen coordinates)
    private var effectiveScreenBottomExclusion: CGFloat {
        let winSafeBottom = window?.safeAreaInsets.bottom ?? safeAreaInsets.bottom
        let minFloor = isRecording
            ? CameraPreviewLayout.minRecordingBottomExclusion
            : CameraPreviewLayout.minStandbyBottomExclusion
        return winSafeBottom + max(bottomExclusionHeight, minFloor)
    }

    private var localMaxFocusY: CGFloat {
        if let win = window {
            let screenAllowedMaxY = win.bounds.height - effectiveScreenBottomExclusion
            let converted = convert(CGPoint(x: 0, y: screenAllowedMaxY), from: win)
            return min(bounds.height - 8, converted.y)
        }
        return bounds.height - effectiveScreenBottomExclusion
    }

    private var localMinFocusY: CGFloat {
        if let win = window {
            let screenAllowedMinY = win.safeAreaInsets.top + CameraPreviewLayout.topExclusionOffset
            let converted = convert(CGPoint(x: 0, y: screenAllowedMinY), from: win)
            return max(6, converted.y)
        }
        return safeAreaInsets.top + CameraPreviewLayout.topExclusionOffset
    }

    private func isPointInFocusAllowedZone(_ point: CGPoint) -> Bool {
        guard !isInteractionDisabled else { return false }
        guard point.y > localMinFocusY && point.y < localMaxFocusY else {
            return false
        }
        // Guard against tapping inside top/bottom letterbox bars when using .resizeAspect
        let videoRect = previewLayer.layerRectConverted(
            fromMetadataOutputRect: CGRect(x: 0, y: 0, width: 1, height: 1)
        )
        if videoRect.width > 1.0 && videoRect.height > 1.0 {
            return videoRect.contains(point)
        }
        return true
    }

    private func resolveHardwareMaxZoomFactor() -> CGFloat {
        guard let inputs = previewLayer.session?.inputs else {
            return Constants.defaultMaxZoomFactor
        }
        for input in inputs {
            if let deviceInput = input as? AVCaptureDeviceInput,
               deviceInput.device.hasMediaType(.video) {
                return max(1.0, min(deviceInput.device.maxAvailableVideoZoomFactor, Constants.defaultMaxZoomFactor))
            }
        }
        return Constants.defaultMaxZoomFactor
    }

    // MARK: - Gesture Handlers
    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, !isInteractionDisabled else { return }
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
        guard gesture.state == .began, !isInteractionDisabled else { return }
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
        guard activeFocusContainer != nil, !isEVAdjustDisabled, !isInteractionDisabled else { return }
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
            let deltaEV = Float(-translationY / Constants.evPointsPerStop)
            let raw = min(max(evDragStartBias + deltaEV, Constants.evMinBias), Constants.evMaxBias)
            let stepped = (raw * 10.0).rounded() / 10.0
            if abs(stepped - currentEVBias) >= Constants.evStepThreshold {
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
        guard isRearLens, !isInteractionDisabled else { return }
        switch gesture.state {
        case .began:
            pinchMaxZoomFactor = resolveHardwareMaxZoomFactor()
            if let hardwareZoom = onQueryCurrentZoom?(), hardwareZoom >= 1.0 {
                trackedZoomFactor = hardwareZoom
            }
            pinchBaseZoomFactor = trackedZoomFactor
        case .changed:
            let nextZoom = min(max(pinchBaseZoomFactor * gesture.scale, 1.0), pinchMaxZoomFactor)
            trackedZoomFactor = nextZoom
            onPinchZoom?(nextZoom)
        default:
            break
        }
    }

    // MARK: - UIGestureRecognizerDelegate
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard !isInteractionDisabled else { return false }
        if gestureRecognizer is UITapGestureRecognizer || gestureRecognizer is UILongPressGestureRecognizer {
            let point = gestureRecognizer.location(in: self)
            return isPointInFocusAllowedZone(point)
        }
        if let pan = gestureRecognizer as? UIPanGestureRecognizer {
            guard activeFocusContainer != nil, !isEVAdjustDisabled else { return false }
            let vel = pan.velocity(in: self)
            return abs(vel.y) > abs(vel.x) * Constants.panVerticalDominanceRatio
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

        let boxSize: CGFloat = locked ? Constants.lockedBoxSize : Constants.unlockedBoxSize
        let sliderWidth = Constants.evSliderWidth
        let containerWidth = boxSize + sliderWidth + Constants.evSliderGap
        let containerHeight = max(boxSize + 56, 152)

        let container = UIView(frame: CGRect(x: 0, y: 0, width: containerWidth, height: containerHeight))
        // Place EV slider on left side if tap is near right edge of screen
        let placeSliderOnLeft = (point.x > bounds.width - Constants.rightEdgeFlipMargin)
        let boxCenterX = placeSliderOnLeft ? (sliderWidth + Constants.evSliderGap + boxSize / 2.0) : (boxSize / 2.0)
        let boxCenterY = containerHeight / 2.0

        let desiredCenterX = point.x - (boxCenterX - containerWidth / 2.0)
        let halfW = containerWidth / 2.0
        let halfH = containerHeight / 2.0
        let minX = halfW + Constants.edgeClampMargin
        let maxX = max(minX, bounds.width - halfW - Constants.edgeClampMargin)
        let minY = max(halfH * 0.48, localMinFocusY + 18)
        let maxY = max(minY, localMaxFocusY - halfH * 0.35)

        container.center = CGPoint(
            x: min(max(desiredCenterX, minX), maxX),
            y: min(max(point.y, minY), maxY)
        )
        container.isUserInteractionEnabled = false

        // UI-06: Apple Native Optical Focus Reticle (#FFD60A crisp micro-corner frame + 4 inner crosshair ticks)
        let box = UIView(frame: CGRect(x: 0, y: 0, width: boxSize, height: boxSize))
        box.center = CGPoint(x: boxCenterX, y: boxCenterY)
        box.layer.borderColor = Constants.cameraYellow.cgColor
        box.layer.borderWidth = locked ? 1.9 : 1.5
        box.layer.cornerRadius = 2.5
        container.addSubview(box)

        // 4 inward precision optical ticks at edge midpoints
        let tLen = Constants.tickLength
        let tThick = Constants.tickThickness
        let tickFrames = [
            CGRect(x: (boxSize - tThick) * 0.5, y: 0, width: tThick, height: tLen),
            CGRect(x: (boxSize - tThick) * 0.5, y: boxSize - tLen, width: tThick, height: tLen),
            CGRect(x: 0, y: (boxSize - tThick) * 0.5, width: tLen, height: tThick),
            CGRect(x: boxSize - tLen, y: (boxSize - tThick) * 0.5, width: tLen, height: tThick)
        ]
        for tf in tickFrames {
            let tick = UIView(frame: tf)
            tick.backgroundColor = Constants.cameraYellow
            box.addSubview(tick)
        }

        if locked {
            // Crisp inner frame for AE/AF lock visual distinction
            let innerBox = UIView(frame: box.bounds.insetBy(dx: 4.5, dy: 4.5))
            innerBox.layer.borderColor = Constants.cameraYellow.withAlphaComponent(0.78).cgColor
            innerBox.layer.borderWidth = 1.1
            innerBox.layer.cornerRadius = 1.5
            box.addSubview(innerBox)

            let lockLabel = UILabel()
            lockLabel.text = " AE/AF 锁定 "
            lockLabel.font = .systemFont(ofSize: 10, weight: .heavy)
            lockLabel.textColor = .black
            lockLabel.backgroundColor = Constants.cameraYellow
            lockLabel.layer.cornerRadius = 4.5
            lockLabel.clipsToBounds = true
            lockLabel.sizeToFit()
            lockLabel.frame = CGRect(
                x: boxCenterX - (lockLabel.bounds.width + 8) / 2.0,
                y: box.frame.minY - 22,
                width: lockLabel.bounds.width + 8,
                height: 17
            )
            lockLabel.textAlignment = .center
            container.addSubview(lockLabel)
        }

        // Vertical EV Sun Slider Track beside the focus reticle (hidden when EV is disabled under locked ISO)
        if !isEVAdjustDisabled {
            let sliderX = placeSliderOnLeft ? (sliderWidth / 2.0) : (box.frame.maxX + 16)
            let trackHeight = Constants.evTrackHeight
            let track = UIView(frame: CGRect(x: sliderX - 0.8, y: boxCenterY - trackHeight / 2.0, width: 1.6, height: trackHeight))
            track.backgroundColor = Constants.cameraYellow.withAlphaComponent(0.42)
            track.layer.cornerRadius = 0.8
            container.addSubview(track)
            self.evSliderTrackView = track

            let sunIcon = UIImageView(image: UIImage(systemName: "sun.max.fill"))
            sunIcon.tintColor = Constants.cameraYellow
            sunIcon.contentMode = .scaleAspectFit
            sunIcon.frame = CGRect(x: 0, y: 0, width: 18, height: 18)
            container.addSubview(sunIcon)
            self.evSunThumbView = sunIcon

            let evLabel = UILabel()
            evLabel.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .bold)
            evLabel.textColor = Constants.cameraYellow
            evLabel.backgroundColor = UIColor.black.withAlphaComponent(0.68)
            evLabel.layer.cornerRadius = 4.5
            evLabel.clipsToBounds = true
            evLabel.textAlignment = .center
            evLabel.frame = CGRect(x: sliderX - 22, y: track.frame.maxY + 4, width: 44, height: 15)
            evLabel.isHidden = (abs(currentEVBias) < Constants.evStepThreshold)
            container.addSubview(evLabel)
            self.evValueLabel = evLabel
        }

        addSubview(container)
        self.activeFocusContainer = container
        updateEVSliderVisual(ev: currentEVBias)

        // Snappy Apple optical spring-in + subtle confirmation pulse
        container.transform = CGAffineTransform(scaleX: locked ? 1.28 : 1.22, y: locked ? 1.28 : 1.22)
        container.alpha = 0
        UIView.animate(
            withDuration: 0.22,
            delay: 0,
            usingSpringWithDamping: 0.76,
            initialSpringVelocity: 0.4,
            options: [.curveEaseOut]
        ) {
            container.alpha = 1
            container.transform = .identity
        }

        scheduleReticleFadeIfUnlocked()
    }

    private func updateEVSliderVisual(ev: Float) {
        guard let track = evSliderTrackView, let sun = evSunThumbView else { return }
        let clampedEV = min(max(ev, Constants.evMinBias), Constants.evMaxBias)
        let normalized = CGFloat((Constants.evMaxBias - clampedEV) / (Constants.evMaxBias - Constants.evMinBias))
        let y = track.frame.minY + normalized * track.frame.height
        sun.center = CGPoint(x: track.center.x, y: y)
        let sunScale = CGFloat(1.0 + clampedEV * 0.08)
        sun.transform = CGAffineTransform(scaleX: sunScale, y: sunScale)
        evValueLabel?.text = String(format: "%+.1f", clampedEV)
        if abs(clampedEV) >= Constants.evStepThreshold {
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
        DispatchQueue.main.asyncAfter(deadline: .now() + Constants.reticleFadeDelaySeconds, execute: item)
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
