import Foundation
import AVFoundation
import UIKit
import os

final class CameraManager: NSObject, ObservableObject {
    private let logger = Logger(subsystem: "com.pureprompter.camera", category: "Camera")

    // MARK: - Capture Session
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.pureprompter.camera.session")

    private var videoDevice: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private let movieOutput = AVCaptureMovieFileOutput()
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var previewRotationObservation: NSKeyValueObservation?
    private var captureRotationObservation: NSKeyValueObservation?
    private var currentCaptureRotationAngle: CGFloat = 0

    // MARK: - Published Live State
    @Published var isSessionRunning = false
    @Published var isRecording = false
    @Published var recordingDuration: TimeInterval = 0
    @Published var permissionError: String?
    @Published var startupStatusText: String? = "等待激活前置相机..."
    @Published var videoAuthSummary: String = "未检测"
    @Published var audioAuthSummary: String = "未检测"
    @Published var detectedCameraSummary: String = "未检测"
    @Published var availableLenses: [CameraLensOption] = CameraLensOption.allCases
    @Published var activeResolutionLabel: String = "4K 60P SDR"
    @Published var activeShutterLabel: String = "1/100s"
    @Published var activeISOLabel: String = "AUTO"
    @Published var activeKelvinLabel: String = "自动"
    @Published var activeMicName: String = "iPhone 麦克风"
    @Published var isExternalMicConnected: Bool = false

    /// Normalized 0.0 ... 1.0 audio level for live meter bar
    @Published var audioLevelNormalized: Float = 0.0
    @Published var audioPeakNormalized: Float = 0.0
    @Published var isAudioClipping: Bool = false

    var onRecordingFinished: ((URL, TimeInterval) -> Void)?
    var onRecordingError: ((String) -> Void)?

    private var currentSettings: CameraSettings?
    private var recordingStartTime: Date?
    private var recordTimer: Timer?
    private var meteringTimer: Timer?
    private var autoISOTimer: DispatchSourceTimer?
    private var isConfigured = false
    private var isStarting = false

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSessionRuntimeError),
            name: .AVCaptureSessionRuntimeError,
            object: session
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSessionInterrupted),
            name: .AVCaptureSessionWasInterrupted,
            object: session
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSessionInterruptionEnded),
            name: .AVCaptureSessionInterruptionEnded,
            object: session
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        previewRotationObservation?.invalidate()
        captureRotationObservation?.invalidate()
        stopTimers()
    }

    // MARK: - Preview Layer & Official iOS 17+ RotationCoordinator (Fixes iPhone 17 18MP Front Sensor Orientation!)
    func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        DispatchQueue.main.async {
            if self.previewLayer === layer && self.rotationCoordinator != nil {
                return
            }
            self.previewLayer = layer
            if let device = self.videoDevice {
                self.setupRotationCoordinatorOnMain(device: device, previewLayer: layer)
            }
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

        applyPreviewAngle(coordinator.videoRotationAngleForHorizonLevelPreview)
        previewRotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { _, change in
            guard let angle = change.newValue else { return }
            DispatchQueue.main.async {
                applyPreviewAngle(angle)
            }
        }

        let initialCaptureAngle = coordinator.videoRotationAngleForHorizonLevelCapture
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.currentCaptureRotationAngle = initialCaptureAngle
            if !self.movieOutput.isRecording, let conn = self.movieOutput.connection(with: .video),
               conn.isVideoRotationAngleSupported(initialCaptureAngle) {
                conn.videoRotationAngle = initialCaptureAngle
            }
        }

        captureRotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { [weak self] _, change in
            guard let self, let angle = change.newValue else { return }
            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                self.currentCaptureRotationAngle = angle
                if !self.movieOutput.isRecording, let conn = self.movieOutput.connection(with: .video),
                   conn.isVideoRotationAngleSupported(angle) {
                    conn.videoRotationAngle = angle
                }
            }
        }
    }

    // MARK: - Lens Discovery & Physical Device Resolution
    private func resolveDevice(for lens: CameraLensOption) -> AVCaptureDevice? {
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

    private func discoverAvailableLenses() -> [CameraLensOption] {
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

    // MARK: - Diagnostics & Permission Helpers
    func refreshDiagnostics() {
        let vStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let aStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let lenses = discoverAvailableLenses()
        let activeLens = currentSettings?.selectedLens ?? .front
        let dev = resolveDevice(for: activeLens) ?? resolveDevice(for: .front)

        DispatchQueue.main.async {
            self.videoAuthSummary = Self.authLabel(vStatus)
            self.audioAuthSummary = Self.authLabel(aStatus)
            self.availableLenses = lenses
            self.detectedCameraSummary = dev?.localizedName ?? "未检测到摄像头"
        }
    }

    private static func authLabel(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "未询问(0)"
        case .restricted: return "受限制(1)"
        case .denied: return "已拒绝(2)"
        case .authorized: return "已允许(3)"
        @unknown default: return "未知(\(status.rawValue))"
        }
    }

    /// Directly starts AVCaptureSession so iOS cameracaptured triggers the native hardware permission prompt itself.
    func startSessionDirectly(with settings: CameraSettings) {
        self.currentSettings = settings
        refreshDiagnostics()

        DispatchQueue.main.async {
            self.permissionError = nil
            self.startupStatusText = "正在直连前置 4K 相机硬件..."
        }

        sessionQueue.async { [weak self] in
            guard let self else { return }
            let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            let includeAudio = (audioStatus == .authorized || audioStatus == .notDetermined)

            if !self.isConfigured {
                self.configureCaptureSession(settings: settings, includeAudio: includeAudio)
            }

            if !self.session.isRunning {
                self.logger.info("Direct start: calling session.startRunning()")
                self.session.startRunning()
            }

            let running = self.session.isRunning
            let hasVideoConn = self.movieOutput.connection(with: .video)?.isActive ?? false
            self.logger.info("Direct start result: running=\(running), videoConnActive=\(hasVideoConn)")
            self.refreshDiagnostics()

            DispatchQueue.main.async {
                self.isStarting = false
                self.isSessionRunning = running
                if running {
                    self.startupStatusText = nil
                    self.startMeteringTimer()
                    self.refreshAudioRouteInfo()
                } else {
                    self.startupStatusText = "直连启动失败（请检查系统相机权限）"
                }
            }

            if running {
                self.sessionQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self, self.session.isRunning, let latest = self.currentSettings else { return }
                    self.applyWhiteBalance(settings: latest)
                    self.applyExposure(settings: latest)
                }
            }
        }
    }

    // MARK: - Lifecycle & Sequential Permissions (No TCC Collision!)
    func start(with settings: CameraSettings, forcePrompt: Bool = false) {
        self.currentSettings = settings
        refreshDiagnostics()

        let vStatus = AVCaptureDevice.authorizationStatus(for: .video)
        if vStatus == .authorized {
            startSessionDirectly(with: settings)
            return
        }

        if vStatus == .denied || vStatus == .restricted {
            DispatchQueue.main.async {
                self.isStarting = false
                self.startupStatusText = nil
                self.permissionError = "相机权限已被拒绝，请在「设置 → 原感提词」中开启相机"
            }
            return
        }

        // If .notDetermined and not triggered by user tap, wait briefly or let user tap button cleanly
        if !forcePrompt {
            DispatchQueue.main.async {
                self.startupStatusText = "请点击下方按钮授权前置相机"
            }
            return
        }

        DispatchQueue.main.async {
            self.permissionError = nil
            self.startupStatusText = "正在向系统请求相机权限..."
        }

        AVCaptureDevice.requestAccess(for: .video) { [weak self] videoGranted in
            guard let self else { return }
            self.refreshDiagnostics()
            guard videoGranted else {
                DispatchQueue.main.async {
                    self.isStarting = false
                    self.startupStatusText = nil
                    self.permissionError = "未授权相机权限，请在「设置 → 原感提词」中开启相机"
                }
                return
            }

            let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            if audioStatus == .notDetermined {
                DispatchQueue.main.async {
                    self.startupStatusText = "正在向系统请求麦克风权限..."
                }
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                    guard let self else { return }
                    self.refreshDiagnostics()
                    self.startSessionDirectly(with: settings)
                }
            } else {
                self.startSessionDirectly(with: settings)
            }
        }
    }

    func stop() {
        stopTimers()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.stopAutoISOLoop()
            if self.session.isRunning {
                self.session.stopRunning()
            }
            DispatchQueue.main.async {
                self.isSessionRunning = false
                self.isStarting = false
            }
        }
    }

    @objc private func handleAudioRouteChange(_ notification: Notification) {
        refreshAudioRouteInfo()
    }

    @objc private func handleSessionRuntimeError(_ notification: Notification) {
        guard let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError else { return }
        logger.error("AVCaptureSession runtime error: \(error.localizedDescription)")
        DispatchQueue.main.async {
            self.startupStatusText = "相机异常：\(error.localizedDescription)"
        }
        sessionQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            if !self.session.isRunning {
                self.session.startRunning()
                DispatchQueue.main.async {
                    self.isSessionRunning = self.session.isRunning
                    if self.session.isRunning {
                        self.startupStatusText = nil
                    }
                }
            }
        }
    }

    @objc private func handleSessionInterrupted(_ notification: Notification) {
        DispatchQueue.main.async {
            self.startupStatusText = "相机被系统暂时中断..."
        }
    }

    @objc private func handleSessionInterruptionEnded(_ notification: Notification) {
        DispatchQueue.main.async {
            self.startupStatusText = nil
        }
    }

    func refreshAudioRouteInfo() {
        let route = AVAudioSession.sharedInstance().currentRoute
        if let input = route.inputs.first {
            let name = input.portName
            let isExternal = (input.portType != .builtInMic)
            DispatchQueue.main.async {
                self.activeMicName = isExternal ? name : "iPhone 麦克风"
                self.isExternalMicConnected = isExternal
            }
        }
    }

    // MARK: - Session Configuration
    private func configureCaptureSession(settings: CameraSettings, includeAudio: Bool) {
        session.beginConfiguration()
        session.automaticallyConfiguresApplicationAudioSession = true
        session.automaticallyConfiguresCaptureDeviceForWideColor = false

        let targetLens = settings.selectedLens
        guard let device = resolveDevice(for: targetLens) ?? resolveDevice(for: .front) else {
            session.commitConfiguration()
            logger.error("No camera device found for \(targetLens.rawValue)")
            DispatchQueue.main.async {
                self.permissionError = "未检测到可用摄像头"
                self.startupStatusText = nil
            }
            return
        }
        self.videoDevice = device
        logger.info("Using camera: \(device.localizedName) for \(targetLens.rawValue)")

        do {
            let vInput = try AVCaptureDeviceInput(device: device)
            if session.canAddInput(vInput) {
                session.addInput(vInput)
                self.videoInput = vInput
            } else {
                logger.error("session.canAddInput(videoInput) returned false")
            }
        } catch {
            session.commitConfiguration()
            logger.error("Video input error: \(error.localizedDescription)")
            DispatchQueue.main.async {
                self.permissionError = "相机初始化失败：\(error.localizedDescription)"
                self.startupStatusText = nil
            }
            return
        }

        if includeAudio,
           let audioDevice = AVCaptureDevice.default(for: .audio),
           let aInput = try? AVCaptureDeviceInput(device: audioDevice),
           session.canAddInput(aInput) {
            session.addInput(aInput)
            self.audioInput = aInput
        }

        if session.canAddOutput(movieOutput) {
            session.addOutput(movieOutput)
            movieOutput.movieFragmentInterval = .invalid
        } else {
            logger.error("session.canAddOutput(movieOutput) returned false")
        }

        configureBest4KSDRFormatInsideConfiguration(device: device, targetFPS: settings.frameRate, zoomFactor: targetLens.targetZoomFactor)
        configureMovieConnection(isFrontCamera: device.position == .front, mirrorRecordedVideo: settings.mirrorRecordedVideo)

        session.commitConfiguration()
        isConfigured = true
        logger.info("configureCaptureSession committed successfully")

        DispatchQueue.main.async { [weak self] in
            guard let self, let layer = self.previewLayer else { return }
            self.setupRotationCoordinatorOnMain(device: device, previewLayer: layer)
        }
    }

    // MARK: - Switch Physical Lens Smoothly (Front / 0.5x / 1x / 2x / 4x)
    func switchLens(to lens: CameraLensOption, settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, !self.movieOutput.isRecording else { return }
            guard let targetDevice = self.resolveDevice(for: lens) else { return }

            self.stopAutoISOLoop()

            let isSamePhysicalDevice = (self.videoDevice?.uniqueID == targetDevice.uniqueID)

            if isSamePhysicalDevice {
                // Fast path (e.g., 1x <-> 2x on the same 48MP Main Wide sensor)
                self.applyZoomFactor(lens.targetZoomFactor, to: targetDevice)
                if self.session.isRunning {
                    self.applyExposure(settings: settings)
                }
                return
            }

            do {
                let newInput = try AVCaptureDeviceInput(device: targetDevice)

                self.session.beginConfiguration()
                if let oldInput = self.videoInput {
                    self.session.removeInput(oldInput)
                }

                if self.session.canAddInput(newInput) {
                    self.session.addInput(newInput)
                    self.videoInput = newInput
                    self.videoDevice = targetDevice
                } else if let oldInput = self.videoInput, self.session.canAddInput(oldInput) {
                    self.session.addInput(oldInput)
                    self.session.commitConfiguration()
                    return
                }

                self.configureBest4KSDRFormatInsideConfiguration(
                    device: targetDevice,
                    targetFPS: settings.frameRate,
                    zoomFactor: lens.targetZoomFactor
                )
                self.configureMovieConnection(
                    isFrontCamera: targetDevice.position == .front,
                    mirrorRecordedVideo: settings.mirrorRecordedVideo
                )
                self.session.commitConfiguration()

                DispatchQueue.main.async { [weak self] in
                    guard let self, let layer = self.previewLayer else { return }
                    self.setupRotationCoordinatorOnMain(device: targetDevice, previewLayer: layer)
                }

                // Re-apply fixed white balance & 50Hz shutter after brief sensor settle
                self.sessionQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self, self.session.isRunning, let latest = self.currentSettings else { return }
                    self.applyWhiteBalance(settings: latest)
                    self.applyExposure(settings: latest)
                }
            } catch {
                self.logger.error("Failed to switch lens to \(lens.rawValue): \(error.localizedDescription)")
            }
        }
    }

    private func applyZoomFactor(_ zoom: CGFloat, to device: AVCaptureDevice) {
        let clamped = min(max(zoom, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = clamped
            device.unlockForConfiguration()
        } catch {}
    }

    // MARK: - Apply Pro Camera Settings (Split for Zero-Stutter Live Preview!)
    func applySettings(_ settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice, self.isConfigured else { return }

            if !self.movieOutput.isRecording {
                self.session.beginConfiguration()
                self.configureBest4KSDRFormatInsideConfiguration(
                    device: device,
                    targetFPS: settings.frameRate,
                    zoomFactor: settings.selectedLens.targetZoomFactor
                )
                self.configureMovieConnection(
                    isFrontCamera: device.position == .front,
                    mirrorRecordedVideo: settings.mirrorRecordedVideo
                )
                self.session.commitConfiguration()
            }

            if self.session.isRunning {
                self.applyWhiteBalance(settings: settings)
                self.applyExposure(settings: settings)
            }
        }
    }

    /// Zero-stutter live white balance update while dragging Kelvin/Tint sliders.
    func applyWhiteBalanceLive(_ settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.session.isRunning else { return }
            self.applyWhiteBalance(settings: settings)
        }
    }

    /// Zero-stutter live exposure / 50Hz anti-flicker / EV update while dragging sliders.
    func applyExposureLive(_ settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.session.isRunning else { return }
            self.applyExposure(settings: settings)
        }
    }

    /// Updates recorded video mirror flag without reconfiguring activeFormat.
    func applyMirrorSettingOnly(_ settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice, self.isConfigured, !self.movieOutput.isRecording else { return }
            self.configureMovieConnection(
                isFrontCamera: device.position == .front,
                mirrorRecordedVideo: settings.mirrorRecordedVideo
            )
        }
    }

    private func configureBest4KSDRFormatInsideConfiguration(device: AVCaptureDevice, targetFPS: VideoFrameRate, zoomFactor: CGFloat = 1.0) {
        let desiredFPS = Double(targetFPS.rawValue)

        let videoFormats = device.formats.filter { format in
            guard format.mediaType == .video else { return false }
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width > 0 && dims.height > 0 else { return false }
            let aspect = Double(dims.width) / Double(dims.height)
            let is16by9 = abs(aspect - (16.0 / 9.0)) < 0.05
            return is16by9 && format.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= desiredFPS && desiredFPS <= $0.maxFrameRate
            }
        }

        func score(_ format: AVCaptureDevice.Format) -> Int {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            var pts = 0
            if dims.width == 3840 && dims.height == 2160 {
                pts += 20_000
            } else if dims.width == 1920 && dims.height == 1080 {
                pts += 5_000
            } else {
                pts += Int(dims.width)
            }
            if subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
                pts += 4_000
            } else if subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
                pts += 3_500
            }
            if !format.isVideoHDRSupported {
                pts += 500
            }
            if format.isVideoStabilizationModeSupported(.standard) {
                pts += 200
            }
            return pts
        }

        if let chosenFormat = videoFormats.max(by: { score($0) < score($1) }) {
            let dims = CMVideoFormatDescriptionGetDimensions(chosenFormat.formatDescription)
            do {
                session.sessionPreset = .inputPriority
                try device.lockForConfiguration()
                device.activeFormat = chosenFormat

                let frameDuration = CMTime(value: 1, timescale: Int32(desiredFPS))
                device.activeVideoMinFrameDuration = frameDuration
                device.activeVideoMaxFrameDuration = frameDuration

                device.automaticallyAdjustsVideoHDREnabled = false
                if chosenFormat.isVideoHDRSupported {
                    device.isVideoHDREnabled = false
                }

                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if device.isSmoothAutoFocusSupported {
                    device.isSmoothAutoFocusEnabled = true
                }
                let clampedZoom = min(max(zoomFactor, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
                device.videoZoomFactor = clampedZoom
                device.unlockForConfiguration()

                let resTag = dims.width >= 3840 ? "4K" : "\(dims.height)P"
                logger.info("Selected format \(dims.width)x\(dims.height) @ \(Int(desiredFPS))fps SDR")
                DispatchQueue.main.async {
                    self.activeResolutionLabel = "\(resTag) \(Int(desiredFPS))P SDR"
                }
                return
            } catch {
                logger.error("Failed applying custom format: \(error.localizedDescription)")
            }
        }

        if session.canSetSessionPreset(.hd4K3840x2160) {
            session.sessionPreset = .hd4K3840x2160
            DispatchQueue.main.async { self.activeResolutionLabel = "4K SDR" }
        } else {
            session.sessionPreset = .high
            DispatchQueue.main.async { self.activeResolutionLabel = "HD SDR" }
        }
    }

    private func configureMovieConnection(isFrontCamera: Bool, mirrorRecordedVideo: Bool) {
        guard let videoConnection = movieOutput.connection(with: .video) else { return }

        if videoConnection.isVideoRotationAngleSupported(currentCaptureRotationAngle) {
            videoConnection.videoRotationAngle = currentCaptureRotationAngle
        }

        if videoConnection.isVideoMirroringSupported {
            videoConnection.automaticallyAdjustsVideoMirroring = false
            // Rear camera is NEVER mirrored; front camera follows user setting (default false = auto un-mirrored)
            videoConnection.isVideoMirrored = isFrontCamera ? mirrorRecordedVideo : false
        }

        if videoConnection.isVideoStabilizationSupported {
            videoConnection.preferredVideoStabilizationMode = .standard
        }

        if movieOutput.availableVideoCodecTypes.contains(.hevc) {
            movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: videoConnection)
        }
    }

    // MARK: - White Balance
    func lockCurrentWhiteBalance(into settings: CameraSettings) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            let gains = self.clampedGains(device.deviceWhiteBalanceGains, maxGain: device.maxWhiteBalanceGain)
            let tempTint = device.temperatureAndTintValues(for: gains)
            let roundedK = min(max((tempTint.temperature / 50).rounded() * 50, 3000), 7500)
            let roundedTint = min(max(tempTint.tint.rounded(), -50), 50)

            do {
                try device.lockForConfiguration()
                if device.isWhiteBalanceModeSupported(.locked) {
                    device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
                }
                device.unlockForConfiguration()
            } catch {}

            DispatchQueue.main.async {
                settings.wbKelvin = roundedK
                settings.wbTint = roundedTint
                settings.wbMode = .lockedCurrent
                self.activeKelvinLabel = "\(Int(roundedK))K 锁"
            }
        }
    }

    private func applyWhiteBalance(settings: CameraSettings) {
        guard let device = videoDevice else { return }
        do {
            try device.lockForConfiguration()
            switch settings.wbMode {
            case .auto:
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                DispatchQueue.main.async { self.activeKelvinLabel = "自动" }

            case .lockedCurrent, .manualKelvin:
                if device.isWhiteBalanceModeSupported(.locked) {
                    let tempTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                        temperature: settings.wbKelvin,
                        tint: settings.wbTint
                    )
                    let raw = device.deviceWhiteBalanceGains(for: tempTint)
                    let safe = clampedGains(raw, maxGain: device.maxWhiteBalanceGain)
                    device.setWhiteBalanceModeLocked(with: safe, completionHandler: nil)
                }
                let k = Int(settings.wbKelvin)
                let suffix = settings.wbMode == .lockedCurrent ? " 锁" : ""
                DispatchQueue.main.async { self.activeKelvinLabel = "\(k)K\(suffix)" }
            }
            device.unlockForConfiguration()
        } catch {}
    }

    private func clampedGains(_ gains: AVCaptureDevice.WhiteBalanceGains, maxGain: Float) -> AVCaptureDevice.WhiteBalanceGains {
        let upper = max(1.0, maxGain - 0.01)
        return AVCaptureDevice.WhiteBalanceGains(
            redGain: min(max(gains.redGain, 1.0), upper),
            greenGain: min(max(gains.greenGain, 1.0), upper),
            blueGain: min(max(gains.blueGain, 1.0), upper)
        )
    }

    // MARK: - Exposure & 50Hz Anti-Flicker
    private func applyExposure(settings: CameraSettings) {
        guard let device = videoDevice else { return }

        if settings.antiFlicker50Hz && device.isExposureModeSupported(.custom) {
            let denom = settings.frameRate.antiFlickerShutterDenominator
            let targetDuration = clampedDuration(CMTime(value: 1, timescale: denom), device: device)
            let minISO = device.activeFormat.minISO
            let maxISO = device.activeFormat.maxISO
            let initialISO = device.iso > 0 ? device.iso : min(max(200, minISO), maxISO)
            let safeISO = min(max(initialISO, minISO), maxISO)

            do {
                try device.lockForConfiguration()
                device.setExposureModeCustom(duration: targetDuration, iso: safeISO, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {}

            DispatchQueue.main.async {
                self.activeShutterLabel = "1/\(denom)s"
                self.activeISOLabel = settings.lockISO ? "ISO \(Int(safeISO)) 锁" : "ISO \(Int(safeISO))"
            }

            if settings.lockISO {
                stopAutoISOLoop()
            } else {
                startAutoISOLoop(shutterDenominator: denom)
            }
        } else {
            stopAutoISOLoop()
            do {
                try device.lockForConfiguration()
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                let clampedBias = min(max(settings.exposureBias, device.minExposureTargetBias), device.maxExposureTargetBias)
                device.setExposureTargetBias(clampedBias, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {}

            DispatchQueue.main.async {
                self.activeShutterLabel = "自动快门"
                self.activeISOLabel = "AUTO"
            }
        }
    }

    private func clampedDuration(_ desired: CMTime, device: AVCaptureDevice) -> CMTime {
        let minD = device.activeFormat.minExposureDuration
        let maxD = device.activeFormat.maxExposureDuration
        if CMTimeCompare(desired, minD) < 0 { return minD }
        if CMTimeCompare(desired, maxD) > 0 { return maxD }
        return desired
    }

    private func startAutoISOLoop(shutterDenominator: Int32) {
        stopAutoISOLoop()
        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        timer.schedule(deadline: .now() + 0.08, repeating: 0.08)
        timer.setEventHandler { [weak self] in
            guard let self, let device = self.videoDevice, let settings = self.currentSettings else { return }
            guard self.session.isRunning, settings.antiFlicker50Hz, !settings.lockISO else { return }

            let targetDuration = self.clampedDuration(CMTime(value: 1, timescale: shutterDenominator), device: device)
            let errorEV = device.exposureTargetOffset - settings.exposureBias

            if abs(errorEV) > 0.07 {
                let damping: Float = 0.28
                let factor = pow(2.0, -errorEV * damping)
                let currentISO = max(device.iso, device.activeFormat.minISO)
                let nextISO = min(max(currentISO * factor, device.activeFormat.minISO), device.activeFormat.maxISO)
                do {
                    try device.lockForConfiguration()
                    device.setExposureModeCustom(duration: targetDuration, iso: nextISO, completionHandler: nil)
                    device.unlockForConfiguration()
                    DispatchQueue.main.async {
                        self.activeISOLabel = "ISO \(Int(nextISO))"
                    }
                } catch {}
            }
        }
        autoISOTimer = timer
        timer.resume()
    }

    private func stopAutoISOLoop() {
        autoISOTimer?.cancel()
        autoISOTimer = nil
    }

    // MARK: - Tap to Focus
    func focus(at devicePoint: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.autoFocus) {
                    device.focusPointOfInterest = devicePoint
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported && !(self.currentSettings?.antiFlicker50Hz ?? false) {
                    device.exposurePointOfInterest = devicePoint
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
                device.unlockForConfiguration()
            } catch {}
        }
    }

    // MARK: - Recording Control (Strictly guarded against crashing if session isn't ready!)
    func startRecording(settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard !self.movieOutput.isRecording else { return }

            // Guard against ObjC NSInvalidArgumentException in -[AVCaptureOutput liveConnections]
            guard self.isConfigured,
                  self.session.isRunning,
                  let videoConn = self.movieOutput.connection(with: .video),
                  videoConn.isEnabled,
                  videoConn.isActive else {
                self.logger.error("Blocked startRecording: configured=\(self.isConfigured), running=\(self.session.isRunning)")
                DispatchQueue.main.async {
                    self.onRecordingError?("相机尚未就绪，请稍候或检查相机权限")
                }
                self.start(with: settings)
                return
            }

            self.configureMovieConnection(
                isFrontCamera: (self.videoDevice?.position == .front),
                mirrorRecordedVideo: settings.mirrorRecordedVideo
            )

            let fileName = "PurePrompter_\(Int(Date().timeIntervalSince1970)).mov"
            let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: outputURL)

            self.movieOutput.startRecording(to: outputURL, recordingDelegate: self)
        }
    }

    func stopRecording() {
        sessionQueue.async { [weak self] in
            guard let self, self.movieOutput.isRecording else { return }
            self.movieOutput.stopRecording()
        }
    }

    // MARK: - Live Audio Metering
    private func startMeteringTimer() {
        meteringTimer?.invalidate()
        meteringTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard let connection = self.movieOutput.connection(with: .audio),
                  let channel = connection.audioChannels.first else { return }

            let avgDB = channel.averagePowerLevel
            let peakDB = channel.peakHoldLevel

            let normAvg = min(max((avgDB + 55.0) / 55.0, 0.0), 1.0)
            let normPeak = min(max((peakDB + 55.0) / 55.0, 0.0), 1.0)

            self.audioLevelNormalized = normAvg
            self.audioPeakNormalized = normPeak
            self.isAudioClipping = peakDB > -2.0
        }
    }

    private func stopTimers() {
        recordTimer?.invalidate()
        recordTimer = nil
        meteringTimer?.invalidate()
        meteringTimer = nil
    }
}

// MARK: - AVCaptureFileOutputRecordingDelegate
extension CameraManager: AVCaptureFileOutputRecordingDelegate {
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        DispatchQueue.main.async {
            self.isRecording = true
            self.recordingStartTime = Date()
            self.recordingDuration = 0
            self.recordTimer?.invalidate()
            self.recordTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self, let start = self.recordingStartTime else { return }
                self.recordingDuration = Date().timeIntervalSince(start)
            }
        }
    }

    func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        let elapsed = recordingStartTime.map { Date().timeIntervalSince($0) } ?? recordingDuration
        DispatchQueue.main.async {
            self.isRecording = false
            self.recordTimer?.invalidate()
            self.recordTimer = nil
            self.recordingStartTime = nil

            if let error {
                self.onRecordingError?("录制出错：\(error.localizedDescription)")
            } else {
                self.onRecordingFinished?(outputFileURL, elapsed)
            }
        }
    }
}
