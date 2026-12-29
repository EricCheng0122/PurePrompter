import Foundation
import AVFoundation
import os

/// Owns physical lens discovery, SDR format selection, video connection configuration,
/// and official iOS 17+ `AVCaptureDevice.RotationCoordinator` management (Iron Rules #3 & #6, PP-008).
final class CaptureSessionConfigurator {
    private let logger = Logger(subsystem: "com.pureprompter.camera", category: "SessionConfigurator")
    private let sessionQueue: DispatchQueue

    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var previewRotationObservation: NSKeyValueObservation?
    private var captureRotationObservation: NSKeyValueObservation?

    // Strictly accessed on sessionQueue
    private var portraitCaptureBaselineAngle: CGFloat?
    private var liveHorizonCaptureAngle: CGFloat = 0

    /// Provided by `CameraManager` so rotation/preview callbacks can query current portrait lock & stabilization settings.
    var isLockPortraitEnabled: (() -> Bool)?
    var currentSettingsSnapshot: (() -> CameraSettingsSnapshot)?
    var onApplyCaptureRotationRequested: (() -> Void)?

    init(sessionQueue: DispatchQueue) {
        self.sessionQueue = sessionQueue
    }

    deinit {
        previewRotationObservation?.invalidate()
        captureRotationObservation?.invalidate()
    }

    // MARK: - Lens Discovery & Physical Device Resolution
    func resolveDevice(for lens: CameraLensOption) -> AVCaptureDevice? {
        switch lens {
        case .front:
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
                ?? AVCaptureDevice.DiscoverySession(
                    deviceTypes: [.builtInWideAngleCamera, .builtInTrueDepthCamera],
                    mediaType: .video,
                    position: .front
                ).devices.first
        case .rearUltraWide:
            return AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        case .rearWide, .rearWide2x:
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .rearTelephoto:
            return AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back)
        }
    }

    func discoverAvailableLenses() -> [CameraLensOption] {
        var list: [CameraLensOption] = []
        if resolveDevice(for: .front) != nil { list.append(.front) }
        if resolveDevice(for: .rearUltraWide) != nil { list.append(.rearUltraWide) }
        if resolveDevice(for: .rearWide) != nil {
            list.append(.rearWide)
            list.append(.rearWide2x)
        }
        if resolveDevice(for: .rearTelephoto) != nil { list.append(.rearTelephoto) }
        return list.isEmpty ? [.front] : list
    }

    func detectPhysicalTelephotoZoom(completion: @escaping (_ label: String, _ baseFactor: CGFloat) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var detectedFactor: CGFloat?

            if let triple = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back) {
                let switchOvers = triple.virtualDeviceSwitchOverVideoZoomFactors
                if switchOvers.count >= 2 {
                    let wideFactor = CGFloat(truncating: switchOvers[0])
                    let teleFactor = CGFloat(truncating: switchOvers[1])
                    if wideFactor > 0.1 {
                        detectedFactor = teleFactor / wideFactor
                    }
                }
            } else if let dual = AVCaptureDevice.default(.builtInDualCamera, for: .video, position: .back),
                      let first = dual.virtualDeviceSwitchOverVideoZoomFactors.first {
                detectedFactor = CGFloat(truncating: first)
            }

            if detectedFactor == nil,
               let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
               let tele = AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back) {
                let wideFOV = Double(wide.activeFormat.videoFieldOfView)
                let teleFOV = Double(tele.activeFormat.videoFieldOfView)
                if wideFOV > 10 && teleFOV > 5 && wideFOV > teleFOV {
                    let ratio = tan((wideFOV * .pi / 180.0) / 2.0) / tan((teleFOV * .pi / 180.0) / 2.0)
                    detectedFactor = CGFloat(ratio)
                }
            }

            let resolvedFactor: CGFloat
            let label: String
            if let f = detectedFactor, f >= 1.5 && f <= 12.0 {
                resolvedFactor = (f * 10).rounded() / 10
                label = CameraLensOption.formatZoomLabel(resolvedFactor)
            } else {
                resolvedFactor = 4.0
                label = "4x"
            }

            DispatchQueue.main.async {
                completion(label, resolvedFactor)
            }
        }
    }

    func detectPhysicalTelephotoZoomLabel(completion: @escaping (String) -> Void) {
        detectPhysicalTelephotoZoom { label, _ in
            completion(label)
        }
    }

    // MARK: - Preview Layer & Official iOS 17+ RotationCoordinator (Iron Rule #3)
    func attachPreviewLayer(
        _ layer: AVCaptureVideoPreviewLayer,
        fetchCurrentDeviceOnSessionQueue: @escaping () -> AVCaptureDevice?
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.previewLayer === layer && self.rotationCoordinator != nil {
                return
            }
            self.previewLayer = layer
            self.sessionQueue.async { [weak self] in
                guard let self, let device = fetchCurrentDeviceOnSessionQueue() else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, let currentLayer = self.previewLayer else { return }
                    self.setupRotationCoordinatorOnMain(device: device, previewLayer: currentLayer)
                }
            }
        }
    }

    func rebuildRotationCoordinatorIfLayerAttached(for device: AVCaptureDevice) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let layer = self.previewLayer else { return }
            self.setupRotationCoordinatorOnMain(device: device, previewLayer: layer)
        }
    }

    func resetPortraitBaselineOnSessionQueue() {
        portraitCaptureBaselineAngle = nil
    }

    func resolvedCaptureRotationAngleOnSessionQueue(lockPortrait: Bool) -> CGFloat {
        if lockPortrait, let baseline = portraitCaptureBaselineAngle {
            return baseline
        }
        return liveHorizonCaptureAngle
    }

    func applyCaptureRotationAngleOnSessionQueue(
        videoDataOutput: AVCaptureVideoDataOutput,
        isRecording: Bool,
        lockPortrait: Bool
    ) {
        guard !isRecording,
              let conn = videoDataOutput.connection(with: .video) else { return }
        let angle = resolvedCaptureRotationAngleOnSessionQueue(lockPortrait: lockPortrait)
        if conn.videoRotationAngle != angle && conn.isVideoRotationAngleSupported(angle) {
            conn.videoRotationAngle = angle
        }
    }

    private func setupRotationCoordinatorOnMain(device: AVCaptureDevice, previewLayer: AVCaptureVideoPreviewLayer) {
        previewRotationObservation?.invalidate()
        captureRotationObservation?.invalidate()

        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        self.rotationCoordinator = coordinator
        let shouldMirrorPreview = (device.position == .front)

        let applyPreviewAngle: (CGFloat) -> Void = { [weak previewLayer] angle in
            guard let connection = previewLayer?.connection else { return }
            if connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = shouldMirrorPreview
            }
        }

        let initialPortraitBaseline = coordinator.videoRotationAngleForHorizonLevelPreview
        let initialHorizonCapture = coordinator.videoRotationAngleForHorizonLevelCapture
        applyPreviewAngle(initialPortraitBaseline)
        if let snapshot = currentSettingsSnapshot?() {
            applyPreviewStabilizationOnMain(device: device, snapshot: snapshot)
        }

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.portraitCaptureBaselineAngle = initialPortraitBaseline
            self.liveHorizonCaptureAngle = initialHorizonCapture
            self.onApplyCaptureRotationRequested?()
        }

        previewRotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] _, change in
            guard let self, let angle = change.newValue else { return }
            DispatchQueue.main.async {
                applyPreviewAngle(angle)
            }
            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                self.portraitCaptureBaselineAngle = angle
                if self.isLockPortraitEnabled?() == true {
                    self.onApplyCaptureRotationRequested?()
                }
            }
        }

        captureRotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { [weak self] _, change in
            guard let self, let angle = change.newValue else { return }
            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                self.liveHorizonCaptureAngle = angle
                if self.isLockPortraitEnabled?() == false {
                    self.onApplyCaptureRotationRequested?()
                }
            }
        }
    }

    // MARK: - SDR Format Selection (Supports 25/30/50/60fps + Safe Fallback)
    func configureBestSDRFormatInsideConfiguration(
        session: AVCaptureSession,
        device: AVCaptureDevice,
        targetPreset: VideoFrameRate,
        zoomFactor: CGFloat = 1.0,
        withLockedDevice: (AVCaptureDevice, String, (AVCaptureDevice) -> Void) -> Bool
    ) -> (actualFPS: Int, resolutionLabel: String) {
        let desiredFPS = Double(targetPreset.actualFPS)
        let targetW = targetPreset.targetWidth
        let targetH = targetPreset.targetHeight

        func findMatchingFormats(fps: Double, exactDimensionsOnly: Bool) -> [AVCaptureDevice.Format] {
            device.formats.filter { format in
                guard format.mediaType == .video else { return false }
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                guard dims.width > 0 && dims.height > 0 else { return false }
                let aspect = Double(dims.width) / Double(dims.height)
                guard abs(aspect - (16.0 / 9.0)) < 0.05 else { return false }
                if exactDimensionsOnly && (dims.width != targetW || dims.height != targetH) {
                    return false
                }
                return format.videoSupportedFrameRateRanges.contains {
                    $0.minFrameRate <= fps && fps <= $0.maxFrameRate
                }
            }
        }

        func score(_ format: AVCaptureDevice.Format) -> Int {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            var pts = 0
            if dims.width == targetW && dims.height == targetH {
                pts += 40_000
            } else if dims.width == 3840 && dims.height == 2160 {
                pts += 20_000
            } else if dims.width == 1920 && dims.height == 1080 {
                pts += 12_000
            } else {
                pts += Int(dims.width)
            }
            pts += Int(format.videoFieldOfView * 100.0)
            if subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
                pts += 4_000
            } else if subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
                pts += 2_000
            }
            // CODE-07: Prioritize hardware Phase Detection Auto-Focus (PDAF) & binned high-sensitivity formats
            // so close-up product pouch / bottle shots snap focus immediately without hunting.
            if format.autoFocusSystem == .phaseDetection {
                pts += 2_500
            } else if format.autoFocusSystem == .contrastDetection {
                pts += 600
            }
            if format.isVideoBinned {
                pts += 300
            }
            if !format.isVideoHDRSupported {
                pts += 500
            }
            return pts
        }

        var chosenFormat: AVCaptureDevice.Format?
        var chosenFPS: Double = desiredFPS

        let exactFPSFormats = findMatchingFormats(fps: desiredFPS, exactDimensionsOnly: false)
        if let best = exactFPSFormats.max(by: { score($0) < score($1) }) {
            chosenFormat = best
            chosenFPS = desiredFPS
        } else if desiredFPS > 30.0 {
            let fallback30 = findMatchingFormats(fps: 30.0, exactDimensionsOnly: false)
            if let best30 = fallback30.max(by: { score($0) < score($1) }) {
                chosenFormat = best30
                chosenFPS = 30.0
            }
        }

        if let chosenFormat {
            let dims = CMVideoFormatDescriptionGetDimensions(chosenFormat.formatDescription)
            session.sessionPreset = .inputPriority
            let applied = withLockedDevice(device, "configureBestSDRFormat.custom") { dev in
                dev.activeFormat = chosenFormat

                let rawDuration = CMTime(value: 1, timescale: Int32(chosenFPS))
                let frameDuration: CMTime
                if let matchedRange = chosenFormat.videoSupportedFrameRateRanges.first(where: { $0.minFrameRate <= chosenFPS && chosenFPS <= $0.maxFrameRate }) {
                    if CMTimeCompare(rawDuration, matchedRange.minFrameDuration) < 0 {
                        frameDuration = matchedRange.minFrameDuration
                    } else if CMTimeCompare(rawDuration, matchedRange.maxFrameDuration) > 0 {
                        frameDuration = matchedRange.maxFrameDuration
                    } else {
                        frameDuration = rawDuration
                    }
                } else {
                    frameDuration = rawDuration
                }
                dev.activeVideoMinFrameDuration = frameDuration
                dev.activeVideoMaxFrameDuration = frameDuration

                dev.automaticallyAdjustsVideoHDREnabled = false
                if chosenFormat.isVideoHDRSupported {
                    dev.isVideoHDREnabled = false
                }

                dev.isSubjectAreaChangeMonitoringEnabled = true
                if dev.isFocusModeSupported(.continuousAutoFocus) {
                    dev.focusMode = .continuousAutoFocus
                }
                if dev.isSmoothAutoFocusSupported {
                    dev.isSmoothAutoFocusEnabled = true
                }
                let clampedZoom = min(max(zoomFactor, dev.minAvailableVideoZoomFactor), dev.maxAvailableVideoZoomFactor)
                dev.videoZoomFactor = clampedZoom
            }

            if applied {
                let resTag = dims.width >= 3840 ? "4K" : "\(dims.height)P"
                return (Int(chosenFPS), "\(resTag) \(Int(chosenFPS))P SDR")
            }
        }

        // Ultimate sessionPreset fallback (enforces HDR off, zoom, AF, and syncs actualFPS)
        if targetPreset.is4K && session.canSetSessionPreset(.hd4K3840x2160) {
            session.sessionPreset = .hd4K3840x2160
        } else if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
        } else {
            session.sessionPreset = .high
        }

        var actualFPS = 30
        _ = withLockedDevice(device, "configureBestSDRFormat.fallback") { dev in
            dev.automaticallyAdjustsVideoHDREnabled = false
            if dev.activeFormat.isVideoHDRSupported {
                dev.isVideoHDREnabled = false
            }
            if let bestRange = dev.activeFormat.videoSupportedFrameRateRanges.first(where: { $0.minFrameRate <= desiredFPS && desiredFPS <= $0.maxFrameRate }) {
                let dur = CMTime(value: 1, timescale: Int32(min(desiredFPS, bestRange.maxFrameRate)))
                dev.activeVideoMinFrameDuration = dur
                dev.activeVideoMaxFrameDuration = dur
                actualFPS = Int(min(desiredFPS, bestRange.maxFrameRate))
            } else if let maxRange = dev.activeFormat.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
                let capped = min(desiredFPS, maxRange.maxFrameRate)
                let dur = CMTime(value: 1, timescale: max(1, Int32(capped.rounded())))
                dev.activeVideoMinFrameDuration = dur
                dev.activeVideoMaxFrameDuration = dur
                actualFPS = max(1, Int(capped.rounded()))
            }
            if dev.isFocusModeSupported(.continuousAutoFocus) {
                dev.focusMode = .continuousAutoFocus
            }
            let clampedZoom = min(max(zoomFactor, dev.minAvailableVideoZoomFactor), dev.maxAvailableVideoZoomFactor)
            dev.videoZoomFactor = clampedZoom
        }

        let fallbackDims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let fallbackResTag = fallbackDims.width >= 3840 ? "4K" : (fallbackDims.height > 0 ? "\(fallbackDims.height)P" : "HD")
        return (actualFPS, "\(fallbackResTag) \(actualFPS)P SDR")
    }

    /// Pure stabilization mode resolver shared by BOTH `videoDataOutput` and `previewLayer` connections
    /// so preview FOV/cropping matches recorded output across front/rear lenses and stabilization presets.
    static func resolvedStabilizationMode(
        isFrontCamera: Bool,
        frontVideoStabilization: Bool,
        rearStabilization: RearStabilizationMode,
        supportsCinematicExtended: Bool,
        supportsCinematic: Bool
    ) -> AVCaptureVideoStabilizationMode {
        if isFrontCamera {
            return frontVideoStabilization ? .standard : .off
        }
        switch rearStabilization {
        case .off:
            return .off
        case .standard:
            return .standard
        case .cinematicExtended:
            if supportsCinematicExtended {
                return .cinematicExtended
            } else if supportsCinematic {
                return .cinematic
            } else {
                return .standard
            }
        }
    }

    static func resolvedStabilizationMode(
        for device: AVCaptureDevice,
        snapshot: CameraSettingsSnapshot
    ) -> AVCaptureVideoStabilizationMode {
        resolvedStabilizationMode(
            isFrontCamera: device.position == .front,
            frontVideoStabilization: snapshot.frontVideoStabilization,
            rearStabilization: snapshot.rearStabilization,
            supportsCinematicExtended: device.activeFormat.isVideoStabilizationModeSupported(.cinematicExtended),
            supportsCinematic: device.activeFormat.isVideoStabilizationModeSupported(.cinematic)
        )
    }

    /// Applies the exact same stabilization policy to `previewLayer.connection` on the main thread when supported.
    func applyPreviewStabilizationOnMain(
        device: AVCaptureDevice,
        snapshot: CameraSettingsSnapshot
    ) {
        let desiredStab = Self.resolvedStabilizationMode(for: device, snapshot: snapshot)
        let apply = { [weak self] in
            guard let connection = self?.previewLayer?.connection,
                  connection.isVideoStabilizationSupported else { return }
            if connection.preferredVideoStabilizationMode != desiredStab {
                connection.preferredVideoStabilizationMode = desiredStab
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    func configureVideoDataConnection(
        videoDataOutput: AVCaptureVideoDataOutput,
        device: AVCaptureDevice,
        snapshot: CameraSettingsSnapshot
    ) {
        guard let videoConnection = videoDataOutput.connection(with: .video) else { return }

        let targetAngle = resolvedCaptureRotationAngleOnSessionQueue(lockPortrait: snapshot.lockPortraitOrientation)
        if videoConnection.videoRotationAngle != targetAngle,
           videoConnection.isVideoRotationAngleSupported(targetAngle) {
            videoConnection.videoRotationAngle = targetAngle
        }

        // Iron Rule #6: rear camera recording & preview MUST NEVER be mirrored
        let isFrontCamera = (device.position == .front)
        let desiredMirror = isFrontCamera ? snapshot.mirrorRecordedVideo : false
        if videoConnection.isVideoMirroringSupported {
            if videoConnection.automaticallyAdjustsVideoMirroring {
                videoConnection.automaticallyAdjustsVideoMirroring = false
            }
            if videoConnection.isVideoMirrored != desiredMirror {
                videoConnection.isVideoMirrored = desiredMirror
            }
        }

        let desiredStab = Self.resolvedStabilizationMode(for: device, snapshot: snapshot)
        if videoConnection.isVideoStabilizationSupported {
            if videoConnection.preferredVideoStabilizationMode != desiredStab {
                videoConnection.preferredVideoStabilizationMode = desiredStab
            }
        }

        // Keep preview connection stabilization/crop aligned with recording connection
        applyPreviewStabilizationOnMain(device: device, snapshot: snapshot)
    }
}
