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
    private let clock: Clock = SystemClock()

    // MARK: - Capture Session & Isolated Live HUD Models (Iron Rule #7)
    let session = AVCaptureSession()
    let audioMeter = AudioMeterModel()
    let recordingTimer = RecordingTimerModel()
    let telemetryModel = CameraTelemetryModel()
    let diagnosticsService = RecordingDiagnosticsService()

    private let sessionQueue = DispatchQueue(label: "com.pureprompter.camera.session")
    private let writerQueue = DispatchQueue(label: "com.pureprompter.camera.writer", qos: .userInitiated)
    private let audioDataQueue = DispatchQueue(label: "com.pureprompter.camera.audio", qos: .userInitiated)
    private let telemetryQueue = DispatchQueue(label: "com.pureprompter.camera.telemetry", qos: .utility)

    // MARK: - Dedicated Single-Responsibility Collaborators (PP-001, PP-008, PP-009)
    private let startupCoordinator: CameraPermissionAndStartupCoordinator
    private lazy var sessionConfigurator = CaptureSessionConfigurator(sessionQueue: sessionQueue)
    private lazy var hardwareControl = CameraHardwareControlService(sessionQueue: sessionQueue)
    private let audioRouteCoordinator = CameraAudioRouteCoordinator()
    private let lifecycleCoordinator = RecordingLifecycleCoordinator()
    private lazy var writerPipeline = CaptureAssetWriterPipeline(writerQueue: writerQueue, clock: clock)
    private let pendingRecordingStore = PendingRecordingStore()
    private let audioMeterDSP = AudioMeterDSP() // Strictly accessed on audioDataQueue

    private var videoDevice: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private let videoDataOutput = AVCaptureVideoDataOutput()
    private let audioDataOutput = AVCaptureAudioDataOutput()
    private var systemPressureObservation: NSKeyValueObservation?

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
    private var recordingSequenceIDOnLock: UInt64 = 0
    private var activeRecordingIDOnLock: UInt64?
    private var lastStopReasonOnLock: String = "normal"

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
    private var isConfigured = false
    private var activeConfiguredFPS: Int = 60
    private var appliedFrameRateOnSessionQueue: VideoFrameRate?
    private var appliedLensOnSessionQueue: CameraLensOption?
    private var appliedMirrorOnSessionQueue: Bool?
    private var appliedFrontStabOnSessionQueue: Bool?
    private var appliedRearStabOnSessionQueue: RearStabilizationMode?
    private var appliedLockPortraitOnSessionQueue: Bool?
    private var appliedAllowBTAutoOnSessionQueue: Bool?

    // Live UI stopwatch state (strictly main thread; independent monotonic clock — never used for media duration!)
    private var recordingMonotonicStart: CFAbsoluteTime?
    private var recordTimer: Timer?
    private var telemetryTimer: DispatchSourceTimer?

    // MARK: - Published Low-Frequency State Only (Iron Rule #7: zero 1Hz timer or 8Hz Auto-ISO here!)
    @Published var isSessionRunning = false
    @Published var isStartingRecording = false
    @Published var isRecording = false
    @Published var permissionError: String?
    /// Lightweight user-visible error shown ONLY on genuine startup failure or runtime/interruption error (never shown during normal startup).
    @Published var cameraErrorMessage: String?
    // Diagnostic summary fields (CODE-05: plain properties instead of @Published — zero UI consumers, zero MainCameraView diff)
    var startupStatusText: String? = "等待激活相机..."
    var videoAuthSummary: String = "未检测"
    var audioAuthSummary: String = "未检测"
    var detectedCameraSummary: String = "未检测"
    @Published var availableLenses: [CameraLensOption] = CameraLensOption.allCases
    @Published var activeResolutionLabel: String = "4K 60P SDR"
    @Published var activeShutterLabel: String = "1/100s"
    @Published var activeKelvinLabel: String = "自动"
    /// Orphaned / interrupted fragmented clips found in `Application Support/PendingRecordings/`
    @Published var pendingRecoveryClips: [PendingRecoveryClip] = []

    /// Called when recording finishes with a playable file: (recordingID, fileURL, mediaDuration, wasInterrupted)
    var onRecordingFinished: ((UInt64, URL, TimeInterval, Bool) -> Void)?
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

    init(permissionProvider: CameraPermissionProviding = SystemCameraPermissionProvider()) {
        self.startupCoordinator = CameraPermissionAndStartupCoordinator(permissionProvider: permissionProvider)
        super.init()

        configureCollaboratorCallbacks()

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

        sessionConfigurator.detectPhysicalTelephotoZoom { [weak self] label, baseFactor in
            guard let self else { return }
            if self.telemetryModel.telephotoZoomDisplay != label {
                self.telemetryModel.telephotoZoomDisplay = label
            }
            if abs(self.telemetryModel.telephotoBaseFactor - baseFactor) >= 0.05 {
                self.telemetryModel.telephotoBaseFactor = baseFactor
            }
        }
        scanPendingRecoveryClips()
        startTelemetryTimer()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        systemPressureObservation?.invalidate()
        recordTimer?.invalidate()
        telemetryTimer?.cancel()
    }

    // MARK: - Diagnostics Export (PP-009)
    func exportDiagnosticSummaryText() -> String {
        diagnosticsService.exportSummaryText()
    }

    func exportDiagnosticSummaryJSONFileURL() throws -> URL {
        try diagnosticsService.exportSummaryJSONFileURL()
    }

    // MARK: - Collaborator Wiring
    private func configureCollaboratorCallbacks() {
        startupCoordinator.onDiagnosticsChanged = { [weak self] in
            self?.refreshDiagnostics()
        }

        startupCoordinator.onStateChanged = { [weak self] state in
            DispatchQueue.main.async {
                guard let self else { return }
                switch state {
                case .idle:
                    break
                case .requestingVideo:
                    self.permissionError = nil
                    self.cameraErrorMessage = nil
                    self.startupStatusText = "正在向系统请求相机权限..."
                case .requestingAudio:
                    self.permissionError = nil
                    self.cameraErrorMessage = nil
                    self.startupStatusText = "正在向系统请求麦克风权限..."
                case .startingSession:
                    self.permissionError = nil
                    self.cameraErrorMessage = nil
                    self.startupStatusText = "正在直连 4K 相机硬件..."
                case .running:
                    self.permissionError = nil
                    self.cameraErrorMessage = nil
                    self.startupStatusText = nil
                case .denied:
                    self.startupStatusText = nil
                    self.cameraErrorMessage = nil
                    self.permissionError = "相机权限已被拒绝，请在「设置 → 原感相机」中开启相机"
                case .failed(let message):
                    self.startupStatusText = message
                    self.cameraErrorMessage = message
                }
            }
        }

        startupCoordinator.onStartSessionRequested = { [weak self] _, completion in
            guard let self else {
                completion(false, nil)
                return
            }
            self.startSessionDirectly(with: self.currentSnapshot(), completion: completion)
        }

        sessionConfigurator.isLockPortraitEnabled = { [weak self] in
            self?.currentSnapshot().lockPortraitOrientation ?? true
        }
        sessionConfigurator.currentSettingsSnapshot = { [weak self] in
            self?.currentSnapshot() ?? CameraSettings().snapshot()
        }
        sessionConfigurator.onApplyCaptureRotationRequested = { [weak self] in
            guard let self else { return }
            self.sessionConfigurator.applyCaptureRotationAngleOnSessionQueue(
                videoDataOutput: self.videoDataOutput,
                isRecording: self.lifecycleCoordinator.isRecordingOnSessionQueue,
                lockPortrait: self.currentSnapshot().lockPortraitOrientation
            )
        }

        hardwareControl.onKelvinLabelChanged = { [weak self] label in
            DispatchQueue.main.async {
                self?.activeKelvinLabel = label
            }
        }
        hardwareControl.onExposureLabelsChanged = { [weak self] shutterLabel, isAutoShutter, isoLabel, overexposureWarning in
            DispatchQueue.main.async {
                guard let self else { return }
                self.activeShutterLabel = shutterLabel
                self.telemetryModel.isAutoShutter = isAutoShutter
                self.telemetryModel.activeISOLabel = isoLabel
                if let overexposureWarning, self.telemetryModel.antiFlickerOverexposureWarning != overexposureWarning {
                    self.telemetryModel.antiFlickerOverexposureWarning = overexposureWarning
                }
            }
        }
        hardwareControl.onISOLabelChanged = { [weak self] label in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.telemetryModel.activeISOLabel != label {
                    self.telemetryModel.activeISOLabel = label
                }
            }
        }
        hardwareControl.onOverexposureWarningChanged = { [weak self] flag in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.telemetryModel.antiFlickerOverexposureWarning != flag {
                    self.telemetryModel.antiFlickerOverexposureWarning = flag
                }
            }
        }
        hardwareControl.onAEAFLockChanged = { [weak self] locked in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.telemetryModel.isAEAFLocked != locked {
                    self.telemetryModel.isAEAFLocked = locked
                }
            }
        }
        hardwareControl.onZoomCached = { [weak self] zoom in
            guard let self else { return }
            self.stateLock.lock()
            self.cachedCurrentZoom = zoom
            self.stateLock.unlock()
            self.publishDeviceZoomIfSignificant(zoom)
        }

        audioRouteCoordinator.onRouteDiagnosticEvent = { [weak self] event in
            self?.diagnosticsService.recordAudioRouteEvent(event)
        }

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
            self?.finalizeRecordingLifecycle(result: result)
        }
    }

    // MARK: - Snapshot & Capability Helpers (Thread-Safe)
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

    private func setStopReason(_ reason: String) {
        stateLock.lock()
        lastStopReasonOnLock = reason
        stateLock.unlock()
    }

    private func consumeStopReason(defaultReason: String) -> String {
        stateLock.lock()
        let reason = lastStopReasonOnLock
        lastStopReasonOnLock = "normal"
        stateLock.unlock()
        return reason.isEmpty ? defaultReason : reason
    }

    private func publishDeviceZoomIfSignificant(_ zoom: CGFloat) {
        let rounded = (zoom * 10).rounded() / 10
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if abs(self.telemetryModel.currentDeviceZoomFactor - rounded) >= 0.05 {
                self.telemetryModel.currentDeviceZoomFactor = rounded
            }
        }
    }

    func allocateNextRecordingID() -> UInt64 {
        stateLock.lock()
        recordingSequenceIDOnLock += 1
        let id = recordingSequenceIDOnLock
        stateLock.unlock()
        return id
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
        publishDeviceZoomIfSignificant(curZ)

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
        let recoveryRecordingID = allocateNextRecordingID()
        let bgToken = beginBackgroundSaveTask(named: "PurePrompterRecoverPendingClip")
        Task {
            defer {
                self.endBackgroundSaveTask(bgToken)
            }
            do {
                _ = try await photoLibrary.saveVideoToPhotos(
                    fileURL: clip.url,
                    duration: 0,
                    recordingID: recoveryRecordingID
                )
                await MainActor.run {
                    self.pendingRecoveryClips.removeAll { $0.id == clip.id || $0.url == clip.url }
                    completion(true)
                }
            } catch {
                self.logger.error("Failed recovering pending clip \(clip.url.lastPathComponent): \(error.localizedDescription)")
                await MainActor.run {
                    completion(false)
                }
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

            let midRecordingStopFloorBytes: Int64 = 450 * 1024 * 1024
            if freeBytes < midRecordingStopFloorBytes {
                sessionQueue.async { [weak self] in
                    guard let self, self.lifecycleCoordinator.isRecordingOnSessionQueue else { return }
                    self.logger.error("Critically low disk space during recording (\(freeBytes) bytes); auto-stopping to preserve footage")
                    self.stateLock.lock()
                    let currentRecID = self.activeRecordingIDOnLock
                    self.stateLock.unlock()
                    self.diagnosticsService.recordLowStorageTriggered(forRecordingID: currentRecID)
                    self.setStopReason("lowDiskSpace")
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

    // MARK: - Preview Layer & Diagnostics
    func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        sessionConfigurator.attachPreviewLayer(layer) { [weak self] in
            self?.videoDevice
        }
    }

    func refreshDiagnostics() {
        let vStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let aStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let lenses = sessionConfigurator.discoverAvailableLenses()
        let activeLens = currentSnapshot().selectedLens
        let dev = sessionConfigurator.resolveDevice(for: activeLens) ?? sessionConfigurator.resolveDevice(for: .front)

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
                  !self.lifecycleCoordinator.isRecordingOnSessionQueue,
                  !self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue else { return }
            if respectUserAEAFLock && self.hardwareControl.isUserAEAFLockedOnSessionQueue {
                return
            }
            self.reapplyOpticalControlsOnSessionQueue(snapshot: self.currentSnapshot())
        }
    }

    private func reapplyOpticalControlsOnSessionQueue(snapshot: CameraSettingsSnapshot) {
        guard let device = videoDevice else { return }
        hardwareControl.applyWhiteBalance(on: device, snapshot: snapshot)
        applyExposureOnSessionQueue(on: device, snapshot: snapshot)
    }

    private func applyExposureOnSessionQueue(
        on device: AVCaptureDevice,
        snapshot: CameraSettingsSnapshot,
        preferredInitialISO: Float? = nil,
        autoISOStartDelay: TimeInterval = 0.12
    ) {
        hardwareControl.applyExposure(
            on: device,
            snapshot: snapshot,
            preferredInitialISO: preferredInitialISO,
            autoISOStartDelay: autoISOStartDelay,
            deviceProvider: { [weak self] in self?.videoDevice },
            snapshotProvider: { [weak self] in self?.currentSnapshot() ?? CameraSettings().snapshot() },
            isSessionRunningProvider: { [weak self] in self?.session.isRunning ?? false }
        )
    }

    // MARK: - Startup & Permission Flow (PP-001 Zero-Tap Serial Auth)
    func startSessionDirectly(with settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        startSessionDirectly(with: snap, completion: nil)
    }

    private func startSessionDirectly(
        with snap: CameraSettingsSnapshot,
        completion: ((Bool, String?) -> Void)?
    ) {
        refreshDiagnostics()
        startTelemetryTimer()

        DispatchQueue.main.async {
            self.permissionError = nil
            self.startupStatusText = "正在直连 4K 相机硬件..."
            self.telemetryModel.currentEVOffset = snap.exposureBias
        }

        sessionQueue.async { [weak self] in
            guard let self else {
                completion?(false, nil)
                return
            }
            self.lifecycleCoordinator.shouldPauseSessionAfterRecording = false
            self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue = false
            let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            let includeAudio = (audioStatus == .authorized || audioStatus == .notDetermined)

            if !self.isConfigured {
                self.audioRouteCoordinator.configureApplicationAudioSession()
                self.configureCaptureSession(snapshot: snap, includeAudio: includeAudio)
            } else {
                self.audioRouteCoordinator.configureApplicationAudioSession()
                self.audioRouteCoordinator.ensureAudioInputAttachedIfAuthorized(
                    session: self.session,
                    isConfigured: self.isConfigured,
                    currentAudioInput: &self.audioInput
                )
            }
            self.audioRouteCoordinator.applyPreferredAudioInput(allowBTAuto: snap.allowBluetoothHFPAuto)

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
                    self.cameraErrorMessage = nil
                    self.refreshAudioRouteInfo()
                    self.onCameraAndMicPermissionsReady?()
                } else {
                    let errMsg = "相机启动失败，请重试或检查系统相机权限"
                    self.startupStatusText = errMsg
                    if self.permissionError == nil {
                        self.cameraErrorMessage = errMsg
                    }
                }
            }

            completion?(running, running ? nil : "直连启动失败（请检查系统相机权限）")

            if running {
                self.scheduleDelayedOpticalReapply(after: 0.5)
            }
        }
    }

    /// Starts camera with automatic serial `camera -> microphone` authorization (PP-001).
    /// Keeps `forcePrompt` parameter for API compatibility, always auto-prompting on `.notDetermined` to prevent deadlocks.
    func start(with settings: CameraSettings, forcePrompt: Bool = true) {
        _ = updateSnapshot(from: settings)
        startupCoordinator.start(autoPrompt: true)
    }

    func stop() {
        stopTelemetryTimer()
        startupCoordinator.markSessionStopped()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.hardwareControl.cancelPendingFocusRestore()

            if self.lifecycleCoordinator.isRecordingOnSessionQueue {
                self.lifecycleCoordinator.shouldPauseSessionAfterRecording = true
                self.setStopReason("stopCalled")
                self.writerPipeline.finish(wasInterrupted: false)
            } else {
                self.lifecycleCoordinator.shouldPauseSessionAfterRecording = false
                DispatchQueue.main.async {
                    self.recordTimer?.invalidate()
                    self.recordTimer = nil
                    self.isStartingRecording = false
                }
                self.pauseSessionAndTimersOnSessionQueue()
            }
        }
    }

    // MARK: - Playback Mode (Cools Camera, Preserves Optical Snapshot & Forces Built-in Speaker)
    func enterPlaybackMode() {
        stopTelemetryTimer()
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard !self.lifecycleCoordinator.isRecordingOnSessionQueue,
                  !self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue else { return }
            self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue = true
            self.hardwareControl.stopAutoISOLoop()
            self.resetExternalMicSilenceWindowOnSessionQueue(clearHistory: true)

            self.lifecycleCoordinator.capturePrePlaybackOpticalState(
                device: self.videoDevice,
                isUserAEAFLocked: self.hardwareControl.isUserAEAFLockedOnSessionQueue,
                clampedGains: { [weak self] gains, maxGain in
                    self?.hardwareControl.clampedGains(gains, maxGain: maxGain) ?? gains
                }
            )

            if self.session.isRunning {
                self.session.stopRunning()
            }

            self.audioRouteCoordinator.configurePlaybackSpeakerAudioSession()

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
            guard self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue else { return }
            self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue = false

            let latest = self.currentSnapshot()
            self.audioRouteCoordinator.restoreFromPlaybackAudioSession(allowBTAuto: latest.allowBluetoothHFPAuto)

            guard self.isConfigured else { return }
            self.audioRouteCoordinator.ensureAudioInputAttachedIfAuthorized(
                session: self.session,
                isConfigured: self.isConfigured,
                currentAudioInput: &self.audioInput
            )

            if !self.session.isRunning {
                self.session.startRunning()
            }

            let running = self.session.isRunning
            if running {
                if let device = self.videoDevice {
                    self.sessionConfigurator.configureVideoDataConnection(
                        videoDataOutput: self.videoDataOutput,
                        device: device,
                        snapshot: latest
                    )
                }
                self.resetExternalMicSilenceWindowOnSessionQueue(clearHistory: true)
                let saved = self.lifecycleCoordinator.consumePrePlaybackOpticalState()

                if let device = self.videoDevice, let saved, saved.deviceUniqueID == device.uniqueID {
                    self.restorePrePlaybackOpticalState(saved, on: device, snapshot: latest)
                } else if !self.hardwareControl.isUserAEAFLockedOnSessionQueue {
                    self.scheduleDelayedOpticalReapply(after: 0.25)
                }
            }

            DispatchQueue.main.async {
                self.isSessionRunning = running
                if running {
                    self.startupStatusText = nil
                    self.cameraErrorMessage = nil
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
        let lockedOptical = hardwareControl.withLockedDevice(device, context: "restorePrePlaybackOpticalState.optical") { dev in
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
                dev.setWhiteBalanceModeLocked(with: self.hardwareControl.clampedGains(gains, maxGain: dev.maxWhiteBalanceGain), completionHandler: nil)
            }
        }
        if lockedOptical, let appliedZoom {
            stateLock.lock()
            cachedCurrentZoom = appliedZoom
            stateLock.unlock()
            publishDeviceZoomIfSignificant(appliedZoom)
        }

        hardwareControl.applyWhiteBalance(on: device, snapshot: snapshot)

        if saved.wasUserAEAFLocked && hardwareControl.isUserAEAFLockedOnSessionQueue {
            hardwareControl.restoreLockedAEAFAfterPlayback(
                on: device,
                savedExposureDuration: saved.exposureDuration,
                restoredISO: restoredISO,
                snapshot: snapshot
            )
            return
        }

        if snapshot.antiFlicker50Hz {
            applyExposureOnSessionQueue(on: device, snapshot: snapshot, preferredInitialISO: restoredISO, autoISOStartDelay: 0.28)
        } else {
            applyExposureOnSessionQueue(on: device, snapshot: snapshot)
        }
    }

    // MARK: - Foreground / Background Lifecycle (H-03 + Iron Rule #11 Guardrail)
    func handleEnterBackground() {
        lifecycleCoordinator.beginShortBackgroundTaskSynchronouslyIfMain()
        stopTelemetryTimer()
        startupCoordinator.markSessionStopped()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.isConfigured else {
                self.lifecycleCoordinator.endShortBackgroundTask()
                return
            }

            if self.lifecycleCoordinator.isRecordingOnSessionQueue {
                self.lifecycleCoordinator.shouldPauseSessionAfterRecording = true
                self.setStopReason("backgrounded")
                self.writerPipeline.finish(wasInterrupted: true) { [weak self] in
                    self?.sessionQueue.async { [weak self] in
                        guard let self else { return }
                        if !self.lifecycleCoordinator.isRecordingOnSessionQueue && self.lifecycleCoordinator.shouldPauseSessionAfterRecording {
                            self.lifecycleCoordinator.shouldPauseSessionAfterRecording = false
                            self.pauseSessionAndTimersOnSessionQueue()
                            self.lifecycleCoordinator.endShortBackgroundTask()
                        }
                    }
                }
            } else {
                self.lifecycleCoordinator.shouldPauseSessionAfterRecording = false
                self.pauseSessionAndTimersOnSessionQueue()
                self.lifecycleCoordinator.endShortBackgroundTask()
            }
        }
    }

    func handleEnterForeground(with settings: CameraSettings) {
        _ = updateSnapshot(from: settings)
        refreshDiagnostics()
        scanPendingRecoveryClips()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.lifecycleCoordinator.shouldPauseSessionAfterRecording = false
            self.lifecycleCoordinator.endShortBackgroundTask()

            guard self.isConfigured else {
                // Returning from System Settings / fresh launch: automatically re-evaluate & recover (PP-001)
                DispatchQueue.main.async {
                    self.startupCoordinator.refreshAfterReturningFromSettings()
                }
                return
            }

            if self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue {
                return
            }

            let latest = self.currentSnapshot()
            self.startTelemetryTimer()
            self.audioRouteCoordinator.configureApplicationAudioSession()
            self.audioRouteCoordinator.ensureAudioInputAttachedIfAuthorized(
                session: self.session,
                isConfigured: self.isConfigured,
                currentAudioInput: &self.audioInput
            )
            self.audioRouteCoordinator.applyPreferredAudioInput(allowBTAuto: latest.allowBluetoothHFPAuto)

            let wasRunning = self.session.isRunning
            if !wasRunning {
                self.session.startRunning()
            }

            let running = self.session.isRunning
            if running {
                self.resetExternalMicSilenceWindowOnSessionQueue(clearHistory: true)
                if !self.lifecycleCoordinator.isRecordingOnSessionQueue && !self.hardwareControl.isUserAEAFLockedOnSessionQueue {
                    self.reapplyOpticalControlsOnSessionQueue(snapshot: latest)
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
        hardwareControl.stopAutoISOLoop()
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

    /// Acquires an independent token for a queued Photos library save operation (CODE-02).
    func beginBackgroundSaveTask(named name: String = "PurePrompterPhotosSave") -> UUID {
        lifecycleCoordinator.beginBackgroundOperation(named: name)
    }

    /// Releases a specific queued Photos save background task token (CODE-02).
    func endBackgroundSaveTask(_ token: UUID?) {
        lifecycleCoordinator.endBackgroundOperation(token)
    }

    /// Call from UI layer strictly AFTER PhotoLibraryManager.saveVideoToPhotos finishes committing (Iron Rule #11).
    func notifyBackgroundSaveCompleted() {
        lifecycleCoordinator.endShortBackgroundTask()
    }

    func endShortBackgroundTask() {
        lifecycleCoordinator.endShortBackgroundTask()
    }

    // MARK: - Audio Readiness & Route Control (Iron Rule #8)
    func checkAudioReadyForRecording(completion: @escaping (AudioReadinessStatus) -> Void) {
        sessionQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(.noAudioInput) }
                return
            }
            self.audioRouteCoordinator.ensureAudioInputAttachedIfAuthorized(
                session: self.session,
                isConfigured: self.isConfigured,
                currentAudioInput: &self.audioInput
            )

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
            if let warnMicName = self.audioRouteCoordinator.noSignalWarningMicName(alertEnabled: alertEnabled) {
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
                self.audioRouteCoordinator.disableSilenceAlert()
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
        audioRouteCoordinator.resetSilenceWindow(clearHistory: clearHistory)
        DispatchQueue.main.async {
            if self.audioMeter.isExternalMicNoSignal {
                self.audioMeter.isExternalMicNoSignal = false
            }
        }
    }

    func selectAudioInput(uid: String?) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.audioRouteCoordinator.setManualPreferredInputUID(uid)
            DispatchQueue.main.async {
                self.audioMeter.preferredInputUID = uid
            }
            guard !self.lifecycleCoordinator.isRecordingOnSessionQueue && !self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue else {
                self.refreshAudioRouteInfo()
                return
            }
            self.audioRouteCoordinator.configureApplicationAudioSession()
            self.audioRouteCoordinator.applyPreferredAudioInput(allowBTAuto: self.currentSnapshot().allowBluetoothHFPAuto)

            if self.isConfigured && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                self.audioRouteCoordinator.rebindAudioInput(
                    session: self.session,
                    isRecording: self.lifecycleCoordinator.isRecordingOnSessionQueue,
                    currentAudioInput: &self.audioInput
                )
            }

            self.refreshAudioRouteInfo()
            DispatchQueue.main.async {
                self.onAudioRouteSwitched?()
            }

            self.sessionQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, !self.lifecycleCoordinator.isRecordingOnSessionQueue, !self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue else { return }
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
            if !self.lifecycleCoordinator.isRecordingOnSessionQueue && !self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue {
                self.audioRouteCoordinator.configureApplicationAudioSession()
            }
            self.refreshAudioRouteInfo()
        }
    }

    func refreshAudioRouteInfo() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let snap = self.audioRouteCoordinator.refreshRouteSnapshot()

            self.audioStateLock.lock()
            self.isExternalMicCachedForAudioQueue = snap.isExternal
            self.audioStateLock.unlock()

            if snap.routeChanged {
                DispatchQueue.main.async {
                    self.audioMeter.isExternalMicNoSignal = false
                    self.audioMeter.isNoSignalAlertDismissed = false
                }
            }

            DispatchQueue.main.async {
                if self.audioMeter.micName != snap.displayName {
                    self.audioMeter.micName = snap.displayName
                }
                if self.audioMeter.isExternalMic != snap.isExternal {
                    self.audioMeter.isExternalMic = snap.isExternal
                }
                if self.audioMeter.micKind != snap.kind {
                    self.audioMeter.micKind = snap.kind
                }
                if self.audioMeter.activeInputUID != snap.activeUID {
                    self.audioMeter.activeInputUID = snap.activeUID
                }
                if self.audioMeter.availableInputs != snap.availableInputs {
                    self.audioMeter.availableInputs = snap.availableInputs
                }
            }
        }
    }

    private func handleExternalAudioHotPlugOnSessionQueue() {
        sessionQueue.async { [weak self] in
            guard let self else { return }

            if self.lifecycleCoordinator.isRecordingOnSessionQueue || self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue {
                self.refreshAudioRouteInfo()
                return
            }

            self.audioRouteCoordinator.configureApplicationAudioSession()
            self.audioRouteCoordinator.applyPreferredAudioInput(allowBTAuto: self.currentSnapshot().allowBluetoothHFPAuto)

            if self.audioRouteCoordinator.shouldRebindForHotPlug(isConfigured: self.isConfigured) {
                self.audioRouteCoordinator.rebindAudioInput(
                    session: self.session,
                    isRecording: self.lifecycleCoordinator.isRecordingOnSessionQueue,
                    currentAudioInput: &self.audioInput
                )
            }

            self.refreshAudioRouteInfo()
            DispatchQueue.main.async {
                self.onAudioRouteSwitched?()
            }

            self.sessionQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, !self.lifecycleCoordinator.isRecordingOnSessionQueue, !self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue else { return }
                self.audioRouteCoordinator.applyPreferredAudioInput(allowBTAuto: self.currentSnapshot().allowBluetoothHFPAuto)
                if self.audioRouteCoordinator.shouldRebindAfterSettle(isConfigured: self.isConfigured) {
                    self.audioRouteCoordinator.rebindAudioInput(
                        session: self.session,
                        isRecording: self.lifecycleCoordinator.isRecordingOnSessionQueue,
                        currentAudioInput: &self.audioInput
                    )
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

    // MARK: - System Notifications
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
                if self.lifecycleCoordinator.isRecordingOnSessionQueue {
                    self.logger.warning("AVAudioSession interrupted during recording; finalizing clip safely")
                    self.setStopReason("audioInterrupted")
                    self.writerPipeline.finish(wasInterrupted: true)
                }
            }
            DispatchQueue.main.async {
                self.onSessionInterrupted?()
            }
        } else if type == .ended {
            sessionQueue.async { [weak self] in
                guard let self, self.isConfigured, !self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue else { return }
                self.audioRouteCoordinator.configureApplicationAudioSession()
                self.audioRouteCoordinator.applyPreferredAudioInput(allowBTAuto: self.currentSnapshot().allowBluetoothHFPAuto)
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
            if self.lifecycleCoordinator.isRecordingOnSessionQueue {
                self.setStopReason("mediaServicesReset")
                self.writerPipeline.finish(wasInterrupted: true)
            }
            guard self.isConfigured, !self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue else { return }
            self.audioRouteCoordinator.configureApplicationAudioSession()
            self.audioRouteCoordinator.applyPreferredAudioInput(allowBTAuto: self.currentSnapshot().allowBluetoothHFPAuto)
            self.audioRouteCoordinator.rebindAudioInput(
                session: self.session,
                isRecording: self.lifecycleCoordinator.isRecordingOnSessionQueue,
                currentAudioInput: &self.audioInput
            )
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

    @objc private func handleSessionRuntimeError(_ notification: Notification) {
        guard let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError else { return }
        logger.error("AVCaptureSession runtime error: \(error.localizedDescription)")
        let errMsg = "相机运行异常：\(error.localizedDescription)"
        DispatchQueue.main.async {
            self.startupStatusText = errMsg
            self.cameraErrorMessage = errMsg
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.lifecycleCoordinator.isRecordingOnSessionQueue {
                self.setStopReason("sessionRuntimeError")
                self.writerPipeline.finish(wasInterrupted: true)
            }
            self.sessionQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, !self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue else { return }
                if !self.session.isRunning {
                    self.session.startRunning()
                    let running = self.session.isRunning
                    DispatchQueue.main.async {
                        self.isSessionRunning = running
                        if running {
                            self.startupStatusText = nil
                            self.cameraErrorMessage = nil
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
            if self.lifecycleCoordinator.isRecordingOnSessionQueue {
                self.setStopReason("sessionInterrupted")
                self.writerPipeline.finish(wasInterrupted: true)
            }
        }
        DispatchQueue.main.async {
            self.startupStatusText = "相机被系统暂时中断..."
            self.cameraErrorMessage = "相机被系统暂时中断，等待恢复..."
            self.onSessionInterrupted?()
        }
    }

    @objc private func handleSessionInterruptionEnded(_ notification: Notification) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.isConfigured else {
                DispatchQueue.main.async {
                    self.startupStatusText = nil
                    self.cameraErrorMessage = nil
                }
                return
            }

            if self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue {
                DispatchQueue.main.async {
                    self.startupStatusText = nil
                    self.cameraErrorMessage = nil
                }
                return
            }

            let latest = self.currentSnapshot()
            self.lifecycleCoordinator.shouldPauseSessionAfterRecording = false
            self.audioRouteCoordinator.configureApplicationAudioSession()
            self.audioRouteCoordinator.ensureAudioInputAttachedIfAuthorized(
                session: self.session,
                isConfigured: self.isConfigured,
                currentAudioInput: &self.audioInput
            )
            self.audioRouteCoordinator.applyPreferredAudioInput(allowBTAuto: latest.allowBluetoothHFPAuto)

            if !self.session.isRunning {
                self.session.startRunning()
            }

            let running = self.session.isRunning
            if running {
                if let device = self.videoDevice {
                    self.sessionConfigurator.configureVideoDataConnection(
                        videoDataOutput: self.videoDataOutput,
                        device: device,
                        snapshot: latest
                    )
                }
                self.resetExternalMicSilenceWindowOnSessionQueue(clearHistory: true)
                if !self.lifecycleCoordinator.isRecordingOnSessionQueue && !self.hardwareControl.isUserAEAFLockedOnSessionQueue {
                    self.reapplyOpticalControlsOnSessionQueue(snapshot: latest)
                }
            }

            DispatchQueue.main.async {
                self.isSessionRunning = running
                self.startupStatusText = nil
                if running {
                    self.cameraErrorMessage = nil
                    self.refreshAudioRouteInfo()
                }
            }

            if running {
                self.scheduleDelayedOpticalReapply(after: 0.35, respectUserAEAFLock: true)
            }
        }
    }

    // MARK: - Session Configuration & Lens Switching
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
        let formatResult = sessionConfigurator.configureBestSDRFormatInsideConfiguration(
            session: session,
            device: device,
            targetPreset: snapshot.frameRate,
            zoomFactor: lens.targetZoomFactor,
            withLockedDevice: { [weak self] dev, ctx, body in
                self?.hardwareControl.withLockedDevice(dev, context: ctx, body) ?? false
            }
        )
        sessionConfigurator.configureVideoDataConnection(videoDataOutput: videoDataOutput, device: device, snapshot: snapshot)
        session.commitConfiguration()

        activeConfiguredFPS = formatResult.actualFPS
        DispatchQueue.main.async {
            self.activeResolutionLabel = formatResult.resolutionLabel
        }
        recordAppliedHardwareStateOnSessionQueue(snapshot: snapshot, lens: lens)
        updateCachedCapabilitiesOnSessionQueue(for: device)
    }

    private func configureCaptureSession(snapshot: CameraSettingsSnapshot, includeAudio: Bool) {
        session.beginConfiguration()
        session.usesApplicationAudioSession = true
        session.automaticallyConfiguresApplicationAudioSession = false
        session.automaticallyConfiguresCaptureDeviceForWideColor = false

        let targetLens = snapshot.selectedLens
        guard let device = sessionConfigurator.resolveDevice(for: targetLens) ?? sessionConfigurator.resolveDevice(for: .front) else {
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
            audioRouteCoordinator.addAudioInputInsideConfigurationIfNeeded(
                session: session,
                currentAudioInput: &audioInput
            )
        }

        videoDataOutput.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ]
        videoDataOutput.alwaysDiscardsLateVideoFrames = true
        videoDataOutput.setSampleBufferDelegate(self, queue: writerQueue)
        if session.canAddOutput(videoDataOutput) {
            session.addOutput(videoDataOutput)
        }

        audioDataOutput.setSampleBufferDelegate(self, queue: audioDataQueue)
        if session.canAddOutput(audioDataOutput) {
            session.addOutput(audioDataOutput)
        }

        let formatResult = sessionConfigurator.configureBestSDRFormatInsideConfiguration(
            session: session,
            device: device,
            targetPreset: snapshot.frameRate,
            zoomFactor: targetLens.targetZoomFactor,
            withLockedDevice: { [weak self] dev, ctx, body in
                self?.hardwareControl.withLockedDevice(dev, context: ctx, body) ?? false
            }
        )
        sessionConfigurator.configureVideoDataConnection(videoDataOutput: videoDataOutput, device: device, snapshot: snapshot)
        session.commitConfiguration()

        isConfigured = true
        activeConfiguredFPS = formatResult.actualFPS
        DispatchQueue.main.async {
            self.activeResolutionLabel = formatResult.resolutionLabel
        }
        recordAppliedHardwareStateOnSessionQueue(snapshot: snapshot, lens: targetLens, includeAudioPolicy: true)
        updateCachedCapabilitiesOnSessionQueue(for: device)
        sessionConfigurator.rebuildRotationCoordinatorIfLayerAttached(for: device)
    }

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
                if restoreExposure && self.session.isRunning, let device = self.videoDevice {
                    self.applyExposureOnSessionQueue(on: device, snapshot: snap)
                }
                DispatchQueue.main.async {
                    settings.selectedLens = previousLens
                    onFailure?(previousLens)
                }
            }

            guard self.isConfigured, !self.lifecycleCoordinator.isRecordingOnSessionQueue else {
                rollbackToPreviousLens(restoreExposure: false)
                return
            }
            guard let targetDevice = self.sessionConfigurator.resolveDevice(for: lens) else {
                rollbackToPreviousLens(restoreExposure: false)
                return
            }

            self.hardwareControl.resetForLensSwitch()

            let isSamePhysicalDevice = (self.videoDevice?.uniqueID == targetDevice.uniqueID)
            if isSamePhysicalDevice {
                self.hardwareControl.applyZoomFactor(lens.targetZoomFactor, to: targetDevice)
                self.sessionConfigurator.configureVideoDataConnection(
                    videoDataOutput: self.videoDataOutput,
                    device: targetDevice,
                    snapshot: snap
                )
                self.appliedLensOnSessionQueue = lens
                self.updateCachedCapabilitiesOnSessionQueue(for: targetDevice)
                if self.session.isRunning {
                    self.applyExposureOnSessionQueue(on: targetDevice, snapshot: snap)
                }
                return
            }

            do {
                let newInput = try AVCaptureDeviceInput(device: targetDevice)

                self.sessionConfigurator.resetPortraitBaselineOnSessionQueue()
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

                let formatResult = self.sessionConfigurator.configureBestSDRFormatInsideConfiguration(
                    session: self.session,
                    device: targetDevice,
                    targetPreset: snap.frameRate,
                    zoomFactor: lens.targetZoomFactor,
                    withLockedDevice: { [weak self] dev, ctx, body in
                        self?.hardwareControl.withLockedDevice(dev, context: ctx, body) ?? false
                    }
                )
                self.sessionConfigurator.configureVideoDataConnection(videoDataOutput: self.videoDataOutput, device: targetDevice, snapshot: snap)
                self.session.commitConfiguration()

                self.activeConfiguredFPS = formatResult.actualFPS
                DispatchQueue.main.async {
                    self.activeResolutionLabel = formatResult.resolutionLabel
                }
                self.recordAppliedHardwareStateOnSessionQueue(snapshot: snap, lens: lens)
                self.updateCachedCapabilitiesOnSessionQueue(for: targetDevice)
                self.sessionConfigurator.rebuildRotationCoordinatorIfLayerAttached(for: targetDevice)
                self.scheduleDelayedOpticalReapply(after: 0.3)
            } catch {
                self.logger.error("Failed to switch lens to \(lens.rawValue): \(error.localizedDescription)")
                rollbackToPreviousLens(restoreExposure: true)
            }
        }
    }

    // MARK: - Pro Gesture Controls (Focus / AE-AF Lock / Pinch Zoom / Live EV)
    func currentZoomFactor() -> CGFloat {
        stateLock.lock()
        let z = cachedCurrentZoom
        stateLock.unlock()
        return z
    }

    @discardableResult
    func focusAndExpose(at devicePoint: CGPoint) -> Bool {
        stateLock.lock()
        let canFocus = cachedSupportsFocusPOI
        let canExpose = cachedSupportsExposurePOI
        stateLock.unlock()

        guard canFocus || canExpose else { return false }

        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            self.hardwareControl.focusAndExpose(
                at: devicePoint,
                on: device,
                snapshot: self.currentSnapshot(),
                isRecording: self.lifecycleCoordinator.isRecordingOnSessionQueue,
                currentDeviceProvider: { [weak self] in self?.videoDevice },
                currentSnapshotProvider: { [weak self] in self?.currentSnapshot() ?? CameraSettings().snapshot() },
                isSessionRunningProvider: { [weak self] in self?.session.isRunning ?? false }
            )
        }
        return true
    }

    @discardableResult
    func lockFocusAndExposure(at devicePoint: CGPoint) -> Bool {
        stateLock.lock()
        let canPOI = cachedSupportsFocusPOI || cachedSupportsExposurePOI
        let canLock = cachedSupportsFocusLock || cachedSupportsExposureLock
        stateLock.unlock()

        guard canPOI && canLock else { return false }

        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            self.hardwareControl.lockFocusAndExposure(at: devicePoint, on: device, snapshot: self.currentSnapshot())
        }
        return true
    }

    func unlockFocusAndExposure() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            self.hardwareControl.unlockFocusAndExposure(
                on: device,
                snapshot: self.currentSnapshot(),
                isRecording: self.lifecycleCoordinator.isRecordingOnSessionQueue,
                isSessionRunning: self.session.isRunning,
                deviceProvider: { [weak self] in self?.videoDevice },
                snapshotProvider: { [weak self] in self?.currentSnapshot() ?? CameraSettings().snapshot() },
                isSessionRunningProvider: { [weak self] in self?.session.isRunning ?? false }
            )
        }
    }

    func setPinchZoom(factor: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            self.hardwareControl.setPinchZoom(factor: factor, on: device)
        }
    }

    /// Smoothly ramps (or snaps) the active rear camera back to its native baseline optical zoom factor (UI-05).
    func resetZoomToActiveLensDefault(for lens: CameraLensOption, smooth: Bool = true) {
        guard !lens.isFront else { return }
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            self.hardwareControl.rampOrApplyZoomFactor(lens.targetZoomFactor, to: device, smooth: smooth)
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
            guard let self, self.isConfigured, self.session.isRunning, !self.lifecycleCoordinator.isRecordingOnSessionQueue,
                  let device = self.videoDevice else { return }
            self.hardwareControl.applyExposureBias(
                clamped,
                on: device,
                snapshot: updatedSnap,
                deviceProvider: { [weak self] in self?.videoDevice },
                snapshotProvider: { [weak self] in self?.currentSnapshot() ?? CameraSettings().snapshot() },
                isSessionRunningProvider: { [weak self] in self?.session.isRunning ?? false }
            )
        }
    }

    /// Legacy v1.x focus entry forwarding to `focusAndExpose(at:)`.
    func focus(at devicePoint: CGPoint) {
        _ = focusAndExpose(at: devicePoint)
    }

    // MARK: - Live Pro Settings (Iron Rule #4)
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

            if !self.lifecycleCoordinator.isRecordingOnSessionQueue {
                if formatChanged {
                    self.applyFormatAndConnectionOnSessionQueue(device: device, snapshot: snap, lens: snap.selectedLens)
                } else if connectionChanged {
                    self.sessionConfigurator.configureVideoDataConnection(videoDataOutput: self.videoDataOutput, device: device, snapshot: snap)
                    self.appliedMirrorOnSessionQueue = snap.mirrorRecordedVideo
                    self.appliedFrontStabOnSessionQueue = snap.frontVideoStabilization
                    self.appliedRearStabOnSessionQueue = snap.rearStabilization
                    self.appliedLockPortraitOnSessionQueue = snap.lockPortraitOrientation
                }

                if audioPolicyChanged && !self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue {
                    self.appliedAllowBTAutoOnSessionQueue = snap.allowBluetoothHFPAuto
                    self.audioRouteCoordinator.applyPreferredAudioInput(allowBTAuto: snap.allowBluetoothHFPAuto)
                    if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                        self.audioRouteCoordinator.rebindAudioInput(
                            session: self.session,
                            isRecording: self.lifecycleCoordinator.isRecordingOnSessionQueue,
                            currentAudioInput: &self.audioInput
                        )
                    }
                    self.refreshAudioRouteInfo()
                }
            }

            if self.session.isRunning && !self.lifecycleCoordinator.isRecordingOnSessionQueue {
                if prev.wbMode != snap.wbMode || abs(prev.wbKelvin - snap.wbKelvin) > 0.5 || abs(prev.wbTint - snap.wbTint) > 0.5 {
                    self.hardwareControl.applyWhiteBalance(on: device, snapshot: snap)
                }
                if !self.hardwareControl.isUserAEAFLockedOnSessionQueue && (formatChanged || prev.antiFlicker50Hz != snap.antiFlicker50Hz || prev.lockISO != snap.lockISO || abs(prev.exposureBias - snap.exposureBias) > 0.01) {
                    self.applyExposureOnSessionQueue(on: device, snapshot: snap)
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
            guard let self, self.isConfigured, self.session.isRunning, !self.lifecycleCoordinator.isRecordingOnSessionQueue,
                  let device = self.videoDevice else { return }
            self.hardwareControl.applyWhiteBalanceLive(on: device, snapshot: snap)
        }
    }

    func lockCurrentWhiteBalance(into settings: CameraSettings) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            self.hardwareControl.lockCurrentWhiteBalance(on: device) { roundedK, roundedTint in
                DispatchQueue.main.async {
                    settings.wbKelvin = roundedK
                    settings.wbTint = roundedTint
                    settings.wbMode = .lockedCurrent
                    _ = self.updateSnapshot(from: settings)
                    self.activeKelvinLabel = "\(Int(roundedK))K 锁"
                }
            }
        }
    }

    func applyExposureLive(_ settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.session.isRunning, !self.lifecycleCoordinator.isRecordingOnSessionQueue,
                  let device = self.videoDevice else { return }
            self.applyExposureOnSessionQueue(on: device, snapshot: snap)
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
            guard let self, self.isConfigured, self.session.isRunning, !self.lifecycleCoordinator.isRecordingOnSessionQueue,
                  let device = self.videoDevice else { return }
            self.hardwareControl.applyExposureBias(
                snap.exposureBias,
                on: device,
                snapshot: snap,
                deviceProvider: { [weak self] in self?.videoDevice },
                snapshotProvider: { [weak self] in self?.currentSnapshot() ?? CameraSettings().snapshot() },
                isSessionRunningProvider: { [weak self] in self?.session.isRunning ?? false }
            )
        }
    }

    func applyVideoConnectionSettings(_ settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice, self.isConfigured, !self.lifecycleCoordinator.isRecordingOnSessionQueue else { return }
            self.sessionConfigurator.configureVideoDataConnection(videoDataOutput: self.videoDataOutput, device: device, snapshot: snap)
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
            self.sessionConfigurator.applyCaptureRotationAngleOnSessionQueue(
                videoDataOutput: self.videoDataOutput,
                isRecording: self.lifecycleCoordinator.isRecordingOnSessionQueue,
                lockPortrait: snap.lockPortraitOrientation
            )
        }
    }

    func applyAudioRoutePolicy(_ settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        sessionQueue.async { [weak self] in
            guard let self, !self.lifecycleCoordinator.isRecordingOnSessionQueue, !self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue else { return }
            self.appliedAllowBTAutoOnSessionQueue = snap.allowBluetoothHFPAuto
            self.audioRouteCoordinator.applyPreferredAudioInput(allowBTAuto: snap.allowBluetoothHFPAuto)
            if self.isConfigured && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                self.audioRouteCoordinator.rebindAudioInput(
                    session: self.session,
                    isRecording: self.lifecycleCoordinator.isRecordingOnSessionQueue,
                    currentAudioInput: &self.audioInput
                )
            }
            self.refreshAudioRouteInfo()
        }
    }

    func applyBitratePreset(_ settings: CameraSettings) {
        _ = updateSnapshot(from: settings)
        triggerImmediateTelemetryRefresh()
    }

    // MARK: - Recording Control (Native 4K SDR HEVC AVAssetWriter Pipeline)
    func startRecording(settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        DispatchQueue.main.async {
            self.isStartingRecording = true
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard !self.lifecycleCoordinator.isRecordingOnSessionQueue && !self.lifecycleCoordinator.isInPlaybackModeOnSessionQueue else {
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
            var lowStorageWarnedBeforeStart = false
            if let freeBytes = self.availableDiskSpaceBytes() {
                let freeMB = max(0, freeBytes / (1024 * 1024))
                if freeBytes < minHardLimitBytes {
                    // Pre-record storage block MUST NOT overwrite the previous completed recording's diagnostic summary.
                    DispatchQueue.main.async {
                        self.isStartingRecording = false
                        self.onRecordingError?("手机剩余空间不足 500MB（约 \(freeMB)MB），无法录制视频，请先清理存储")
                    }
                    return
                } else if freeBytes < lowWarningThresholdBytes {
                    lowStorageWarnedBeforeStart = true
                    DispatchQueue.main.async {
                        self.onLowDiskSpaceWarning?("⚠️ 手机剩余空间不足 1GB（约 \(freeMB)MB），请尽快清理以防录影中断")
                    }
                }
            }

            if self.appliedFrameRateOnSessionQueue != snap.frameRate {
                self.applyFormatAndConnectionOnSessionQueue(device: device, snapshot: snap, lens: snap.selectedLens)
            }

            self.hardwareControl.lockColorAndExposureForRecordingIfNeeded(on: device, snapshot: snap)
            self.sessionConfigurator.configureVideoDataConnection(videoDataOutput: self.videoDataOutput, device: device, snapshot: snap)

            let outputURL = self.pendingRecordingStore.makeNewOutputURL()
            let recordingID = self.allocateNextRecordingID()
            self.stateLock.lock()
            self.activeRecordingIDOnLock = recordingID
            self.activeRecordingURLOnLock = outputURL
            self.lastStopReasonOnLock = "normal"
            self.stateLock.unlock()

            self.lifecycleCoordinator.isRecordingOnSessionQueue = true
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

            let resLabel = snap.frameRate.is4K ? "4K \(actualFPS)P SDR" : "1080P \(actualFPS)P SDR"
            self.diagnosticsService.beginRecordingTrace(
                recordingID: recordingID,
                lens: snap.selectedLens.rawValue,
                resolutionLabel: resLabel,
                requestedFPS: snap.frameRate.actualFPS,
                actualFPS: actualFPS,
                targetBitrateBps: scaledBitrate,
                thermalState: ProcessInfo.processInfo.thermalState,
                lowStorageTriggered: lowStorageWarnedBeforeStart
            )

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
            guard let self, self.lifecycleCoordinator.isRecordingOnSessionQueue else { return }
            self.setStopReason("userStopped")
            self.writerPipeline.finish(wasInterrupted: false)
        }
    }

    private func handleRecordingDidStartOnMain() {
        DispatchQueue.main.async {
            self.isStartingRecording = false
            self.isRecording = true
            self.recordingMonotonicStart = self.clock.monotonicNow()
            self.recordingTimer.recordingSeconds = 0

            self.recordTimer?.invalidate()
            // Independent monotonic UI stopwatch on .common RunLoop mode (PP-002 & M-03)
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                guard let self, let start = self.recordingMonotonicStart else { return }
                let secs = max(0, Int(self.clock.monotonicNow() - start))
                if self.recordingTimer.recordingSeconds != secs {
                    self.recordingTimer.recordingSeconds = secs
                }
            }
            timer.tolerance = 0.05
            RunLoop.main.add(timer, forMode: .common)
            self.recordTimer = timer
        }
    }

    private func finalizeRecordingLifecycle(result: WriterFinishResult) {
        audioStateLock.lock()
        isRecordingForAudioQueue = false
        shouldForwardAudioToWriter = false
        audioStateLock.unlock()

        stateLock.lock()
        let finishedRecordingID = activeRecordingIDOnLock ?? recordingSequenceIDOnLock
        activeRecordingIDOnLock = nil
        activeRecordingURLOnLock = nil
        stateLock.unlock()

        let stopReason = consumeStopReason(defaultReason: result.wasInterrupted ? "interrupted" : (result.isPlayable ? "normal" : "writerFailed"))
        diagnosticsService.finishRecordingTrace(
            recordingID: finishedRecordingID,
            result: result,
            stopReason: stopReason,
            thermalState: ProcessInfo.processInfo.thermalState
        )

        // Direct sessionQueue dispatch (H-03: zero 2-hop Main -> sessionQueue race)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.lifecycleCoordinator.isRecordingOnSessionQueue = false
            if self.lifecycleCoordinator.shouldPauseSessionAfterRecording {
                self.lifecycleCoordinator.shouldPauseSessionAfterRecording = false
                self.hardwareControl.clearRecordingAutoLockFlags()
                self.pauseSessionAndTimersOnSessionQueue()
            } else if let device = self.videoDevice {
                self.hardwareControl.restoreColorAndExposureAfterRecording(
                    on: device,
                    snapshot: self.currentSnapshot(),
                    deviceProvider: { [weak self] in self?.videoDevice },
                    snapshotProvider: { [weak self] in self?.currentSnapshot() ?? CameraSettings().snapshot() },
                    isSessionRunningProvider: { [weak self] in self?.session.isRunning ?? false }
                )
            }
        }

        DispatchQueue.main.async {
            self.isStartingRecording = false
            self.isRecording = false
            self.recordTimer?.invalidate()
            self.recordTimer = nil
            self.recordingMonotonicStart = nil

            if result.isPlayable, let url = result.outputURL {
                // PP-002: Strictly pass PTS-derived mediaDuration (or 0 so PhotoLibraryManager reads AVAsset duration).
                // Iron Rule #11: NEVER end backgroundTaskID here; wait for notifyBackgroundSaveCompleted().
                let mediaDuration = result.mediaDuration ?? 0
                self.onRecordingFinished?(finishedRecordingID, url, mediaDuration, result.wasInterrupted)
            } else {
                if let errorDescription = result.errorDescription {
                    self.onRecordingError?("录制出错：\(errorDescription)")
                }
                self.scanPendingRecoveryClips()
                self.lifecycleCoordinator.endShortBackgroundTask()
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

    // MARK: - External Mic No-Signal Detection & Audio Metering
    private func evaluateExternalMicSignalOnSessionQueue(avgDB: Float, peakDB: Float, segments: Int) {
        let transition = audioRouteCoordinator.evaluateExternalMicSignal(
            avgDB: avgDB,
            peakDB: peakDB,
            segments: segments,
            alertEnabled: currentSnapshot().externalMicNoSignalAlert,
            isRecording: lifecycleCoordinator.isRecordingOnSessionQueue
        )

        switch transition {
        case .unchanged:
            break
        case .becameNoSignal:
            // Pure UI/state alert — STRICTLY NO haptics during recording (Iron Rule #8)!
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

    private func processAudioMeteringOnAudioQueue(_ sampleBuffer: CMSampleBuffer) {
        audioStateLock.lock()
        let recording = isRecordingForAudioQueue
        let isExternalMic = isExternalMicCachedForAudioQueue
        audioStateLock.unlock()

        let now = clock.monotonicNow()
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
            processAudioMeteringOnAudioQueue(sampleBuffer)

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

            speechHandler?(sampleBuffer)

            guard shouldForward else { return }
            writerPipeline.enqueueAudioSampleBuffer(sampleBuffer)
        }
    }
}
