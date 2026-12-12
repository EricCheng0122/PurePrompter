import Foundation
import AVFoundation
import UIKit

final class CameraManager: NSObject, ObservableObject {
    // MARK: - Capture Session
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.pureprompter.camera.session")
    private let audioQueue = DispatchQueue(label: "com.pureprompter.camera.audio")

    private var videoDevice: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private let movieOutput = AVCaptureMovieFileOutput()
    private let audioDataOutput = AVCaptureAudioDataOutput()

    // MARK: - Published Live State
    @Published var isSessionRunning = false
    @Published var isRecording = false
    @Published var recordingDuration: TimeInterval = 0
    @Published var permissionError: String?
    @Published var activeResolutionLabel: String = "4K 60P SDR"
    @Published var activeShutterLabel: String = "1/100s"
    @Published var activeISOLabel: String = "AUTO"
    @Published var activeKelvinLabel: String = "自动"
    @Published var activeMicName: String = "内置麦克风"
    @Published var isExternalMicConnected: Bool = false

    /// Normalized 0.0 ... 1.0 audio level for live meter bar
    @Published var audioLevelNormalized: Float = 0.0
    @Published var audioPeakNormalized: Float = 0.0
    @Published var isAudioClipping: Bool = false

    /// Callback when a take finishes writing to a temporary file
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
                self.configureAudioSession()
                if !self.isConfigured {
                    self.configureCaptureSession(settings: settings)
                } else {
                    self.applySettingsOnSessionQueue(settings)
                }
                if !self.session.isRunning {
                    self.session.startRunning()
                }
                DispatchQueue.main.async {
                    self.isSessionRunning = self.session.isRunning
                    self.startMeteringTimer()
                    self.refreshAudioRouteInfo()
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

    // MARK: - Audio Session (Supports USB-C DJI Mic at full quality)
    private func configureAudioSession() {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            // Use .videoRecording mode so iOS picks external USB-C mics (DJI Mic / Lark) cleanly without HFP downgrade
            try audioSession.setCategory(
                .playAndRecord,
                mode: .videoRecording,
                options: [.defaultToSpeaker, .allowBluetoothA2DP]
            )
            try audioSession.setActive(true)
        } catch {
            // Non-fatal; AVCaptureSession will fallback to default audio session
        }
    }

    @objc private func handleAudioRouteChange(_ notification: Notification) {
        refreshAudioRouteInfo()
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
    private func configureCaptureSession(settings: CameraSettings) {
        session.beginConfiguration()
        session.automaticallyConfiguresApplicationAudioSession = false
        session.automaticallyConfiguresCaptureDeviceForWideColor = false

        // Prefer builtInWideAngleCamera at .front (exposes full 4K 60fps formats on iPhone 17 Pro Max 18MP front sensor)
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

        if session.canAddOutput(movieOutput) {
            session.addOutput(movieOutput)
            // Prevent default 10-second fragment limit issues on long oral-broadcast takes
            movieOutput.movieFragmentInterval = .invalid
        }

        if session.canAddOutput(audioDataOutput) {
            session.addOutput(audioDataOutput)
            audioDataOutput.setSampleBufferDelegate(self, queue: audioQueue)
        }

        session.commitConfiguration()
        isConfigured = true

        applySettingsOnSessionQueue(settings)
    }

    // MARK: - Apply Pro Camera Settings (4K SDR, 50Hz Anti-Flicker, Fixed WB, Mirror)
    func applySettings(_ settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            self?.applySettingsOnSessionQueue(settings)
        }
    }

    private func applySettingsOnSessionQueue(_ settings: CameraSettings) {
        guard let device = videoDevice else { return }

        // 1. Select best native 4K SDR format matching requested FPS (only when not actively recording)
        if !movieOutput.isRecording {
            configureBest4KSDRFormat(device: device, targetFPS: settings.frameRate)
            configureMovieConnection(mirrorRecordedVideo: settings.mirrorRecordedVideo)
        }

        // 2. Apply White Balance
        applyWhiteBalance(device: device, settings: settings)

        // 3. Apply Exposure / 50Hz Anti-Flicker
        applyExposure(device: device, settings: settings)
    }

    private func configureBest4KSDRFormat(device: AVCaptureDevice, targetFPS: VideoFrameRate) {
        let desiredFPS = Double(targetFPS.rawValue)

        // Filter formats supporting desired FPS and prefer exact 3840x2160 8-bit SDR (420v / 420f)
        let matchingFPSFormats = device.formats.filter { format in
            format.videoSupportedFrameRateRanges.contains { range in
                range.minFrameRate <= desiredFPS && desiredFPS <= range.maxFrameRate
            }
        }

        func score(_ format: AVCaptureDevice.Format) -> Int {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            var pts = 0
            // Strongly prefer 4K UHD (3840x2160)
            if dims.width == 3840 && dims.height == 2160 {
                pts += 10_000
            } else if dims.width >= 3840 {
                pts += 8_000
            } else {
                pts += Int(dims.width)
            }
            // Strongly prefer 8-bit SDR pixel formats (avoid 10-bit HLG/Dolby HDR formats)
            if subType == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
                pts += 2_000
            } else if subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
                pts += 1_800
            }
            // Prefer non-binned full-sensor readout
            if !format.isVideoBinned {
                pts += 500
            }
            // Prefer standard video stabilization support
            if format.isVideoStabilizationModeSupported(.standard) {
                pts += 200
            }
            return pts
        }

        guard let chosenFormat = matchingFPSFormats.max(by: { score($0) < score($1) })
            ?? device.formats.max(by: { score($0) < score($1) }) else {
            return
        }

        let dims = CMVideoFormatDescriptionGetDimensions(chosenFormat.formatDescription)
        let actualFPS: Double
        if chosenFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= desiredFPS && desiredFPS <= $0.maxFrameRate }) {
            actualFPS = desiredFPS
        } else {
            actualFPS = chosenFormat.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30
        }

        do {
            try device.lockForConfiguration()

            device.activeFormat = chosenFormat
            let frameDuration = CMTime(value: 1, timescale: Int32(actualFPS))
            device.activeVideoMinFrameDuration = frameDuration
            device.activeVideoMaxFrameDuration = frameDuration

            // Strictly enforce SDR (no Dolby Vision / HDR washout)
            device.automaticallyAdjustsVideoHDREnabled = false
            if chosenFormat.isVideoHDRSupported {
                device.isVideoHDREnabled = false
            }
            if chosenFormat.supportedColorSpaces.contains(.P3_D65) {
                device.activeColorSpace = .P3_D65
            } else if chosenFormat.supportedColorSpaces.contains(.sRGB) {
                device.activeColorSpace = .sRGB
            }

            // Disable automatic Center Stage digital zoom so framing stays predictable
            if chosenFormat.isCenterStageSupported {
                AVCaptureDevice.centerStageControlMode = .app
                AVCaptureDevice.isCenterStageEnabled = false
            }

            // Smooth continuous autofocus on face
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isSmoothAutoFocusSupported {
                device.isSmoothAutoFocusEnabled = true
            }

            device.unlockForConfiguration()

            let resTag = dims.width >= 3840 ? "4K" : "\(dims.height)P"
            DispatchQueue.main.async {
                self.activeResolutionLabel = "\(resTag) \(Int(actualFPS))P SDR"
            }
        } catch {
            // Keep existing format on configuration failure
        }
    }

    private func configureMovieConnection(mirrorRecordedVideo: Bool) {
        guard let videoConnection = movieOutput.connection(with: .video) else { return }

        // Portrait 9:16 recording orientation
        if videoConnection.isVideoRotationAngleSupported(90) {
            videoConnection.videoRotationAngle = 90
        }

        // Control whether saved video is un-mirrored (false = product bottle text reads forward) or mirrored (true)
        if videoConnection.isVideoMirroringSupported {
            videoConnection.automaticallyAdjustsVideoMirroring = false
            videoConnection.isVideoMirrored = mirrorRecordedVideo
        }

        // Native optical/EIS video stabilization
        if videoConnection.isVideoStabilizationSupported {
            videoConnection.preferredVideoStabilizationMode = .standard
        }

        // High-efficiency native HEVC hardware encoding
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

    private func applyWhiteBalance(device: AVCaptureDevice, settings: CameraSettings) {
        do {
            try device.lockForConfiguration()
            switch settings.wbMode {
            case .auto:
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                DispatchQueue.main.async { self.activeKelvinLabel = "自动" }

            case .lockedCurrent:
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
                DispatchQueue.main.async { self.activeKelvinLabel = "\(k)K 锁" }

            case .manualKelvin:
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
                DispatchQueue.main.async { self.activeKelvinLabel = "\(k)K" }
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
    private func applyExposure(device: AVCaptureDevice, settings: CameraSettings) {
        if settings.antiFlicker50Hz && device.isExposureModeSupported(.custom) {
            let denom = settings.frameRate.antiFlickerShutterDenominator
            let targetDuration = clampedDuration(CMTime(value: 1, timescale: denom), device: device)
            let safeISO = min(max(device.iso, device.activeFormat.minISO), device.activeFormat.maxISO)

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
                startAutoISOLoop(shutterDenominator: denom, exposureBias: settings.exposureBias)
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

    private func startAutoISOLoop(shutterDenominator: Int32, exposureBias: Float) {
        stopAutoISOLoop()
        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        timer.schedule(deadline: .now() + 0.08, repeating: 0.08)
        timer.setEventHandler { [weak self] in
            guard let self, let device = self.videoDevice, let settings = self.currentSettings else { return }
            guard settings.antiFlicker50Hz && !settings.lockISO else { return }

            let targetDuration = self.clampedDuration(CMTime(value: 1, timescale: shutterDenominator), device: device)
            let errorEV = device.exposureTargetOffset - settings.exposureBias

            // Only step ISO when outside deadband to avoid visible pumping
            if abs(errorEV) > 0.07 {
                let damping: Float = 0.28
                let factor = pow(2.0, -errorEV * damping)
                let nextISO = min(max(device.iso * factor, device.activeFormat.minISO), device.activeFormat.maxISO)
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

    // MARK: - Live Audio Metering (Works in Standby AND Recording)
    private func startMeteringTimer() {
        meteringTimer?.invalidate()
        meteringTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self else { return }
            let connection = self.audioDataOutput.connection(with: .audio) ?? self.movieOutput.connection(with: .audio)
            guard let channel = connection?.audioChannels.first else { return }

            let avgDB = channel.averagePowerLevel
            let peakDB = channel.peakHoldLevel

            // Map -55 dB ... 0 dB into 0.0 ... 1.0 visually intuitive meter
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

// MARK: - AVCaptureAudioDataOutputSampleBufferDelegate
extension CameraManager: AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        // Presence of active audioDataOutput enables real-time audioChannels power metering even before recording starts.
    }
}
