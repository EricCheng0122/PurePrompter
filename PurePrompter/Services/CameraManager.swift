import Foundation
import AVFoundation
import UIKit
import os

enum AudioReadinessStatus {
    case ready
    case noAudioInput
    case externalMicNoSignal(micName: String)
}

final class CameraManager: NSObject, ObservableObject {
    private let logger = Logger(subsystem: "com.pureprompter.camera", category: "Camera")

    // MARK: - Capture Session & Isolated Live HUD Models (Iron Rule #7)
    let session = AVCaptureSession()
    let audioMeter = AudioMeterModel()
    let recordingTimer = RecordingTimerModel()
    let telemetryModel = CameraTelemetryModel()

    private let sessionQueue = DispatchQueue(label: "com.pureprompter.camera.session")
    private let writerQueue = DispatchQueue(label: "com.pureprompter.camera.writer", qos: .userInitiated)
    private let audioDataQueue = DispatchQueue(label: "com.pureprompter.camera.audio", qos: .userInitiated)
    private let telemetryQueue = DispatchQueue(label: "com.pureprompter.camera.telemetry", qos: .utility)

    // MARK: - Dedicated Collaborators (Single-Queue Ownership)
    private lazy var writerPipeline = CaptureAssetWriterPipeline(writerQueue: writerQueue)
    private let pendingRecordingStore = PendingRecordingStore()
    private let audioMeterDSP = AudioMeterDSP() // Strictly accessed on audioDataQueue
    private var externalMicDetector = ExternalMicSilenceDetector() // Strictly accessed on sessionQueue
    private var autoISOController = AutoISOController() // Strictly accessed on sessionQueue

    private var videoDevice: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private let videoDataOutput = AVCaptureVideoDataOutput()
    private let audioDataOutput = AVCaptureAudioDataOutput()
    private weak var previewLayer: AVCaptureVideoPreviewLayer?

    // Official iOS 17+ RotationCoordinator (Iron Rule #3: never hardcode 90°)
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var previewRotationObservation: NSKeyValueObservation?
    private var captureRotationObservation: NSKeyValueObservation?
    private var systemPressureObservation: NSKeyValueObservation?

    // Rotation state (strictly on sessionQueue)
    private var portraitCaptureBaselineAngle: CGFloat?
    private var liveHorizonCaptureAngle: CGFloat = 0

    // Thread-safe shared snapshots & hardware capabilities
    private let stateLock = NSLock()
    private var latestSettingsSnapshot: CameraSettingsSnapshot = CameraSettings().snapshot()
    private var cachedSupportsFocusPOI: Bool = false
    private var cachedSupportsExposurePOI: Bool = false
    private var cachedSupportsFocusLock: Bool = false
    private var cachedSupportsExposureLock: Bool = false
    private var cachedMinZoom: CGFloat = 1.0
    private var cachedMaxZoom: CGFloat = 1.0
    private var cachedCurrentZoom: CGFloat = 1.0
    private var cachedIsFrontCamera: Bool = true
    private var cachedSystemPressureLevel: AVCaptureDevice.SystemPressureState.Level = .nominal
    private var activeRecordingURLOnLock: URL?

    // Thread-safe audio format, speech handler & forwarding gate (eliminates sessionQueue / main / audioDataQueue races)
    private let audioStateLock = NSLock()
    private var isRecordingForAudioQueue: Bool = false
    private var shouldForwardAudioToWriter: Bool = false
    private var cachedAudioSampleRate: Double = 48_000
    private var cachedAudioChannels: Int = 1
    private var isExternalMicCachedForAudioQueue: Bool = false
    private var speechAudioHandlerOnLock: ((CMSampleBuffer) -> Void)?

    // Audio metering throttle state (strictly accessed on audioDataQueue)
    private var lastMeterUpdateTime: CFAbsoluteTime = 0

    // SessionQueue state
    private var isRecordingOnSessionQueue: Bool = false
    private var isInPlaybackModeOnSessionQueue: Bool = false
    private var activeConfiguredFPS: Int = 60
    private var isUserAEAFLockedOnSessionQueue: Bool = false
    private var appliedFrameRateOnSessionQueue: VideoFrameRate?
    private var appliedLensOnSessionQueue: CameraLensOption?
    private var appliedMirrorOnSessionQueue: Bool?
    private var appliedFrontStabOnSessionQueue: Bool?
    private var appliedRearStabOnSessionQueue: RearStabilizationMode?
    private var appliedLockPortraitOnSessionQueue: Bool?
    private var appliedAllowBTAutoOnSessionQueue: Bool?

    // MARK: - Published Low-Frequency State Only (Iron Rule #7: zero 1Hz timer or 8Hz Auto-ISO here!)
    @Published var isSessionRunning = false
    @Published var isStartingRecording = false
    @Published var isRecording = false
    @Published var permissionError: String?
    @Published var startupStatusText: String? = "等待激活相机..."
    @Published var videoAuthSummary: String = "未检测"
    @Published var audioAuthSummary: String = "未检测"
    @Published var detectedCameraSummary: String = "未检测"
    @Published var availableLenses: [CameraLensOption] = CameraLensOption.allCases
    @Published var activeResolutionLabel: String = "4K 60P SDR"
    @Published var activeShutterLabel: String = "1/100s"
    @Published var activeKelvinLabel: String = "自动"
    /// Orphaned / interrupted fragmented clips found in `Application Support/PendingRecordings/`
    @Published var pendingRecoveryClips: [PendingRecoveryClip] = []

    /// Called when recording finishes with a playable file: (fileURL, duration, wasInterrupted)
    var onRecordingFinished: ((URL, TimeInterval, Bool) -> Void)?
    var onRecordingError: ((String) -> Void)?
    var onLowDiskSpaceWarning: ((String) -> Void)?
    var onSessionInterrupted: (() -> Void)?
    /// Called strictly AFTER camera and microphone authorization flows have both completed (Iron Rule #2)
    var onCameraAndMicPermissionsReady: (() -> Void)?
    /// Called when external audio route hot-plugs or unplugs so VoiceFollowEngine can adapt
    var onAudioRouteSwitched: (() -> Void)?

    /// Thread-safe accessor for real-time audio CMSampleBuffer hook (invoked on `audioDataQueue`).
    var onAudioSampleBufferForSpeech: ((CMSampleBuffer) -> Void)? {
        get {
            audioStateLock.lock()
            let handler = speechAudioHandlerOnLock
            audioStateLock.unlock()
            return handler
        }
        set {
            setSpeechAudioHandler(newValue)
        }
    }

    /// Explicitly sets or clears the speech audio sample buffer handler under `audioStateLock` (zero Data Race).
    func setSpeechAudioHandler(_ handler: ((CMSampleBuffer) -> Void)?) {
        audioStateLock.lock()
        speechAudioHandlerOnLock = handler
        audioStateLock.unlock()
    }

    private var recordingStartTime: Date?
    private var recordTimer: Timer?
    private var autoISOTimer: DispatchSourceTimer?
    private var telemetryTimer: DispatchSourceTimer?
    private var isConfigured = false
    private var shouldPauseSessionAfterRecording = false
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var pendingFocusRestoreWorkItem: DispatchWorkItem?

    // Single source of truth preventing circular WB re-apply after lockCurrentWhiteBalance (M-06)
    private var hardwareLockedWBSnapshot: (kelvin: Float, tint: Float)?

    // Recording auto-lock restoration flags (sessionQueue)
    private var didAutoLockWBForRecording: Bool = false
    private var didAutoLockExposureForRecording: Bool = false

    // Audio hot-plug state (strictly on sessionQueue)
    private var lastAudioRebindTime: Date = .distantPast
    private var lastActiveAudioRouteUID: String?
    /// nil = Auto priority (USB > [optional Bluetooth HFP] > Built-in); non-nil = user explicitly picked UID
    private var manualPreferredInputUIDOnSessionQueue: String?

    override init() {
        super.init()
        configureWriterPipelineCallbacks()

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleAudioRouteChange), name: AVAudioSession.routeChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleAudioSessionInterruption), name: AVAudioSession.interruptionNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleMediaServicesReset), name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleCaptureDeviceHotPlug), name: AVCaptureDevice.wasConnectedNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleCaptureDeviceHotPlug), name: AVCaptureDevice.wasDisconnectedNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleSessionRuntimeError), name: .AVCaptureSessionRuntimeError, object: session)
        nc.addObserver(self, selector: #selector(handleSessionInterrupted), name: .AVCaptureSessionWasInterrupted, object: session)
        nc.addObserver(self, selector: #selector(handleSessionInterruptionEnded), name: .AVCaptureSessionInterruptionEnded, object: session)
        nc.addObserver(self, selector: #selector(handleThermalOrBatteryChanged), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleThermalOrBatteryChanged), name: UIDevice.batteryLevelDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleThermalOrBatteryChanged), name: UIDevice.batteryStateDidChangeNotification, object: nil)

        DispatchQueue.main.async { [weak self] in
            UIDevice.current.isBatteryMonitoringEnabled = true
            self?.refreshThermalAndBatteryOnMain()
        }

        detectPhysicalTelephotoZoomLabel()
        scanPendingRecoveryClips()
        startTelemetryTimer()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        previewRotationObservation?.invalidate()
        captureRotationObservation?.invalidate()
        systemPressureObservation?.invalidate()
        recordTimer?.invalidate()
        autoISOTimer?.cancel()
        telemetryTimer?.cancel()
    }

    private func configureWriterPipelineCallbacks() {
        writerPipeline.onActiveURLChanged = { [weak self] url in
            guard let self else { return }
            self.stateLock.lock()
            self.activeRecordingURLOnLock = url
            self.stateLock.unlock()
        }
        writerPipeline.onFirstFrameStarted = { [weak self] in
            self?.handleRecordingDidStartOnMain()
        }
        writerPipeline.onFallbackWarning = { [weak self] message in
            DispatchQueue.main.async {
                self?.onLowDiskSpaceWarning?(message)
            }
        }
        writerPipeline.onFinished = { [weak self] result in
            self?.finalizeRecordingLifecycle(
                outputURL: result.outputURL,
                isPlayable: result.isPlayable,
                wasInterrupted: result.wasInterrupted,
                errorDescription: result.errorDescription
            )
        }
    }

    // MARK: - Hardware Lock Helper (H-07: Zero Silent Empty Catch Blocks)
    @discardableResult
    private func withLockedDevice(
        _ device: AVCaptureDevice,
        context: String,
        _ body: (AVCaptureDevice) -> Void
    ) -> Bool {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            body(device)
            return true
        } catch {
            logger.error("[\(context)] Failed lockForConfiguration: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Snapshot Sync Helpers (Thread-Safe!)
    private func updateSnapshot(from settings: CameraSettings) -> CameraSettingsSnapshot {
        let snap = settings.snapshot()
        stateLock.lock()
        latestSettingsSnapshot = snap
        stateLock.unlock()
        return snap
    }

    private func currentSnapshot() -> CameraSettingsSnapshot {
        stateLock.lock()
        let snap = latestSettingsSnapshot
        stateLock.unlock()
        return snap
    }

    private func updateCachedCapabilitiesOnSessionQueue(for device: AVCaptureDevice) {
        let focusPOI = device.isFocusPointOfInterestSupported
        let exposurePOI = device.isExposurePointOfInterestSupported
        let focusLock = device.isFocusModeSupported(.locked)
        let exposureLock = device.isExposureModeSupported(.locked)
        let minZ = device.minAvailableVideoZoomFactor
        let maxZ = device.maxAvailableVideoZoomFactor
        let curZ = device.videoZoomFactor
        let isFront = (device.position == .front)
        let pressure = device.systemPressureState.level

        stateLock.lock()
        cachedSupportsFocusPOI = focusPOI
        cachedSupportsExposurePOI = exposurePOI
        cachedSupportsFocusLock = focusLock
        cachedSupportsExposureLock = exposureLock
        cachedMinZoom = minZ
        cachedMaxZoom = maxZ
        cachedCurrentZoom = curZ
        cachedIsFrontCamera = isFront
        cachedSystemPressureLevel = pressure
        stateLock.unlock()

        systemPressureObservation?.invalidate()
        systemPressureObservation = device.observe(\.systemPressureState, options: [.initial, .new]) { [weak self] dev, _ in
            guard let self else { return }
            let level = dev.systemPressureState.level
            self.stateLock.lock()
            self.cachedSystemPressureLevel = level
            self.stateLock.unlock()
            DispatchQueue.main.async {
                self.refreshThermalAndBatteryOnMain()
            }
        }
    }

    // MARK: - PendingRecordings Staging & Crash Fragment Recovery
    func scanPendingRecoveryClips() {
        pendingRecordingStore.scanClips(
            activeURLProvider: { [weak self] in
                guard let self else { return nil }
                self.stateLock.lock()
                let url = self.activeRecordingURLOnLock
                self.stateLock.unlock()
                return url
            },
            completion: { [weak self] found in
                guard let self else { return }
                if self.pendingRecoveryClips != found {
                    self.pendingRecoveryClips = found
                }
            }
        )
    }

    func recoverPendingClip(
        _ clip: PendingRecoveryClip,
        photoLibrary: PhotoLibraryManager,
        completion: @escaping (Bool) -> Void
    ) {
        photoLibrary.saveVideoToPhotos(fileURL: clip.url, duration: 0) { [weak self] result in
            guard let self else {
                completion(false)
                return
            }
            switch result {
            case .success:
                self.pendingRecoveryClips.removeAll { $0.id == clip.id || $0.url == clip.url }
                completion(true)
            case .failure(let error):
                self.logger.error("Failed recovering pending clip \(clip.url.lastPathComponent): \(error.localizedDescription)")
                completion(false)
            }
        }
    }

    func discardPendingClip(_ clip: PendingRecoveryClip) {
        pendingRecordingStore.discardClip(clip) { [weak self] in
            self?.pendingRecoveryClips.removeAll { $0.id == clip.id || $0.url == clip.url }
        }
    }

    // MARK: - Telemetry (Offloaded to .utility Queue; Paused in Background / Playback)
    private func startTelemetryTimer() {
        telemetryQueue.async { [weak self] in
            guard let self else { return }
            self.telemetryTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.telemetryQueue)
            timer.schedule(deadline: .now() + 1.0, repeating: 5.0)
            timer.setEventHandler { [weak self] in
                self?.runPeriodicTelemetryOnUtilityQueue()
            }
            self.telemetryTimer = timer
            timer.resume()
        }
    }

    private func stopTelemetryTimer() {
        telemetryQueue.async { [weak self] in
            self?.telemetryTimer?.cancel()
            self?.telemetryTimer = nil
        }
    }

    private func triggerImmediateTelemetryRefresh() {
        telemetryQueue.async { [weak self] in
            self?.runPeriodicTelemetryOnUtilityQueue()
        }
    }

    private func runPeriodicTelemetryOnUtilityQueue() {
        let snap = currentSnapshot()
        let freeBytes = availableDiskSpaceBytes()

        if let freeBytes {
            let mins = computeRemainingMinutes(freeBytes: freeBytes, preset: snap.frameRate, bitratePreset: snap.bitratePreset)
            let isLow = (freeBytes < 1024 * 1024 * 1024) || (mins <= 2)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.telemetryModel.remainingMinutes != mins {
                    self.telemetryModel.remainingMinutes = mins
                }
                if !self.telemetryModel.hasStorageEstimate {
                    self.telemetryModel.hasStorageEstimate = true
                }
                if self.telemetryModel.isLowStorage != isLow {
                    self.telemetryModel.isLowStorage = isLow
                }
                self.refreshThermalAndBatteryOnMain()
            }

            // Active mid-recording storage guard: auto-stop safely before disk fills completely
            let midRecordingStopFloorBytes: Int64 = 450 * 1024 * 1024
            if freeBytes < midRecordingStopFloorBytes {
                sessionQueue.async { [weak self] in
                    guard let self, self.isRecordingOnSessionQueue else { return }
                    self.logger.error("Critically low disk space during recording (\(freeBytes) bytes); auto-stopping to preserve footage")
                    self.writerPipeline.finish(wasInterrupted: true)
                    DispatchQueue.main.async { [weak self] in
                        self?.onLowDiskSpaceWarning?("⚠️ 存储空间即将耗尽，已自动安全停止并保存视频")
                    }
                }
            }
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.refreshThermalAndBatteryOnMain()
            }
        }
    }

    private func refreshThermalAndBatteryOnMain() {
        let procThermal = ProcessInfo.processInfo.thermalState
        stateLock.lock()
        let pressure = cachedSystemPressureLevel
        stateLock.unlock()

        let pressureThermal: ProcessInfo.ThermalState
        switch pressure {
        case .nominal: pressureThermal = .nominal
        case .fair: pressureThermal = .fair
        case .serious: pressureThermal = .serious
        case .critical, .shutdown: pressureThermal = .critical
        default: pressureThermal = .nominal
        }

        let combinedThermal = (pressureThermal.rawValue > procThermal.rawValue) ? pressureThermal : procThermal
        if telemetryModel.thermalState != combinedThermal {
            telemetryModel.thermalState = combinedThermal
        }

        let batLevel = UIDevice.current.batteryLevel
        let batState = UIDevice.current.batteryState
        let charging = (batState == .charging || batState == .full)
        if abs(telemetryModel.batteryLevel - batLevel) >= 0.01 {
            telemetryModel.batteryLevel = batLevel
        }
        if telemetryModel.isCharging != charging {
            telemetryModel.isCharging = charging
        }
    }

    // MARK: - Dynamic Physical Telephoto Zoom Detection
    private func detectPhysicalTelephotoZoomLabel() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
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

            let label: String
            if let f = detectedFactor, f >= 1.5 && f <= 12.0 {
                label = CameraLensOption.formatZoomLabel(f)
            } else {
                label = "4x"
            }

            DispatchQueue.main.async {
                if self.telemetryModel.telephotoZoomDisplay != label {
                    self.telemetryModel.telephotoZoomDisplay = label
                }
            }
        }
    }

    // MARK: - Preview Layer & Official iOS 17+ RotationCoordinator (Iron Rule #3)
    func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.previewLayer === layer && self.rotationCoordinator != nil {
                return
            }
            self.previewLayer = layer
            self.sessionQueue.async { [weak self] in
                guard let self, let device = self.videoDevice else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, let currentLayer = self.previewLayer else { return }
                    self.setupRotationCoordinatorOnMain(device: device, previewLayer: currentLayer)
                }
            }
        }
    }

    private func resolvedCaptureRotationAngleOnSessionQueue() -> CGFloat {
        let lockPortrait = currentSnapshot().lockPortraitOrientation
        if lockPortrait, let baseline = portraitCaptureBaselineAngle {
            return baseline
        }
        return liveHorizonCaptureAngle
    }

    private func applyCaptureRotationAngleOnSessionQueue() {
        guard !isRecordingOnSessionQueue,
              let conn = videoDataOutput.connection(with: .video) else { return }
        let angle = resolvedCaptureRotationAngleOnSessionQueue()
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

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.portraitCaptureBaselineAngle = initialPortraitBaseline
            self.liveHorizonCaptureAngle = initialHorizonCapture
            self.applyCaptureRotationAngleOnSessionQueue()
        }

        previewRotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] _, change in
            guard let self, let angle = change.newValue else { return }
            DispatchQueue.main.async {
                applyPreviewAngle(angle)
            }
            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                self.portraitCaptureBaselineAngle = angle
                if self.currentSnapshot().lockPortraitOrientation {
                    self.applyCaptureRotationAngleOnSessionQueue()
                }
            }
        }

        captureRotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { [weak self] _, change in
            guard let self, let angle = change.newValue else { return }
            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                self.liveHorizonCaptureAngle = angle
                if !self.currentSnapshot().lockPortraitOrientation {
                    self.applyCaptureRotationAngleOnSessionQueue()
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
        let activeLens = currentSnapshot().selectedLens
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

    private func scheduleDelayedOpticalReapply(after delay: TimeInterval, respectUserAEAFLock: Bool = false) {
        sessionQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self,
                  self.session.isRunning,
                  !self.isRecordingOnSessionQueue,
                  !self.isInPlaybackModeOnSessionQueue else { return }
            if respectUserAEAFLock && self.isUserAEAFLockedOnSessionQueue {
                return
            }
            let latest = self.currentSnapshot()
            self.applyWhiteBalance(snapshot: latest)
            self.applyExposure(snapshot: latest)
        }
    }

    func startSessionDirectly(with settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        startSessionDirectly(with: snap)
    }

    private func startSessionDirectly(with snap: CameraSettingsSnapshot) {
        refreshDiagnostics()
        startTelemetryTimer()

        DispatchQueue.main.async {
            self.permissionError = nil
            self.startupStatusText = "正在直连 4K 相机硬件..."
            self.telemetryModel.currentEVOffset = snap.exposureBias
        }

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.shouldPauseSessionAfterRecording = false
            self.isInPlaybackModeOnSessionQueue = false
            let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            let includeAudio = (audioStatus == .authorized || audioStatus == .notDetermined)

            if !self.isConfigured {
                self.configureApplicationAudioSessionOnSessionQueue()
                self.configureCaptureSession(snapshot: snap, includeAudio: includeAudio)
            } else {
                self.configureApplicationAudioSessionOnSessionQueue()
                self.ensureAudioInputAttachedIfAuthorized()
            }
            self.applyPreferredAudioInputOnSessionQueue()

            if !self.session.isRunning {
                self.session.startRunning()
            }

            let running = self.session.isRunning
            self.refreshDiagnostics()
            self.triggerImmediateTelemetryRefresh()

            DispatchQueue.main.async {
                self.isSessionRunning = running
                if running {
                    self.startupStatusText = nil
                    self.refreshAudioRouteInfo()
                    self.onCameraAndMicPermissionsReady?()
                } else {
                    self.startupStatusText = "直连启动失败（请检查系统相机权限）"
                }
            }

            if running {
                self.scheduleDelayedOpticalReapply(after: 0.5)
            }
        }
    }

    func start(with settings: CameraSettings, forcePrompt: Bool = false) {
        let initialSnap = updateSnapshot(from: settings)
        refreshDiagnostics()

        let vStatus = AVCaptureDevice.authorizationStatus(for: .video)
        if vStatus == .authorized {
            let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            if audioStatus == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                    // Hop to main thread before reading @Published properties on CameraSettings (M-03)
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.refreshDiagnostics()
                        self.startSessionDirectly(with: settings)
                    }
                }
            } else {
                startSessionDirectly(with: initialSnap)
            }
            return
        }

        if vStatus == .denied || vStatus == .restricted {
            DispatchQueue.main.async {
                self.startupStatusText = nil
                self.permissionError = "相机权限已被拒绝，请在「设置 → 原感提词」中开启相机"
            }
            return
        }

        if !forcePrompt {
            DispatchQueue.main.async {
                self.startupStatusText = "请点击下方按钮授权相机"
            }
            return
        }

        DispatchQueue.main.async {
            self.permissionError = nil
            self.startupStatusText = "正在向系统请求相机权限..."
        }

        // Strict sequential TCC authorization (Iron Rule #2)
        AVCaptureDevice.requestAccess(for: .video) { [weak self] videoGranted in
            guard let self else { return }
            self.refreshDiagnostics()
            guard videoGranted else {
                DispatchQueue.main.async {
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
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.refreshDiagnostics()
                        self.startSessionDirectly(with: settings)
                    }
                }
            } else {
                DispatchQueue.main.async {
                    self.startSessionDirectly(with: settings)
                }
            }
        }
    }

    func stop() {
        stopTelemetryTimer()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.pendingFocusRestoreWorkItem?.cancel()
            self.pendingFocusRestoreWorkItem = nil

            if self.isRecordingOnSessionQueue {
                self.shouldPauseSessionAfterRecording = true
                self.writerPipeline.finish(wasInterrupted: false)
            } else {
                self.shouldPauseSessionAfterRecording = false
                DispatchQueue.main.async {
                    self.recordTimer?.invalidate()
                    self.recordTimer = nil
                    self.isStartingRecording = false
                }
                self.pauseSessionAndTimersOnSessionQueue()
            }
        }
    }

    // MARK: - Playback Mode (Cools Camera, Preserves Optical Snapshot & Forces Built-in Speaker over DJI Mic USB-C!)
    private struct PrePlaybackOpticalState {
        let deviceUniqueID: String
        let iso: Float
        let exposureDuration: CMTime
        let exposureMode: AVCaptureDevice.ExposureMode
        let exposurePointOfInterest: CGPoint?
        let focusPointOfInterest: CGPoint?
        let wbGains: AVCaptureDevice.WhiteBalanceGains?
        let zoomFactor: CGFloat
        let wasUserAEAFLocked: Bool
    }
    private var prePlaybackOpticalState: PrePlaybackOpticalState?

    func enterPlaybackMode() {
        stopTelemetryTimer()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard !self.isRecordingOnSessionQueue else { return }
            self.isInPlaybackModeOnSessionQueue = true
            self.stopAutoISOLoop()
            self.resetExternalMicSilenceWindowOnSessionQueue(clearHistory: true)

            if let device = self.videoDevice {
                let capturedGains: AVCaptureDevice.WhiteBalanceGains? = device.isWhiteBalanceModeSupported(.locked)
                    ? self.clampedGains(device.deviceWhiteBalanceGains, maxGain: device.maxWhiteBalanceGain)
                    : nil
                self.prePlaybackOpticalState = PrePlaybackOpticalState(
                    deviceUniqueID: device.uniqueID,
                    iso: device.iso,
                    exposureDuration: device.exposureDuration,
                    exposureMode: device.exposureMode,
                    exposurePointOfInterest: device.isExposurePointOfInterestSupported ? device.exposurePointOfInterest : nil,
                    focusPointOfInterest: device.isFocusPointOfInterestSupported ? device.focusPointOfInterest : nil,
                    wbGains: capturedGains,
                    zoomFactor: device.videoZoomFactor,
                    wasUserAEAFLocked: self.isUserAEAFLockedOnSessionQueue
                )
            } else {
                self.prePlaybackOpticalState = nil
            }

            if self.session.isRunning {
                self.session.stopRunning()
            }

            let audioSession = AVAudioSession.sharedInstance()
            do {
                try audioSession.setCategory(.playback, mode: .default, options: [])
                try audioSession.setActive(true)
                try? audioSession.overrideOutputAudioPort(.speaker)

                // Iron Rule #8: Force phone speaker when USB-C receiver (DJI Mic RX) claims playback output
                let outputs = audioSession.currentRoute.outputs
                let routingToBuiltInSpeaker = outputs.contains { $0.portType == .builtInSpeaker }
                if !routingToBuiltInSpeaker {
                    try audioSession.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
                    try audioSession.setActive(true)
                    try audioSession.overrideOutputAudioPort(.speaker)
                }
            } catch {
                self.logger.error("Failed entering playback audio mode: \(error.localizedDescription)")
            }

            DispatchQueue.main.async {
                self.isSessionRunning = false
                self.resetMeterUIOnMain()
            }
        }
    }

    func exitPlaybackMode() {
        startTelemetryTimer()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.isInPlaybackModeOnSessionQueue else { return }
            self.isInPlaybackModeOnSessionQueue = false

            let audioSession = AVAudioSession.sharedInstance()
            try? audioSession.overrideOutputAudioPort(.none)
            self.configureApplicationAudioSessionOnSessionQueue()
            self.applyPreferredAudioInputOnSessionQueue()

            guard self.isConfigured else { return }
            self.ensureAudioInputAttachedIfAuthorized()

            if !self.session.isRunning {
                self.session.startRunning()
            }

            let running = self.session.isRunning
            if running {
                self.resetExternalMicSilenceWindowOnSessionQueue(clearHistory: true)
                let latest = self.currentSnapshot()
                let saved = self.prePlaybackOpticalState
                self.prePlaybackOpticalState = nil

                if let device = self.videoDevice, let saved, saved.deviceUniqueID == device.uniqueID {
                    self.restorePrePlaybackOpticalState(saved, on: device, snapshot: latest)
                } else if !self.isUserAEAFLockedOnSessionQueue {
                    self.scheduleDelayedOpticalReapply(after: 0.25)
                }
            }

            DispatchQueue.main.async {
                self.isSessionRunning = running
                if running {
                    self.startupStatusText = nil
                    self.refreshAudioRouteInfo()
                }
            }
        }
    }

    private func restorePrePlaybackOpticalState(
        _ saved: PrePlaybackOpticalState,
        on device: AVCaptureDevice,
        snapshot: CameraSettingsSnapshot
    ) {
        let minISO = device.activeFormat.minISO
        let maxISO = device.activeFormat.maxISO
        let restoredISO = min(max(saved.iso, minISO), maxISO)

        var appliedZoom: CGFloat?
        let lockedOptical = withLockedDevice(device, context: "restorePrePlaybackOpticalState.optical") { dev in
            let clampedZoom = min(max(saved.zoomFactor, dev.minAvailableVideoZoomFactor), dev.maxAvailableVideoZoomFactor)
            dev.videoZoomFactor = clampedZoom
            appliedZoom = clampedZoom
            if let fPOI = saved.focusPointOfInterest, dev.isFocusPointOfInterestSupported {
                dev.focusPointOfInterest = fPOI
            }
            if let ePOI = saved.exposurePointOfInterest, dev.isExposurePointOfInterestSupported {
                dev.exposurePointOfInterest = ePOI
            }
            if snapshot.wbMode == .auto, let gains = saved.wbGains, dev.isWhiteBalanceModeSupported(.locked) {
                dev.setWhiteBalanceModeLocked(with: self.clampedGains(gains, maxGain: dev.maxWhiteBalanceGain), completionHandler: nil)
            }
        }
        if lockedOptical, let appliedZoom {
            stateLock.lock()
            cachedCurrentZoom = appliedZoom
            stateLock.unlock()
        }

        applyWhiteBalance(snapshot: snapshot)

        if saved.wasUserAEAFLocked && isUserAEAFLockedOnSessionQueue {
            stopAutoISOLoop()
            let lockSucceeded = withLockedDevice(device, context: "restorePrePlaybackOpticalState.aeafLock") { dev in
                if dev.isFocusModeSupported(.autoFocus) {
                    dev.focusMode = .autoFocus
                } else if dev.isFocusModeSupported(.locked) {
                    dev.focusMode = .locked
                }
                if dev.isExposureModeSupported(.custom) {
                    let targetDuration: CMTime
                    if snapshot.antiFlicker50Hz {
                        targetDuration = self.clampedDuration(CMTime(value: 1, timescale: snapshot.frameRate.antiFlickerShutterDenominator), device: dev)
                    } else {
                        targetDuration = self.clampedDuration(saved.exposureDuration, device: dev)
                    }
                    dev.setExposureModeCustom(duration: targetDuration, iso: restoredISO, completionHandler: nil)
                } else if dev.isExposureModeSupported(.locked) {
                    dev.exposureMode = .locked
                }
            }

            if lockSucceeded {
                let lockedISOInt = Int(restoredISO)
                DispatchQueue.main.async {
                    self.telemetryModel.isAEAFLocked = true
                    if snapshot.antiFlicker50Hz {
                        self.activeShutterLabel = "1/\(snapshot.frameRate.antiFlickerShutterDenominator)s"
                        self.telemetryModel.isAutoShutter = false
                        self.telemetryModel.activeISOLabel = "ISO \(lockedISOInt) 锁"
                    } else {
                        self.telemetryModel.activeISOLabel = "AE/AF锁"
                    }
                }
            }
            return
        }

        if snapshot.antiFlicker50Hz {
            applyExposure(snapshot: snapshot, preferredInitialISO: restoredISO, autoISOStartDelay: 0.28)
        } else {
            applyExposure(snapshot: snapshot)
        }
    }

    // MARK: - Foreground / Background Lifecycle (H-03 + Iron Rule #11 Guardrail)
    func handleEnterBackground() {
        // Synchronously acquire background task on main thread BEFORE async queue handoff so iOS grants full budget
        beginShortBackgroundTaskSynchronouslyIfMain()
        stopTelemetryTimer()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.isConfigured else {
                self.endShortBackgroundTask()
                return
            }

            if self.isRecordingOnSessionQueue {
                self.shouldPauseSessionAfterRecording = true
                self.writerPipeline.finish(wasInterrupted: true) { [weak self] in
                    // Writer was already inactive & not finishing before background entered;
                    // safely pause session if recording flag has already cleared.
                    self?.sessionQueue.async { [weak self] in
                        guard let self else { return }
                        if !self.isRecordingOnSessionQueue && self.shouldPauseSessionAfterRecording {
                            self.shouldPauseSessionAfterRecording = false
                            self.pauseSessionAndTimersOnSessionQueue()
                            self.endShortBackgroundTask()
                        }
                    }
                }
            } else {
                self.shouldPauseSessionAfterRecording = false
                self.pauseSessionAndTimersOnSessionQueue()
                self.endShortBackgroundTask()
            }
        }
    }

    func handleEnterForeground(with settings: CameraSettings) {
        _ = updateSnapshot(from: settings)
        refreshDiagnostics()
        scanPendingRecoveryClips()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.shouldPauseSessionAfterRecording = false
            self.endShortBackgroundTask()

            guard self.isConfigured else {
                DispatchQueue.main.async {
                    self.start(with: settings, forcePrompt: false)
                }
                return
            }

            // If user returned directly into playback sheet, keep playback mode intact
            if self.isInPlaybackModeOnSessionQueue {
                return
            }

            self.startTelemetryTimer()
            self.configureApplicationAudioSessionOnSessionQueue()
            self.ensureAudioInputAttachedIfAuthorized()
            self.applyPreferredAudioInputOnSessionQueue()

            let wasRunning = self.session.isRunning
            if !wasRunning {
                self.session.startRunning()
            }

            let running = self.session.isRunning
            if running {
                self.resetExternalMicSilenceWindowOnSessionQueue(clearHistory: true)
                let latest = self.currentSnapshot()
                if !self.isRecordingOnSessionQueue && !self.isUserAEAFLockedOnSessionQueue {
                    self.applyWhiteBalance(snapshot: latest)
                    self.applyExposure(snapshot: latest)
                }
            }

            self.refreshDiagnostics()
            self.triggerImmediateTelemetryRefresh()
            DispatchQueue.main.async {
                self.isSessionRunning = running
                if running {
                    self.startupStatusText = nil
                    self.refreshAudioRouteInfo()
                }
            }

            if running && !wasRunning {
                self.scheduleDelayedOpticalReapply(after: 0.35, respectUserAEAFLock: true)
            }
        }
    }

    private func pauseSessionAndTimersOnSessionQueue() {
        stopAutoISOLoop()
        resetExternalMicSilenceWindowOnSessionQueue(clearHistory: true)
        if session.isRunning {
            session.stopRunning()
        }
        DispatchQueue.main.async {
            self.isSessionRunning = false
            self.resetMeterUIOnMain()
            self.audioMeter.isExternalMicNoSignal = false
        }
    }

    private func resetMeterUIOnMain() {
        if audioMeter.meterState != .zero {
            audioMeter.meterState = .zero
        }
    }

    private func beginShortBackgroundTaskSynchronouslyIfMain() {
        let startTask = { [weak self] in
            guard let self else { return }
            guard self.backgroundTaskID == .invalid else { return }
            self.backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "PurePrompterFinishAndSaveRecording") { [weak self] in
                self?.endShortBackgroundTask()
            }
        }
        if Thread.isMainThread {
            startTask()
        } else {
            DispatchQueue.main.async(execute: startTask)
        }
    }

    /// Call from UI layer strictly AFTER PhotoLibraryManager.saveVideoToPhotos finishes committing (Iron Rule #11).
    func notifyBackgroundSaveCompleted() {
        endShortBackgroundTask()
    }

    func endShortBackgroundTask() {
        let endTask = { [weak self] in
            guard let self else { return }
            guard self.backgroundTaskID != .invalid else { return }
            UIApplication.shared.endBackgroundTask(self.backgroundTaskID)
            self.backgroundTaskID = .invalid
        }
        if Thread.isMainThread {
            endTask()
        } else {
            DispatchQueue.main.async(execute: endTask)
        }
    }

    // MARK: - Audio Readiness & Route Control (Iron Rule #8)
    func checkAudioReadyForRecording(completion: @escaping (AudioReadinessStatus) -> Void) {
        sessionQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(.noAudioInput) }
                return
            }
            self.ensureAudioInputAttachedIfAuthorized()

            let micAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            let audioConn = self.audioDataOutput.connection(with: .audio)
            let isAudioActive = (audioConn != nil && audioConn!.isEnabled && audioConn!.isActive)
            guard micAuthorized && isAudioActive else {
                DispatchQueue.main.async {
                    completion(.noAudioInput)
                }
                return
            }

            let alertEnabled = self.currentSnapshot().externalMicNoSignalAlert
            if let warnMicName = self.externalMicDetector.noSignalWarningMicName(alertEnabled: alertEnabled) {
                DispatchQueue.main.async {
                    completion(.externalMicNoSignal(micName: warnMicName))
                }
                return
            }

            DispatchQueue.main.async {
                completion(.ready)
            }
        }
    }

    func updateExternalMicAlertSetting(_ settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !snap.externalMicNoSignalAlert {
                self.externalMicDetector.disableAlert()
                DispatchQueue.main.async {
                    self.audioMeter.isExternalMicNoSignal = false
                    self.audioMeter.isNoSignalAlertDismissed = false
                }
            } else {
                self.resetExternalMicSilenceWindowOnSessionQueue(clearHistory: true)
            }
        }
    }

    private func resetExternalMicSilenceWindowOnSessionQueue(clearHistory: Bool) {
        externalMicDetector.resetWindow(clearHistory: clearHistory)
        DispatchQueue.main.async {
            if self.audioMeter.isExternalMicNoSignal {
                self.audioMeter.isExternalMicNoSignal = false
            }
        }
    }

    @objc private func handleAudioRouteChange(_ notification: Notification) {
        let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let reason = reasonValue.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:)) ?? .unknown

        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .unknown:
            handleExternalAudioHotPlugOnSessionQueue()
        default:
            refreshAudioRouteInfo()
        }
    }

    @objc private func handleAudioSessionInterruption(_ notification: Notification) {
        let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
        let type = typeValue.flatMap(AVAudioSession.InterruptionType.init(rawValue:))

        if type == .began {
            sessionQueue.async { [weak self] in
                guard let self else { return }
                if self.isRecordingOnSessionQueue {
                    self.logger.warning("AVAudioSession interrupted during recording; finalizing clip safely")
                    self.writerPipeline.finish(wasInterrupted: true)
                }
            }
            DispatchQueue.main.async {
                self.onSessionInterrupted?()
            }
        } else if type == .ended {
            sessionQueue.async { [weak self] in
                guard let self, self.isConfigured, !self.isInPlaybackModeOnSessionQueue else { return }
                self.configureApplicationAudioSessionOnSessionQueue()
                self.applyPreferredAudioInputOnSessionQueue()
                if !self.session.isRunning {
                    self.session.startRunning()
                }
                let running = self.session.isRunning
                DispatchQueue.main.async {
                    self.isSessionRunning = running
                    if running {
                        self.startupStatusText = nil
                        self.refreshAudioRouteInfo()
                    }
                }
            }
        }
    }

    @objc private func handleMediaServicesReset(_ notification: Notification) {
        logger.error("AVAudioSession mediaServicesWereResetNotification received")
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.isRecordingOnSessionQueue {
                self.writerPipeline.finish(wasInterrupted: true)
            }
            guard self.isConfigured, !self.isInPlaybackModeOnSessionQueue else { return }
            self.configureApplicationAudioSessionOnSessionQueue()
            self.applyPreferredAudioInputOnSessionQueue()
            self.rebindAudioInputOnSessionQueue()
            if !self.session.isRunning {
                self.session.startRunning()
            }
            let running = self.session.isRunning
            DispatchQueue.main.async {
                self.isSessionRunning = running
                self.refreshAudioRouteInfo()
            }
        }
    }

    @objc private func handleCaptureDeviceHotPlug(_ notification: Notification) {
        guard let device = notification.object as? AVCaptureDevice, device.hasMediaType(.audio) else { return }
        handleExternalAudioHotPlugOnSessionQueue()
    }

    @objc private func handleThermalOrBatteryChanged(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.refreshThermalAndBatteryOnMain()
        }
    }

    /// Configures AVAudioSession with .allowBluetooth + .defaultToSpeaker (Iron Rule #8).
    private func configureApplicationAudioSessionOnSessionQueue() {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(
                .playAndRecord,
                mode: .videoRecording,
                options: [.allowBluetooth, .defaultToSpeaker]
            )
            // Allow Taptic Engine haptics in standby while audio session is active;
            // recording-time haptics are STRICTLY forbidden everywhere (Iron Rule #8).
            try audioSession.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try audioSession.setActive(true)
        } catch {
            logger.error("Failed configuring AVAudioSession: \(error.localizedDescription)")
        }
    }

    /// User-triggered manual mic selection from the Audio Input Picker sheet.
    func selectAudioInput(uid: String?) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.manualPreferredInputUIDOnSessionQueue = uid
            DispatchQueue.main.async {
                self.audioMeter.preferredInputUID = uid
            }
            guard !self.isRecordingOnSessionQueue && !self.isInPlaybackModeOnSessionQueue else {
                self.refreshAudioRouteInfo()
                return
            }
            self.configureApplicationAudioSessionOnSessionQueue()
            self.applyPreferredAudioInputOnSessionQueue()

            if self.isConfigured && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                self.rebindAudioInputOnSessionQueue()
            }

            self.refreshAudioRouteInfo()
            DispatchQueue.main.async {
                self.onAudioRouteSwitched?()
            }

            self.sessionQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, !self.isRecordingOnSessionQueue, !self.isInPlaybackModeOnSessionQueue else { return }
                self.refreshAudioRouteInfo()
                DispatchQueue.main.async {
                    self.onAudioRouteSwitched?()
                }
            }
        }
    }

    func refreshAvailableAudioInputs() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.isRecordingOnSessionQueue && !self.isInPlaybackModeOnSessionQueue {
                self.configureApplicationAudioSessionOnSessionQueue()
            }
            self.refreshAudioRouteInfo()
        }
    }

    /// Auto priority: USB-C/wired external mic > [Bluetooth HFP ONLY if allowBluetoothHFPAuto == true] > built-in mic.
    private func applyPreferredAudioInputOnSessionQueue() {
        let audioSession = AVAudioSession.sharedInstance()
        let inputs = audioSession.availableInputs ?? []
        let allowBTAuto = currentSnapshot().allowBluetoothHFPAuto

        let targetPort: AVAudioSessionPortDescription?
        if let manualUID = manualPreferredInputUIDOnSessionQueue,
           let matchedManual = inputs.first(where: { $0.uid == manualUID }) {
            targetPort = matchedManual
        } else {
            let usbPort = inputs.first(where: { $0.portType == .usbAudio })
            let wiredPort = inputs.first(where: { $0.portType == .headsetMic || $0.portType == .lineIn })
            let btPort = allowBTAuto ? inputs.first(where: { $0.portType == .bluetoothHFP }) : nil
            let builtInPort = inputs.first(where: { $0.portType == .builtInMic })
            targetPort = usbPort ?? wiredPort ?? btPort ?? builtInPort
        }

        if audioSession.preferredInput?.uid != targetPort?.uid {
            do {
                try audioSession.setPreferredInput(targetPort)
                logger.info("Set preferred audio input to: \(targetPort?.portName ?? "Default")")
            } catch {
                logger.error("Failed setting preferred audio input: \(error.localizedDescription)")
            }
        }
    }

    private func handleExternalAudioHotPlugOnSessionQueue() {
        sessionQueue.async { [weak self] in
            guard let self else { return }

            if self.isRecordingOnSessionQueue || self.isInPlaybackModeOnSessionQueue {
                self.refreshAudioRouteInfo()
                return
            }

            self.configureApplicationAudioSessionOnSessionQueue()
            self.applyPreferredAudioInputOnSessionQueue()

            let currentUID = AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid
            let now = Date()
            let shouldRebind = self.isConfigured
                && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                && (self.lastActiveAudioRouteUID != currentUID || now.timeIntervalSince(self.lastAudioRebindTime) > 0.6)

            if shouldRebind {
                self.lastAudioRebindTime = now
                self.lastActiveAudioRouteUID = currentUID
                self.rebindAudioInputOnSessionQueue()
            }

            self.refreshAudioRouteInfo()
            DispatchQueue.main.async {
                self.onAudioRouteSwitched?()
            }

            self.sessionQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, !self.isRecordingOnSessionQueue, !self.isInPlaybackModeOnSessionQueue else { return }
                self.applyPreferredAudioInputOnSessionQueue()
                let settledUID = AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid
                if settledUID != self.lastActiveAudioRouteUID,
                   self.isConfigured,
                   AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                    self.lastActiveAudioRouteUID = settledUID
                    self.rebindAudioInputOnSessionQueue()
                    self.refreshAudioRouteInfo()
                    DispatchQueue.main.async {
                        self.onAudioRouteSwitched?()
                    }
                } else {
                    self.refreshAudioRouteInfo()
                }
            }
        }
    }

    private func rebindAudioInputOnSessionQueue() {
        guard !isRecordingOnSessionQueue else { return }
        guard let audioDevice = AVCaptureDevice.default(for: .audio) else { return }
        do {
            let newAudioInput = try AVCaptureDeviceInput(device: audioDevice)
            session.beginConfiguration()
            if let existing = audioInput, session.inputs.contains(existing) {
                session.removeInput(existing)
            }
            if session.canAddInput(newAudioInput) {
                session.addInput(newAudioInput)
                self.audioInput = newAudioInput
                logger.info("Rebound capture audio input after hot-plug: \(audioDevice.localizedName)")
            } else if let existing = audioInput, session.canAddInput(existing) {
                session.addInput(existing)
            }
            session.commitConfiguration()
        } catch {
            logger.error("Failed rebinding audio input on hot-plug: \(error.localizedDescription)")
        }
    }

    @objc private func handleSessionRuntimeError(_ notification: Notification) {
        guard let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError else { return }
        logger.error("AVCaptureSession runtime error: \(error.localizedDescription)")
        DispatchQueue.main.async {
            self.startupStatusText = "相机异常：\(error.localizedDescription)"
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.isRecordingOnSessionQueue {
                self.writerPipeline.finish(wasInterrupted: true)
            }
            self.sessionQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, !self.isInPlaybackModeOnSessionQueue else { return }
                if !self.session.isRunning {
                    self.session.startRunning()
                    // Capture running state strictly on sessionQueue before hopping to Main (M-03)
                    let running = self.session.isRunning
                    DispatchQueue.main.async {
                        self.isSessionRunning = running
                        if running {
                            self.startupStatusText = nil
                        }
                    }
                }
            }
        }
    }

    @objc private func handleSessionInterrupted(_ notification: Notification) {
        logger.warning("AVCaptureSession was interrupted by system")
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.isRecordingOnSessionQueue {
                self.writerPipeline.finish(wasInterrupted: true)
            }
        }
        DispatchQueue.main.async {
            self.startupStatusText = "相机被系统暂时中断..."
            self.onSessionInterrupted?()
        }
    }

    @objc private func handleSessionInterruptionEnded(_ notification: Notification) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.isConfigured else {
                DispatchQueue.main.async {
                    self.startupStatusText = nil
                }
                return
            }

            if self.isInPlaybackModeOnSessionQueue {
                DispatchQueue.main.async {
                    self.startupStatusText = nil
                }
                return
            }

            self.shouldPauseSessionAfterRecording = false
            self.configureApplicationAudioSessionOnSessionQueue()
            self.ensureAudioInputAttachedIfAuthorized()
            self.applyPreferredAudioInputOnSessionQueue()

            if !self.session.isRunning {
                self.session.startRunning()
            }

            let running = self.session.isRunning
            if running {
                self.resetExternalMicSilenceWindowOnSessionQueue(clearHistory: true)
                let latest = self.currentSnapshot()
                if !self.isRecordingOnSessionQueue && !self.isUserAEAFLockedOnSessionQueue {
                    self.applyWhiteBalance(snapshot: latest)
                    self.applyExposure(snapshot: latest)
                }
            }

            DispatchQueue.main.async {
                self.isSessionRunning = running
                self.startupStatusText = nil
                if running {
                    self.refreshAudioRouteInfo()
                }
            }

            if running {
                self.scheduleDelayedOpticalReapply(after: 0.35, respectUserAEAFLock: true)
            }
        }
    }

    private static func micKind(for portType: AVAudioSession.Port) -> MicInputKind {
        switch portType {
        case .builtInMic:
            return .builtIn
        case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE:
            return .bluetooth
        case .usbAudio, .headsetMic, .lineIn:
            return .usbExternal
        default:
            return .usbExternal
        }
    }

    func refreshAudioRouteInfo() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let audioSession = AVAudioSession.sharedInstance()
            let route = audioSession.currentRoute
            let input = route.inputs.first
            let kind: MicInputKind = input.map { Self.micKind(for: $0.portType) } ?? .builtIn
            let isExternal = (kind != .builtIn)
            let displayName = (isExternal ? input?.portName : nil) ?? "iPhone 麦克风"
            let activeUID = input?.uid ?? ""

            let options: [AudioInputOption] = (audioSession.availableInputs ?? []).map { port in
                let k = Self.micKind(for: port.portType)
                let label = (k == .builtIn) ? "iPhone 麦克风" : port.portName
                return AudioInputOption(uid: port.uid, name: label, portType: port.portType, kind: k)
            }

            let routeChanged = self.externalMicDetector.updateRoute(isExternal: isExternal, micName: displayName)

            self.audioStateLock.lock()
            self.isExternalMicCachedForAudioQueue = isExternal
            self.audioStateLock.unlock()

            if routeChanged {
                DispatchQueue.main.async {
                    self.audioMeter.isExternalMicNoSignal = false
                    self.audioMeter.isNoSignalAlertDismissed = false
                }
            }

            DispatchQueue.main.async {
                if self.audioMeter.micName != displayName {
                    self.audioMeter.micName = displayName
                }
                if self.audioMeter.isExternalMic != isExternal {
                    self.audioMeter.isExternalMic = isExternal
                }
                if self.audioMeter.micKind != kind {
                    self.audioMeter.micKind = kind
                }
                if self.audioMeter.activeInputUID != activeUID {
                    self.audioMeter.activeInputUID = activeUID
                }
                if self.audioMeter.availableInputs != options {
                    self.audioMeter.availableInputs = options
                }
            }
        }
    }

    // MARK: - Session Configuration (L-01 Deduplicated Format + Connection Helper)
    private func recordAppliedHardwareStateOnSessionQueue(
        snapshot: CameraSettingsSnapshot,
        lens: CameraLensOption,
        includeAudioPolicy: Bool = false
    ) {
        appliedFrameRateOnSessionQueue = snapshot.frameRate
        appliedLensOnSessionQueue = lens
        appliedMirrorOnSessionQueue = snapshot.mirrorRecordedVideo
        appliedFrontStabOnSessionQueue = snapshot.frontVideoStabilization
        appliedRearStabOnSessionQueue = snapshot.rearStabilization
        appliedLockPortraitOnSessionQueue = snapshot.lockPortraitOrientation
        if includeAudioPolicy {
            appliedAllowBTAutoOnSessionQueue = snapshot.allowBluetoothHFPAuto
        }
    }

    private func applyFormatAndConnectionOnSessionQueue(
        device: AVCaptureDevice,
        snapshot: CameraSettingsSnapshot,
        lens: CameraLensOption
    ) {
        session.beginConfiguration()
        configureBestSDRFormatInsideConfiguration(
            device: device,
            targetPreset: snapshot.frameRate,
            zoomFactor: lens.targetZoomFactor
        )
        configureVideoDataConnection(device: device, snapshot: snapshot)
        session.commitConfiguration()
        recordAppliedHardwareStateOnSessionQueue(snapshot: snapshot, lens: lens)
        updateCachedCapabilitiesOnSessionQueue(for: device)
    }

    private func configureCaptureSession(snapshot: CameraSettingsSnapshot, includeAudio: Bool) {
        session.beginConfiguration()
        // Share explicitly configured AVAudioSession (Iron Rule #8)
        session.usesApplicationAudioSession = true
        session.automaticallyConfiguresApplicationAudioSession = false
        session.automaticallyConfiguresCaptureDeviceForWideColor = false

        let targetLens = snapshot.selectedLens
        guard let device = resolveDevice(for: targetLens) ?? resolveDevice(for: .front) else {
            session.commitConfiguration()
            DispatchQueue.main.async {
                self.permissionError = "未检测到可用摄像头"
                self.startupStatusText = nil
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
                self.permissionError = "相机初始化失败：\(error.localizedDescription)"
                self.startupStatusText = nil
            }
            return
        }

        if includeAudio {
            addAudioInputInsideConfigurationIfNeeded()
        }

        // Explicitly lock 8-bit Video Range (420v) pixel format so luminance stays strictly in Rec.709 16~235
        videoDataOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        // Keep alwaysDiscardsLateVideoFrames = true so CVPixelBufferPool NEVER stalls (Iron Rule #9)
        videoDataOutput.alwaysDiscardsLateVideoFrames = true
        videoDataOutput.setSampleBufferDelegate(self, queue: writerQueue)
        if session.canAddOutput(videoDataOutput) {
            session.addOutput(videoDataOutput)
        }

        audioDataOutput.setSampleBufferDelegate(self, queue: audioDataQueue)
        if session.canAddOutput(audioDataOutput) {
            session.addOutput(audioDataOutput)
        }

        configureBestSDRFormatInsideConfiguration(
            device: device,
            targetPreset: snapshot.frameRate,
            zoomFactor: targetLens.targetZoomFactor
        )
        configureVideoDataConnection(device: device, snapshot: snapshot)

        session.commitConfiguration()
        isConfigured = true
        recordAppliedHardwareStateOnSessionQueue(snapshot: snapshot, lens: targetLens, includeAudioPolicy: true)
        updateCachedCapabilitiesOnSessionQueue(for: device)

        DispatchQueue.main.async { [weak self] in
            guard let self, let layer = self.previewLayer else { return }
            self.setupRotationCoordinatorOnMain(device: device, previewLayer: layer)
        }
    }

    private func addAudioInputInsideConfigurationIfNeeded() {
        if let existing = audioInput, session.inputs.contains(existing) {
            return
        }
        guard let audioDevice = AVCaptureDevice.default(for: .audio) else {
            logger.error("No default audio capture device found while attaching audio input")
            return
        }
        do {
            let aInput = try AVCaptureDeviceInput(device: audioDevice)
            if session.canAddInput(aInput) {
                session.addInput(aInput)
                self.audioInput = aInput
                logger.info("Audio input attached to capture session")
            } else {
                logger.error("AVCaptureSession refused to add audio input")
            }
        } catch {
            logger.error("Failed to create audio capture input: \(error.localizedDescription)")
        }
    }

    private func ensureAudioInputAttachedIfAuthorized() {
        guard isConfigured else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        let hasAudioInput = audioInput.map { session.inputs.contains($0) } ?? false
        guard !hasAudioInput else { return }

        session.beginConfiguration()
        addAudioInputInsideConfigurationIfNeeded()
        session.commitConfiguration()
    }

    // MARK: - Switch Physical Lens Smoothly (Front / 0.5x / 1x / 2x / Telephoto)
    func switchLens(
        to lens: CameraLensOption,
        from previousLens: CameraLensOption,
        settings: CameraSettings,
        onFailure: ((CameraLensOption) -> Void)? = nil
    ) {
        let snap = updateSnapshot(from: settings)
        sessionQueue.async { [weak self] in
            guard let self else { return }

            func rollbackToPreviousLens(restoreExposure: Bool) {
                if restoreExposure && self.session.isRunning {
                    self.applyExposure(snapshot: snap)
                }
                DispatchQueue.main.async {
                    settings.selectedLens = previousLens
                    onFailure?(previousLens)
                }
            }

            guard self.isConfigured, !self.isRecordingOnSessionQueue else {
                rollbackToPreviousLens(restoreExposure: false)
                return
            }
            guard let targetDevice = self.resolveDevice(for: lens) else {
                rollbackToPreviousLens(restoreExposure: false)
                return
            }

            self.pendingFocusRestoreWorkItem?.cancel()
            self.pendingFocusRestoreWorkItem = nil
            self.isUserAEAFLockedOnSessionQueue = false
            DispatchQueue.main.async {
                if self.telemetryModel.isAEAFLocked {
                    self.telemetryModel.isAEAFLocked = false
                }
            }

            self.stopAutoISOLoop()
            self.autoISOController.reset()

            let isSamePhysicalDevice = (self.videoDevice?.uniqueID == targetDevice.uniqueID)

            if isSamePhysicalDevice {
                self.applyZoomFactor(lens.targetZoomFactor, to: targetDevice)
                self.appliedLensOnSessionQueue = lens
                self.updateCachedCapabilitiesOnSessionQueue(for: targetDevice)
                if self.session.isRunning {
                    self.applyExposure(snapshot: snap)
                }
                return
            }

            do {
                let newInput = try AVCaptureDeviceInput(device: targetDevice)

                self.portraitCaptureBaselineAngle = nil
                self.session.beginConfiguration()
                let previousInput = self.videoInput
                if let oldInput = previousInput {
                    self.session.removeInput(oldInput)
                }

                if self.session.canAddInput(newInput) {
                    self.session.addInput(newInput)
                    self.videoInput = newInput
                    self.videoDevice = targetDevice
                } else {
                    if let oldInput = previousInput, self.session.canAddInput(oldInput) {
                        self.session.addInput(oldInput)
                    }
                    self.session.commitConfiguration()
                    self.logger.error("AVCaptureSession refused to add lens input for \(lens.rawValue)")
                    rollbackToPreviousLens(restoreExposure: true)
                    return
                }

                self.configureBestSDRFormatInsideConfiguration(
                    device: targetDevice,
                    targetPreset: snap.frameRate,
                    zoomFactor: lens.targetZoomFactor
                )
                self.configureVideoDataConnection(device: targetDevice, snapshot: snap)
                self.session.commitConfiguration()
                self.recordAppliedHardwareStateOnSessionQueue(snapshot: snap, lens: lens)
                self.updateCachedCapabilitiesOnSessionQueue(for: targetDevice)

                // Rebuild RotationCoordinator immediately on main thread so capture angle updates before next take
                DispatchQueue.main.async { [weak self] in
                    guard let self, let layer = self.previewLayer else { return }
                    self.setupRotationCoordinatorOnMain(device: targetDevice, previewLayer: layer)
                }

                self.scheduleDelayedOpticalReapply(after: 0.3)
            } catch {
                self.logger.error("Failed to switch lens to \(lens.rawValue): \(error.localizedDescription)")
                rollbackToPreviousLens(restoreExposure: true)
            }
        }
    }

    private func applyZoomFactor(_ zoom: CGFloat, to device: AVCaptureDevice) {
        let clamped = min(max(zoom, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        if withLockedDevice(device, context: "applyZoomFactor") { dev in
            dev.videoZoomFactor = clamped
        } {
            stateLock.lock()
            cachedCurrentZoom = clamped
            stateLock.unlock()
        }
    }

    // MARK: - Pro Gesture Controls (Focus / AE-AF Lock / Pinch Zoom / Live EV)
    func currentZoomFactor() -> CGFloat {
        stateLock.lock()
        let z = cachedCurrentZoom
        stateLock.unlock()
        return z
    }

    /// Single-tap focus & metering. Returns `true` ONLY when hardware supports focus or exposure POI.
    /// Automatically clears any active AE/AF Lock.
    @discardableResult
    func focusAndExpose(at devicePoint: CGPoint) -> Bool {
        stateLock.lock()
        let canFocus = cachedSupportsFocusPOI
        let canExpose = cachedSupportsExposurePOI
        stateLock.unlock()

        guard canFocus || canExpose else { return false }

        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            self.pendingFocusRestoreWorkItem?.cancel()
            self.pendingFocusRestoreWorkItem = nil

            let wasLocked = self.isUserAEAFLockedOnSessionQueue
            let snap = self.currentSnapshot()
            var shouldScheduleContinuousRestore = false

            let locked = self.withLockedDevice(device, context: "focusAndExpose") { dev in
                if dev.isFocusPointOfInterestSupported {
                    dev.focusPointOfInterest = devicePoint
                    if dev.isFocusModeSupported(.continuousAutoFocus) {
                        dev.focusMode = .continuousAutoFocus
                    } else if dev.isFocusModeSupported(.autoFocus) {
                        dev.focusMode = .autoFocus
                        shouldScheduleContinuousRestore = true
                    }
                } else if dev.isFocusModeSupported(.continuousAutoFocus) {
                    dev.focusMode = .continuousAutoFocus
                }

                if dev.isExposurePointOfInterestSupported && !self.isRecordingOnSessionQueue {
                    dev.exposurePointOfInterest = devicePoint
                    if !snap.antiFlicker50Hz {
                        if dev.isExposureModeSupported(.continuousAutoExposure) {
                            dev.exposureMode = .continuousAutoExposure
                        }
                    } else if !snap.lockISO {
                        if self.autoISOTimer == nil {
                            self.startAutoISOLoop(shutterDenominator: snap.frameRate.antiFlickerShutterDenominator)
                        }
                        self.autoISOController.activate()
                    }
                }
            }

            guard locked else { return }

            self.isUserAEAFLockedOnSessionQueue = false
            if wasLocked {
                DispatchQueue.main.async {
                    self.telemetryModel.isAEAFLocked = false
                }
            }

            if wasLocked && !self.isRecordingOnSessionQueue && snap.antiFlicker50Hz && !snap.lockISO {
                self.startAutoISOLoop(shutterDenominator: snap.frameRate.antiFlickerShutterDenominator)
                self.autoISOController.activate()
            }

            if shouldScheduleContinuousRestore {
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self, !self.isUserAEAFLockedOnSessionQueue,
                          let currentDevice = self.videoDevice, currentDevice === device else { return }
                    guard currentDevice.isFocusModeSupported(.continuousAutoFocus) else { return }
                    self.withLockedDevice(currentDevice, context: "focusAndExpose.restoreContinuousAF") { dev in
                        dev.focusMode = .continuousAutoFocus
                    }
                }
                self.pendingFocusRestoreWorkItem = workItem
                self.sessionQueue.asyncAfter(deadline: .now() + 3.0, execute: workItem)
            }
        }
        return true
    }

    /// Long-press AE/AF Lock at tapped point. Returns `true` ONLY when hardware supports lock + focus/exposure POI.
    @discardableResult
    func lockFocusAndExposure(at devicePoint: CGPoint) -> Bool {
        stateLock.lock()
        let canPOI = cachedSupportsFocusPOI || cachedSupportsExposurePOI
        let canLock = cachedSupportsFocusLock || cachedSupportsExposureLock
        stateLock.unlock()

        guard canPOI && canLock else { return false }

        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            self.pendingFocusRestoreWorkItem?.cancel()
            self.pendingFocusRestoreWorkItem = nil

            let snap = self.currentSnapshot()
            let locked = self.withLockedDevice(device, context: "lockFocusAndExposure") { dev in
                if dev.isFocusPointOfInterestSupported {
                    dev.focusPointOfInterest = devicePoint
                }
                if dev.isFocusModeSupported(.autoFocus) {
                    dev.focusMode = .autoFocus
                } else if dev.isFocusModeSupported(.locked) {
                    dev.focusMode = .locked
                }

                if !snap.antiFlicker50Hz {
                    if dev.isExposurePointOfInterestSupported {
                        dev.exposurePointOfInterest = devicePoint
                    }
                    if dev.isExposureModeSupported(.autoExpose) {
                        dev.exposureMode = .autoExpose
                    } else if dev.isExposureModeSupported(.locked) {
                        dev.exposureMode = .locked
                    }
                }
            }

            guard locked else { return }

            self.isUserAEAFLockedOnSessionQueue = true
            self.stopAutoISOLoop()

            let lockedISO = Int(device.iso)
            DispatchQueue.main.async {
                self.telemetryModel.isAEAFLocked = true
                if snap.antiFlicker50Hz {
                    self.telemetryModel.activeISOLabel = "ISO \(lockedISO) 锁"
                }
            }
        }
        return true
    }

    func unlockFocusAndExposure() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }

            let unlocked = self.withLockedDevice(device, context: "unlockFocusAndExposure") { dev in
                if dev.isFocusModeSupported(.continuousAutoFocus) {
                    dev.focusMode = .continuousAutoFocus
                }
            }
            guard unlocked else { return }

            self.isUserAEAFLockedOnSessionQueue = false
            if !self.isRecordingOnSessionQueue && self.session.isRunning {
                self.applyExposure(snapshot: self.currentSnapshot())
            }

            DispatchQueue.main.async {
                self.telemetryModel.isAEAFLocked = false
            }
        }
    }

    func setPinchZoom(factor: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice, device.position == .back else { return }
            let upper = min(device.maxAvailableVideoZoomFactor, 12.0)
            let clamped = min(max(factor, device.minAvailableVideoZoomFactor), upper)
            if self.withLockedDevice(device, context: "setPinchZoom") { dev in
                dev.videoZoomFactor = clamped
            } {
                self.stateLock.lock()
                self.cachedCurrentZoom = clamped
                self.stateLock.unlock()
            }
        }
    }

    func setEVBias(_ ev: Float) {
        let clamped = min(max(ev, -2.0), 2.0)

        stateLock.lock()
        let updatedSnap = latestSettingsSnapshot.withExposureBias(clamped)
        latestSettingsSnapshot = updatedSnap
        stateLock.unlock()

        DispatchQueue.main.async {
            if abs(self.telemetryModel.currentEVOffset - clamped) >= 0.005 {
                self.telemetryModel.currentEVOffset = clamped
            }
        }

        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.session.isRunning, !self.isRecordingOnSessionQueue else { return }
            guard let device = self.videoDevice else { return }
            if updatedSnap.antiFlicker50Hz && !updatedSnap.lockISO && !self.isUserAEAFLockedOnSessionQueue {
                if self.autoISOTimer == nil {
                    self.startAutoISOLoop(shutterDenominator: updatedSnap.frameRate.antiFlickerShutterDenominator)
                }
                self.autoISOController.activate()
            } else {
                self.withLockedDevice(device, context: "setEVBias") { dev in
                    let safeBias = min(max(clamped, dev.minExposureTargetBias), dev.maxExposureTargetBias)
                    dev.setExposureTargetBias(safeBias, completionHandler: nil)
                }
            }
        }
    }

    /// Legacy v1.x focus entry forwarding to `focusAndExpose(at:)`.
    func focus(at devicePoint: CGPoint) {
        _ = focusAndExpose(at: devicePoint)
    }

    // MARK: - Apply Pro Camera Settings (Zero-Stutter Split, Iron Rule #4!)
    func applySettings(_ settings: CameraSettings) {
        let prev = currentSnapshot()
        let snap = updateSnapshot(from: settings)

        DispatchQueue.main.async {
            if abs(self.telemetryModel.currentEVOffset - snap.exposureBias) >= 0.005 {
                self.telemetryModel.currentEVOffset = snap.exposureBias
            }
        }

        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice, self.isConfigured else { return }

            let formatChanged = (self.appliedFrameRateOnSessionQueue != snap.frameRate)
                || (self.appliedLensOnSessionQueue != snap.selectedLens)
            let connectionChanged = (self.appliedMirrorOnSessionQueue != snap.mirrorRecordedVideo)
                || (self.appliedFrontStabOnSessionQueue != snap.frontVideoStabilization)
                || (self.appliedRearStabOnSessionQueue != snap.rearStabilization)
                || (self.appliedLockPortraitOnSessionQueue != snap.lockPortraitOrientation)
            let audioPolicyChanged = (self.appliedAllowBTAutoOnSessionQueue != snap.allowBluetoothHFPAuto)

            if !self.isRecordingOnSessionQueue {
                if formatChanged {
                    self.applyFormatAndConnectionOnSessionQueue(device: device, snapshot: snap, lens: snap.selectedLens)
                } else if connectionChanged {
                    self.configureVideoDataConnection(device: device, snapshot: snap)
                    self.appliedMirrorOnSessionQueue = snap.mirrorRecordedVideo
                    self.appliedFrontStabOnSessionQueue = snap.frontVideoStabilization
                    self.appliedRearStabOnSessionQueue = snap.rearStabilization
                    self.appliedLockPortraitOnSessionQueue = snap.lockPortraitOrientation
                }

                if audioPolicyChanged && !self.isInPlaybackModeOnSessionQueue {
                    self.appliedAllowBTAutoOnSessionQueue = snap.allowBluetoothHFPAuto
                    self.applyPreferredAudioInputOnSessionQueue()
                    if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                        self.rebindAudioInputOnSessionQueue()
                    }
                    self.refreshAudioRouteInfo()
                }
            }

            if self.session.isRunning && !self.isRecordingOnSessionQueue {
                if prev.wbMode != snap.wbMode || abs(prev.wbKelvin - snap.wbKelvin) > 0.5 || abs(prev.wbTint - snap.wbTint) > 0.5 {
                    self.applyWhiteBalance(snapshot: snap)
                }
                if !self.isUserAEAFLockedOnSessionQueue && (formatChanged || prev.antiFlicker50Hz != snap.antiFlicker50Hz || prev.lockISO != snap.lockISO || abs(prev.exposureBias - snap.exposureBias) > 0.01) {
                    self.applyExposure(snapshot: snap)
                }
            }

            if prev.bitratePreset != snap.bitratePreset || prev.frameRate != snap.frameRate || formatChanged {
                self.triggerImmediateTelemetryRefresh()
            }
        }
    }

    func applyWhiteBalanceLive(_ settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.session.isRunning, !self.isRecordingOnSessionQueue else { return }
            // Single source of truth preventing circular re-apply after lockCurrentWhiteBalance (M-06)
            if snap.wbMode == .lockedCurrent,
               let lockedSnap = self.hardwareLockedWBSnapshot,
               abs(lockedSnap.kelvin - snap.wbKelvin) < 0.01,
               abs(lockedSnap.tint - snap.wbTint) < 0.01 {
                return
            }
            self.hardwareLockedWBSnapshot = nil
            self.applyWhiteBalance(snapshot: snap)
        }
    }

    func applyExposureLive(_ settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.session.isRunning, !self.isRecordingOnSessionQueue else { return }
            self.applyExposure(snapshot: snap)
        }
    }

    func applyExposureBiasLive(_ settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        DispatchQueue.main.async {
            if abs(self.telemetryModel.currentEVOffset - snap.exposureBias) >= 0.005 {
                self.telemetryModel.currentEVOffset = snap.exposureBias
            }
        }
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.session.isRunning, !self.isRecordingOnSessionQueue else { return }
            if snap.antiFlicker50Hz {
                guard !snap.lockISO && !self.isUserAEAFLockedOnSessionQueue else { return }
                if self.autoISOTimer == nil {
                    self.startAutoISOLoop(shutterDenominator: snap.frameRate.antiFlickerShutterDenominator)
                }
                self.autoISOController.activate()
            } else {
                guard let device = self.videoDevice else { return }
                self.withLockedDevice(device, context: "applyExposureBiasLive") { dev in
                    let clampedBias = min(max(snap.exposureBias, dev.minExposureTargetBias), dev.maxExposureTargetBias)
                    dev.setExposureTargetBias(clampedBias, completionHandler: nil)
                }
            }
        }
    }

    /// Updates connection-level video settings (mirror, stabilization, portrait orientation lock) without session rebuild.
    func applyVideoConnectionSettings(_ settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice, self.isConfigured, !self.isRecordingOnSessionQueue else { return }
            self.configureVideoDataConnection(device: device, snapshot: snap)
            self.appliedMirrorOnSessionQueue = snap.mirrorRecordedVideo
            self.appliedFrontStabOnSessionQueue = snap.frontVideoStabilization
            self.appliedRearStabOnSessionQueue = snap.rearStabilization
            self.appliedLockPortraitOnSessionQueue = snap.lockPortraitOrientation
        }
    }

    func applyOrientationLock(_ settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.appliedLockPortraitOnSessionQueue = snap.lockPortraitOrientation
            self.applyCaptureRotationAngleOnSessionQueue()
        }
    }

    func applyAudioRoutePolicy(_ settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        sessionQueue.async { [weak self] in
            guard let self, !self.isRecordingOnSessionQueue, !self.isInPlaybackModeOnSessionQueue else { return }
            self.appliedAllowBTAutoOnSessionQueue = snap.allowBluetoothHFPAuto
            self.applyPreferredAudioInputOnSessionQueue()
            if self.isConfigured && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                self.rebindAudioInputOnSessionQueue()
            }
            self.refreshAudioRouteInfo()
        }
    }

    func applyBitratePreset(_ settings: CameraSettings) {
        _ = updateSnapshot(from: settings)
        triggerImmediateTelemetryRefresh()
    }

    // MARK: - SDR Format Selection (Supports 25/30/50/60fps + Safe Fallback)
    private func configureBestSDRFormatInsideConfiguration(device: AVCaptureDevice, targetPreset: VideoFrameRate, zoomFactor: CGFloat = 1.0) {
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
            let applied = withLockedDevice(device, context: "configureBestSDRFormat.custom") { dev in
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
                self.activeConfiguredFPS = Int(chosenFPS)
                let resTag = dims.width >= 3840 ? "4K" : "\(dims.height)P"
                DispatchQueue.main.async {
                    self.activeResolutionLabel = "\(resTag) \(Int(chosenFPS))P SDR"
                }
                return
            }
        }

        // Ultimate sessionPreset fallback (still enforces HDR off, zoom, AF, and syncs activeConfiguredFPS)
        if targetPreset.is4K && session.canSetSessionPreset(.hd4K3840x2160) {
            session.sessionPreset = .hd4K3840x2160
        } else if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
        } else {
            session.sessionPreset = .high
        }

        var actualFPS = 30
        withLockedDevice(device, context: "configureBestSDRFormat.fallback") { dev in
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

        self.activeConfiguredFPS = actualFPS
        let fallbackDims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let fallbackResTag = fallbackDims.width >= 3840 ? "4K" : (fallbackDims.height > 0 ? "\(fallbackDims.height)P" : "HD")
        DispatchQueue.main.async {
            self.activeResolutionLabel = "\(fallbackResTag) \(actualFPS)P SDR"
        }
    }

    private func configureVideoDataConnection(device: AVCaptureDevice, snapshot: CameraSettingsSnapshot) {
        guard let videoConnection = videoDataOutput.connection(with: .video) else { return }

        let targetAngle = resolvedCaptureRotationAngleOnSessionQueue()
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

        if videoConnection.isVideoStabilizationSupported {
            let desiredStab: AVCaptureVideoStabilizationMode
            if isFrontCamera {
                desiredStab = snapshot.frontVideoStabilization ? .standard : .off
            } else {
                switch snapshot.rearStabilization {
                case .off:
                    desiredStab = .off
                case .standard:
                    desiredStab = .standard
                case .cinematicExtended:
                    if device.activeFormat.isVideoStabilizationModeSupported(.cinematicExtended) {
                        desiredStab = .cinematicExtended
                    } else if device.activeFormat.isVideoStabilizationModeSupported(.cinematic) {
                        desiredStab = .cinematic
                    } else {
                        desiredStab = .standard
                    }
                }
            }
            if videoConnection.preferredVideoStabilizationMode != desiredStab {
                videoConnection.preferredVideoStabilizationMode = desiredStab
            }
        }
    }

    // MARK: - White Balance (Iron Rule #5: Clamp gains to [1.0, maxWhiteBalanceGain - 0.01])
    func lockCurrentWhiteBalance(into settings: CameraSettings) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            let gains = self.clampedGains(device.deviceWhiteBalanceGains, maxGain: device.maxWhiteBalanceGain)
            let tempTint = device.temperatureAndTintValues(for: gains)
            let roundedK = min(max((tempTint.temperature / 50).rounded() * 50, 3000), 7500)
            let roundedTint = min(max(tempTint.tint.rounded(), -50), 50)

            let locked = self.withLockedDevice(device, context: "lockCurrentWhiteBalance") { dev in
                if dev.isWhiteBalanceModeSupported(.locked) {
                    dev.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
                }
            }
            guard locked else { return }

            // Single source of truth preventing circular re-apply after 25ms Combine debounce (M-06)
            self.hardwareLockedWBSnapshot = (kelvin: roundedK, tint: roundedTint)

            DispatchQueue.main.async {
                settings.wbKelvin = roundedK
                settings.wbTint = roundedTint
                settings.wbMode = .lockedCurrent
                _ = self.updateSnapshot(from: settings)
                self.activeKelvinLabel = "\(Int(roundedK))K 锁"
            }
        }
    }

    private func applyWhiteBalance(snapshot: CameraSettingsSnapshot) {
        guard let device = videoDevice else { return }
        var nextLabel: String?
        let locked = withLockedDevice(device, context: "applyWhiteBalance") { dev in
            switch snapshot.wbMode {
            case .auto:
                if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    dev.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                nextLabel = "自动"

            case .lockedCurrent, .manualKelvin:
                if dev.isWhiteBalanceModeSupported(.locked) {
                    let tempTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                        temperature: snapshot.wbKelvin,
                        tint: snapshot.wbTint
                    )
                    let raw = dev.deviceWhiteBalanceGains(for: tempTint)
                    let safe = self.clampedGains(raw, maxGain: dev.maxWhiteBalanceGain)
                    dev.setWhiteBalanceModeLocked(with: safe, completionHandler: nil)
                }
                let k = Int(snapshot.wbKelvin)
                let suffix = snapshot.wbMode == .lockedCurrent ? " 锁" : ""
                nextLabel = "\(k)K\(suffix)"
            }
        }
        if locked, let nextLabel {
            DispatchQueue.main.async { self.activeKelvinLabel = nextLabel }
        }
    }

    private func lockColorAndExposureForRecordingIfNeeded(snapshot: CameraSettingsSnapshot) {
        guard let device = videoDevice else { return }
        didAutoLockWBForRecording = false
        didAutoLockExposureForRecording = false

        guard snapshot.lockExposureAndWBDuringRecording else { return }

        if snapshot.wbMode == .auto && device.isWhiteBalanceModeSupported(.locked) {
            let gains = clampedGains(device.deviceWhiteBalanceGains, maxGain: device.maxWhiteBalanceGain)
            let tempTint = device.temperatureAndTintValues(for: gains)
            let approxK = Int(min(max((tempTint.temperature / 50).rounded() * 50, 3000), 7500))
            if withLockedDevice(device, context: "lockColorForRecording") { dev in
                dev.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
            } {
                didAutoLockWBForRecording = true
                DispatchQueue.main.async {
                    self.activeKelvinLabel = "\(approxK)K 录锁"
                }
            }
        }

        if isUserAEAFLockedOnSessionQueue {
            return
        }

        if snapshot.antiFlicker50Hz {
            if !snapshot.lockISO {
                stopAutoISOLoop()
                didAutoLockExposureForRecording = true
                let lockedISO = Int(device.iso)
                DispatchQueue.main.async {
                    self.telemetryModel.activeISOLabel = "ISO \(lockedISO) 录锁"
                }
            }
        } else if device.isExposureModeSupported(.locked) {
            if withLockedDevice(device, context: "lockExposureForRecording") { dev in
                dev.exposureMode = .locked
            } {
                didAutoLockExposureForRecording = true
                DispatchQueue.main.async {
                    self.telemetryModel.activeISOLabel = "曝光录锁"
                }
            }
        }
    }

    private func restoreColorAndExposureAfterRecording() {
        let snap = currentSnapshot()
        if didAutoLockWBForRecording {
            didAutoLockWBForRecording = false
            applyWhiteBalance(snapshot: snap)
        }
        if didAutoLockExposureForRecording {
            didAutoLockExposureForRecording = false
            if !isUserAEAFLockedOnSessionQueue {
                applyExposure(snapshot: snap)
            }
        }
    }

    private func clampedGains(_ gains: AVCaptureDevice.WhiteBalanceGains, maxGain: Float) -> AVCaptureDevice.WhiteBalanceGains {
        let upper = max(1.0, maxGain - 0.01)
        return AVCaptureDevice.WhiteBalanceGains(
            redGain: min(max(gains.redGain, 1.0), upper),
            greenGain: min(max(gains.greenGain, 1.0), upper),
            blueGain: min(max(gains.blueGain, 1.0), upper)
        )
    }

    // MARK: - Exposure & Anti-Breathing 50Hz Shutter Priority
    private func applyExposure(
        snapshot: CameraSettingsSnapshot,
        preferredInitialISO: Float? = nil,
        autoISOStartDelay: TimeInterval = 0.12
    ) {
        guard let device = videoDevice else { return }
        autoISOController.reset()

        if snapshot.antiFlicker50Hz && device.isExposureModeSupported(.custom) {
            let denom = snapshot.frameRate.antiFlickerShutterDenominator
            let targetDuration = clampedDuration(CMTime(value: 1, timescale: denom), device: device)
            let initial = AutoISOController.computeProportionalInitialISO(
                currentISO: device.iso,
                oldDurationSec: device.exposureDuration.seconds,
                newDurationSec: targetDuration.seconds,
                minISO: device.activeFormat.minISO,
                maxISO: device.activeFormat.maxISO,
                preferredInitialISO: preferredInitialISO
            )

            let locked = withLockedDevice(device, context: "applyExposure.antiFlicker50Hz") { dev in
                dev.setExposureModeCustom(duration: targetDuration, iso: initial.safeISO, completionHandler: nil)
            }
            guard locked else { return }

            DispatchQueue.main.async {
                self.activeShutterLabel = "1/\(denom)s"
                self.telemetryModel.isAutoShutter = false
                self.telemetryModel.activeISOLabel = snapshot.lockISO ? "ISO \(Int(initial.safeISO)) 锁" : "ISO \(Int(initial.safeISO))"
                if self.telemetryModel.antiFlickerOverexposureWarning != initial.hitMinFloor {
                    self.telemetryModel.antiFlickerOverexposureWarning = initial.hitMinFloor
                }
            }

            if snapshot.lockISO {
                stopAutoISOLoop()
            } else {
                startAutoISOLoop(shutterDenominator: denom, initialDelay: autoISOStartDelay)
            }
        } else {
            stopAutoISOLoop()
            let locked = withLockedDevice(device, context: "applyExposure.auto") { dev in
                if dev.isExposureModeSupported(.continuousAutoExposure) {
                    dev.exposureMode = .continuousAutoExposure
                }
                let clampedBias = min(max(snapshot.exposureBias, dev.minExposureTargetBias), dev.maxExposureTargetBias)
                dev.setExposureTargetBias(clampedBias, completionHandler: nil)
            }
            guard locked else { return }

            DispatchQueue.main.async {
                self.activeShutterLabel = "自动快门"
                self.telemetryModel.isAutoShutter = true
                self.telemetryModel.activeISOLabel = "AUTO"
                if self.telemetryModel.antiFlickerOverexposureWarning {
                    self.telemetryModel.antiFlickerOverexposureWarning = false
                }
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

    private func startAutoISOLoop(shutterDenominator: Int32, initialDelay: TimeInterval = 0.12) {
        stopAutoISOLoop()
        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        timer.schedule(deadline: .now() + max(0.05, initialDelay), repeating: 0.12)
        timer.setEventHandler { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            let snap = self.currentSnapshot()
            guard self.session.isRunning, snap.antiFlicker50Hz, !snap.lockISO, !self.isUserAEAFLockedOnSessionQueue else { return }
            guard !device.isAdjustingExposure else { return }

            let result = self.autoISOController.step(
                exposureTargetOffset: device.exposureTargetOffset,
                exposureBias: snap.exposureBias,
                currentISO: device.iso,
                minISO: device.activeFormat.minISO,
                maxISO: device.activeFormat.maxISO
            )

            if let flag = result.overexposureWarningChange {
                DispatchQueue.main.async {
                    if self.telemetryModel.antiFlickerOverexposureWarning != flag {
                        self.telemetryModel.antiFlickerOverexposureWarning = flag
                    }
                }
            }

            guard let nextISO = result.nextISO else { return }
            let targetDuration = self.clampedDuration(CMTime(value: 1, timescale: shutterDenominator), device: device)
            if self.withLockedDevice(device, context: "autoISOLoop") { dev in
                dev.setExposureModeCustom(duration: targetDuration, iso: nextISO, completionHandler: nil)
            } {
                let isoInt = Int(nextISO)
                DispatchQueue.main.async {
                    let label = "ISO \(isoInt)"
                    if self.telemetryModel.activeISOLabel != label {
                        self.telemetryModel.activeISOLabel = label
                    }
                }
            }
        }
        autoISOTimer = timer
        timer.resume()
    }

    private func stopAutoISOLoop() {
        autoISOTimer?.cancel()
        autoISOTimer = nil
    }

    // MARK: - Recording Control (Native 4K SDR HEVC AVAssetWriter Pipeline)
    func startRecording(settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        DispatchQueue.main.async {
            self.isStartingRecording = true
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard !self.isRecordingOnSessionQueue && !self.isInPlaybackModeOnSessionQueue else {
                DispatchQueue.main.async {
                    self.isStartingRecording = false
                }
                return
            }

            guard self.isConfigured,
                  self.session.isRunning,
                  let device = self.videoDevice,
                  let videoConn = self.videoDataOutput.connection(with: .video),
                  videoConn.isEnabled,
                  videoConn.isActive else {
                DispatchQueue.main.async {
                    self.isStartingRecording = false
                    self.onRecordingError?("相机尚未就绪，请稍候或检查相机权限")
                    self.start(with: settings)
                }
                return
            }

            let minHardLimitBytes: Int64 = 500 * 1024 * 1024
            let lowWarningThresholdBytes: Int64 = 1024 * 1024 * 1024
            if let freeBytes = self.availableDiskSpaceBytes() {
                let freeMB = max(0, freeBytes / (1024 * 1024))
                if freeBytes < minHardLimitBytes {
                    DispatchQueue.main.async {
                        self.isStartingRecording = false
                        self.onRecordingError?("手机剩余空间不足 500MB（约 \(freeMB)MB），无法录制视频，请先清理存储")
                    }
                    return
                } else if freeBytes < lowWarningThresholdBytes {
                    DispatchQueue.main.async {
                        self.onLowDiskSpaceWarning?("⚠️ 手机剩余空间不足 1GB（约 \(freeMB)MB），请尽快清理以防录影中断")
                    }
                }
            }

            if self.appliedFrameRateOnSessionQueue != snap.frameRate {
                self.applyFormatAndConnectionOnSessionQueue(device: device, snapshot: snap, lens: snap.selectedLens)
            }

            self.lockColorAndExposureForRecordingIfNeeded(snapshot: snap)
            self.configureVideoDataConnection(device: device, snapshot: snap)

            let outputURL = self.pendingRecordingStore.makeNewOutputURL()
            self.stateLock.lock()
            self.activeRecordingURLOnLock = outputURL
            self.stateLock.unlock()

            self.isRecordingOnSessionQueue = true
            let actualFPS = max(1, self.activeConfiguredFPS)
            let presetBitrate = snap.bitratePreset.targetBitRateBps(for: snap.frameRate)
            let scaledBitrate: Int
            if actualFPS != snap.frameRate.actualFPS {
                scaledBitrate = max(12_000_000, Int((Double(presetBitrate) * Double(actualFPS) / Double(snap.frameRate.actualFPS)).rounded()))
            } else {
                scaledBitrate = presetBitrate
            }

            let audioConn = self.audioDataOutput.connection(with: .audio)
            let expectAudio = (audioConn != nil && audioConn!.isEnabled && audioConn!.isActive)

            // Iron Rule #10: Check availableVideoCodecTypesForAssetWriter BEFORE querying codec-specific settings
            let supportedCodecs = self.videoDataOutput.availableVideoCodecTypesForAssetWriter(writingTo: .mov)
            let recHEVCSettings: [String: Any]? = supportedCodecs.contains(.hevc)
                ? self.videoDataOutput.recommendedVideoSettings(forVideoCodecType: .hevc, assetWriterOutputFileType: .mov)
                : nil
            let recH264Settings: [String: Any]? = supportedCodecs.contains(.h264)
                ? self.videoDataOutput.recommendedVideoSettings(forVideoCodecType: .h264, assetWriterOutputFileType: .mov)
                : nil
            let recDefaultVideoSettings = self.videoDataOutput.recommendedVideoSettingsForAssetWriter(writingTo: .mov)
            let recAudioSettings = expectAudio ? self.audioDataOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov) : nil

            self.audioStateLock.lock()
            self.isRecordingForAudioQueue = true
            self.shouldForwardAudioToWriter = true
            let cachedSR = self.cachedAudioSampleRate
            let cachedCh = self.cachedAudioChannels
            self.audioStateLock.unlock()

            self.writerPipeline.arm(WriterArmConfig(
                outputURL: outputURL,
                fps: actualFPS,
                targetBitrateBps: scaledBitrate,
                expectAudio: expectAudio,
                recommendedHEVCSettings: recHEVCSettings,
                recommendedH264Settings: recH264Settings,
                recommendedDefaultVideoSettings: recDefaultVideoSettings,
                recommendedAudioSettings: recAudioSettings,
                audioSampleRate: cachedSR,
                audioChannels: cachedCh
            ))
        }
    }

    func stopRecording() {
        sessionQueue.async { [weak self] in
            guard let self, self.isRecordingOnSessionQueue else { return }
            self.writerPipeline.finish(wasInterrupted: false)
        }
    }

    private func handleRecordingDidStartOnMain() {
        DispatchQueue.main.async {
            self.isStartingRecording = false
            self.isRecording = true
            self.recordingStartTime = Date()
            self.recordingTimer.recordingSeconds = 0

            self.recordTimer?.invalidate()
            // Register on .common RunLoop mode so dragging teleprompter never freezes the recording clock (M-03)
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                guard let self, let start = self.recordingStartTime else { return }
                let secs = max(0, Int(Date().timeIntervalSince(start)))
                if self.recordingTimer.recordingSeconds != secs {
                    self.recordingTimer.recordingSeconds = secs
                }
            }
            timer.tolerance = 0.05
            RunLoop.main.add(timer, forMode: .common)
            self.recordTimer = timer
        }
    }

    private func finalizeRecordingLifecycle(outputURL: URL?, isPlayable: Bool, wasInterrupted: Bool, errorDescription: String?) {
        audioStateLock.lock()
        isRecordingForAudioQueue = false
        shouldForwardAudioToWriter = false
        audioStateLock.unlock()

        stateLock.lock()
        activeRecordingURLOnLock = nil
        stateLock.unlock()

        // H-03: Dispatch directly to sessionQueue (eliminates Main -> sessionQueue 2-hop race!)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.isRecordingOnSessionQueue = false
            if self.shouldPauseSessionAfterRecording {
                self.shouldPauseSessionAfterRecording = false
                self.didAutoLockWBForRecording = false
                self.didAutoLockExposureForRecording = false
                self.pauseSessionAndTimersOnSessionQueue()
            } else {
                self.restoreColorAndExposureAfterRecording()
            }
        }

        DispatchQueue.main.async {
            let elapsed = self.recordingStartTime.map { Date().timeIntervalSince($0) } ?? TimeInterval(self.recordingTimer.recordingSeconds)

            self.isStartingRecording = false
            self.isRecording = false
            self.recordTimer?.invalidate()
            self.recordTimer = nil
            self.recordingStartTime = nil

            if isPlayable, let url = outputURL {
                // Iron Rule #11 guardrail: NEVER end backgroundTaskID here; wait for notifyBackgroundSaveCompleted()
                self.onRecordingFinished?(url, elapsed, wasInterrupted)
            } else {
                if let errorDescription {
                    self.onRecordingError?("录制出错：\(errorDescription)")
                }
                self.scanPendingRecoveryClips()
                self.endShortBackgroundTask()
            }
        }
    }

    // MARK: - Storage Estimation
    func estimatedRemainingRecordingMinutes(for preset: VideoFrameRate, bitratePreset: VideoBitratePreset? = nil) -> Int? {
        guard let freeBytes = availableDiskSpaceBytes() else { return nil }
        let chosenBitrate = bitratePreset ?? currentSnapshot().bitratePreset
        return computeRemainingMinutes(freeBytes: freeBytes, preset: preset, bitratePreset: chosenBitrate)
    }

    private func computeRemainingMinutes(freeBytes: Int64, preset: VideoFrameRate, bitratePreset: VideoBitratePreset) -> Int {
        let safetyFloorBytes: Int64 = 500 * 1024 * 1024
        let usableBytes = max(0, freeBytes - safetyFloorBytes)
        let bytesPerMinute = bitratePreset.estimatedBytesPerMinute(for: preset)
        guard bytesPerMinute > 0 else { return 0 }
        return max(0, Int(Double(usableBytes) / bytesPerMinute))
    }

    private func availableDiskSpaceBytes() -> Int64? {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory())
        if let values = try? homeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            if let important = values.volumeAvailableCapacityForImportantUsage {
                return important
            }
            if let standard = values.volumeAvailableCapacity {
                return Int64(standard)
            }
        }
        return nil
    }

    // MARK: - External Mic No-Signal Detection (Zero Recording Haptics — Iron Rule #8!)
    private func evaluateExternalMicSignalOnSessionQueue(avgDB: Float, peakDB: Float, segments: Int) {
        let transition = externalMicDetector.evaluate(
            avgDB: avgDB,
            peakDB: peakDB,
            segments: segments,
            alertEnabled: currentSnapshot().externalMicNoSignalAlert,
            isRecording: isRecordingOnSessionQueue
        )

        switch transition {
        case .unchanged:
            break
        case .becameNoSignal:
            // Pure UI/state alert — STRICTLY NO UINotificationFeedbackGenerator during recording (Iron Rule #8)!
            DispatchQueue.main.async {
                self.audioMeter.isExternalMicNoSignal = true
            }
        case .recovered, .disabledCleared:
            DispatchQueue.main.async {
                self.audioMeter.isExternalMicNoSignal = false
                self.audioMeter.isNoSignalAlertDismissed = false
            }
        }
    }

    // MARK: - Audio Metering Dispatch (audioDataQueue -> AudioMeterDSP -> single AudioMeterLevels publish)
    private func processAudioMeteringOnAudioQueue(_ sampleBuffer: CMSampleBuffer) {
        audioStateLock.lock()
        let recording = isRecordingForAudioQueue
        let isExternalMic = isExternalMicCachedForAudioQueue
        audioStateLock.unlock()

        let now = CFAbsoluteTimeGetCurrent()
        let minInterval: CFAbsoluteTime = recording ? 0.125 : 0.085
        let dt = now - lastMeterUpdateTime
        guard dt >= minInterval else { return }
        lastMeterUpdateTime = now

        guard let result = audioMeterDSP.process(sampleBuffer: sampleBuffer, now: now, dt: dt) else { return }

        if isExternalMic {
            sessionQueue.async { [weak self] in
                self?.evaluateExternalMicSignalOnSessionQueue(
                    avgDB: result.combinedAvgDB,
                    peakDB: result.combinedPeakDB,
                    segments: result.levels.activeSegments
                )
            }
        }

        let levels = result.levels
        DispatchQueue.main.async {
            if self.audioMeter.meterState.isSignificantlyDifferent(from: levels) {
                self.audioMeter.meterState = levels
            }
        }
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate & AVCaptureAudioDataOutputSampleBufferDelegate
extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        if output === videoDataOutput {
            // Runs strictly on writerQueue (Iron Rule #9: zero work in standby!)
            writerPipeline.handleVideoSampleBufferOnWriterQueue(sampleBuffer)
        } else if output === audioDataOutput {
            // Runs strictly on audioDataQueue
            // 1. Update stereo/mono vDSP PCM audio meter & DJI Mic silence detector (throttled 8~12Hz)
            processAudioMeteringOnAudioQueue(sampleBuffer)

            // 2. Cache source audio format, copy speech handler & check forwarding gate under a single lock (H-02)
            var shouldForward = false
            var speechHandler: ((CMSampleBuffer) -> Void)?
            if let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                audioStateLock.lock()
                if asbd.mSampleRate > 8000 { cachedAudioSampleRate = asbd.mSampleRate }
                if asbd.mChannelsPerFrame >= 1 { cachedAudioChannels = min(Int(asbd.mChannelsPerFrame), 2) }
                shouldForward = shouldForwardAudioToWriter
                speechHandler = speechAudioHandlerOnLock
                audioStateLock.unlock()
            } else {
                audioStateLock.lock()
                shouldForward = shouldForwardAudioToWriter
                speechHandler = speechAudioHandlerOnLock
                audioStateLock.unlock()
            }

            // 3. Feed audio directly to offline Voice-Follow speech recognizer outside the lock
            speechHandler?(sampleBuffer)

            // 4. Forward PCM to writerQueue only while recording (zero standby writerQueue dispatch!)
            guard shouldForward else { return }
            writerPipeline.enqueueAudioSampleBuffer(sampleBuffer)
        }
    }
}
