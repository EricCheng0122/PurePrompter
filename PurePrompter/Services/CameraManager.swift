import Foundation
import AVFoundation
import UIKit

final class CameraManager: NSObject, ObservableObject {
    // MARK: - Capture Session
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.pureprompter.camera.session")

    private var videoDevice: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private let movieOutput = AVCaptureMovieFileOutput()

    // MARK: - Published Live State
    @Published var isSessionRunning = false
    @Published var isRecording = false
    @Published var recordingDuration: TimeInterval = 0
    @Published var permissionError: String?
    @Published var runtimeDebugNotice: String?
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
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        stopTimers()
    }

    // MARK: - Lifecycle & Permissions
    func start(with settings: CameraSettings) {
        self.currentSettings = settings
        Task {
            let videoOK = await requestAccess(for: .video)
            let audioOK = await requestAccess(for: .audio)
            guard videoOK && audioOK else {
                await MainActor.run {
                    self.permissionError = "请在「设置 → 原感提词」中开启相机与麦克风权限"
                }
                return
            }

            sessionQueue.async { [weak self] in
                guard let self else { return }
                if !self.isConfigured {
                    self.configureCaptureSession(settings: settings)
                }

                if !self.session.isRunning {
                    self.session.startRunning()
                }

                let running = self.session.isRunning
                DispatchQueue.main.async {
                    self.isSessionRunning = running
                    if !running {
                        self.runtimeDebugNotice = "相机启动未就绪，请检查系统相机权限或重试"
                    } else {
                        self.runtimeDebugNotice = nil
                    }
                    self.startMeteringTimer()
                    self.refreshAudioRouteInfo()
                }

                // Wait briefly after startRunning() so initial auto-exposure meters the scene
                // before locking 1/100s 50Hz shutter / fixed white balance.
                self.sessionQueue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self, self.session.isRunning, let latest = self.currentSettings else { return }
                    self.applyWhiteBalance(settings: latest)
                    self.applyExposure(settings: latest)
                }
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
            }
        }
    }

    private func requestAccess(for mediaType: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: mediaType)
        default:
            return false
        }
    }

    @objc private func handleAudioRouteChange(_ notification: Notification) {
        refreshAudioRouteInfo()
    }

    @objc private func handleSessionRuntimeError(_ notification: Notification) {
        guard let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError else { return }
        DispatchQueue.main.async {
            self.runtimeDebugNotice = "相机运行异常：\(error.localizedDescription)"
        }
        // Automatically attempt recovery
        sessionQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            if !self.session.isRunning {
                self.session.startRunning()
                DispatchQueue.main.async {
                    self.isSessionRunning = self.session.isRunning
                    if self.session.isRunning {
                        self.runtimeDebugNotice = nil
                    }
                }
            }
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

    // MARK: - Session Configuration (Clean single MovieFileOutput pipeline, zero output conflict)
    private func configureCaptureSession(settings: CameraSettings) {
        session.beginConfiguration()
        // Let AVCaptureSession configure the audio session cleanly (avoids black-screen audio-graph deadlock)
        session.automaticallyConfiguresApplicationAudioSession = true
        session.automaticallyConfiguresCaptureDeviceForWideColor = false

        let frontCamera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
            ?? AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)

        guard let device = frontCamera else {
            session.commitConfiguration()
            DispatchQueue.main.async {
                self.permissionError = "未检测到前置摄像头"
            }
            return
        }
        self.videoDevice = device

        do {
            let vInput = try AVCaptureDeviceInput(device: device)
            if session.canAddInput(vInput) {
                session.addInput(vInput)
                self.videoInput = vInput
            }
        } catch {
            session.commitConfiguration()
            DispatchQueue.main.async {
                self.permissionError = "前置相机初始化失败：\(error.localizedDescription)"
            }
            return
        }

        if let audioDevice = AVCaptureDevice.default(for: .audio),
           let aInput = try? AVCaptureDeviceInput(device: audioDevice),
           session.canAddInput(aInput) {
            session.addInput(aInput)
            self.audioInput = aInput
        }

        // Use ONLY AVCaptureMovieFileOutput (handles both video+audio recording AND live audioChannels metering)
        if session.canAddOutput(movieOutput) {
            session.addOutput(movieOutput)
            movieOutput.movieFragmentInterval = .invalid
        }

        // Configure 4K SDR format INSIDE beginConfiguration() with .inputPriority
        configureBest4KSDRFormatInsideConfiguration(device: device, targetFPS: settings.frameRate)
        configureMovieConnection(mirrorRecordedVideo: settings.mirrorRecordedVideo)

        session.commitConfiguration()
        isConfigured = true
    }

    // MARK: - Apply Pro Camera Settings (4K SDR, 50Hz Anti-Flicker, Fixed WB, Mirror)
    func applySettings(_ settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }

            if !self.movieOutput.isRecording {
                self.session.beginConfiguration()
                self.configureBest4KSDRFormatInsideConfiguration(device: device, targetFPS: settings.frameRate)
                self.configureMovieConnection(mirrorRecordedVideo: settings.mirrorRecordedVideo)
                self.session.commitConfiguration()
            }

            if self.session.isRunning {
                self.applyWhiteBalance(settings: settings)
                self.applyExposure(settings: settings)
            }
        }
    }

    private func configureBest4KSDRFormatInsideConfiguration(device: AVCaptureDevice, targetFPS: VideoFrameRate) {
        let desiredFPS = Double(targetFPS.rawValue)

        // Strictly pick 16:9 video formats (avoid square photo-only or incompatible depth formats)
        let videoFormats = device.formats.filter { format in
            guard format.mediaType == .video else { return false }
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width > 0 && dims.height > 0 else { return false }
            let aspect = Double(dims.width) / Double(dims.height)
            // Standard 16:9 video formats (~1.777)
            let is16by9 = abs(aspect - (16.0 / 9.0)) < 0.05
            return is16by9 && format.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= desiredFPS && desiredFPS <= $0.maxFrameRate
            }
        }

        func score(_ format: AVCaptureDevice.Format) -> Int {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            var pts = 0
            // Exact 4K UHD (3840x2160)
            if dims.width == 3840 && dims.height == 2160 {
                pts += 20_000
            } else if dims.width == 1920 && dims.height == 1080 {
                pts += 5_000
            } else {
                pts += Int(dims.width)
            }
            // Prefer 8-bit SDR (420v / 420f) over 10-bit HDR (x420)
            if subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
                pts += 4_000
            } else if subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
                pts += 3_500
            }
            // Prefer non-HDR native formats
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

                // Strictly enforce SDR (no Dolby Vision / HDR washout)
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
                device.unlockForConfiguration()

                let resTag = dims.width >= 3840 ? "4K" : "\(dims.height)P"
                DispatchQueue.main.async {
                    self.activeResolutionLabel = "\(resTag) \(Int(desiredFPS))P SDR"
                }
                return
            } catch {
                // Fall through to safe preset fallback below
            }
        }

        // Safe fallback preset so preview NEVER stays black
        if session.canSetSessionPreset(.hd4K3840x2160) {
            session.sessionPreset = .hd4K3840x2160
            DispatchQueue.main.async { self.activeResolutionLabel = "4K SDR" }
        } else {
            session.sessionPreset = .high
            DispatchQueue.main.async { self.activeResolutionLabel = "HD SDR" }
        }
    }

    private func configureMovieConnection(mirrorRecordedVideo: Bool) {
        guard let videoConnection = movieOutput.connection(with: .video) else { return }

        if videoConnection.isVideoRotationAngleSupported(90) {
            videoConnection.videoRotationAngle = 90
        }

        if videoConnection.isVideoMirroringSupported {
            videoConnection.automaticallyAdjustsVideoMirroring = false
            videoConnection.isVideoMirrored = mirrorRecordedVideo
        }

        if videoConnection.isVideoStabilizationSupported {
            videoConnection.preferredVideoStabilizationMode = .standard
        }

        if movieOutput.availableVideoCodecTypes.contains(.hevc) {
            movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: videoConnection)
        }
    }

    // MARK: - White Balance (Auto / Lock Current / Manual Kelvin)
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

    // MARK: - Exposure & 50Hz Anti-Flicker Shutter Priority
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

    // MARK: - Recording Control
    func startRecording(settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self, !self.movieOutput.isRecording else { return }
            self.configureMovieConnection(mirrorRecordedVideo: settings.mirrorRecordedVideo)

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

    // MARK: - Live Audio Metering via MovieFileOutput Audio Connection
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
