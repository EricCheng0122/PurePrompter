import Foundation
import AVFoundation
import Accelerate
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
    let recordingStatus = RecordingStatusModel()

    private let sessionQueue = DispatchQueue(label: "com.pureprompter.camera.session")
    private let writerQueue = DispatchQueue(label: "com.pureprompter.camera.writer", qos: .userInitiated)
    private let audioDataQueue = DispatchQueue(label: "com.pureprompter.camera.audio", qos: .userInitiated)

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

    // Thread-safe audio format & forwarding gate (eliminates sessionQueue -> audioDataQueue -> writerQueue race)
    private let audioStateLock = NSLock()
    private var isRecordingForAudioQueue: Bool = false
    private var shouldForwardAudioToWriter: Bool = false
    private var cachedAudioSampleRate: Double = 48_000
    private var cachedAudioChannels: Int = 1
    private var isExternalMicCachedForAudioQueue: Bool = false

    // AVAssetWriter recording state (strictly accessed on writerQueue!)
    private var assetWriter: AVAssetWriter?
    private var videoWriterInput: AVAssetWriterInput?
    private var audioWriterInput: AVAssetWriterInput?
    private var isWriterActive: Bool = false
    private var hasStartedWriterSession: Bool = false
    private var currentOutputURL: URL?
    private var pendingWriterFPS: Int = 60
    private var pendingTargetBitrateBps: Int = 65_000_000
    private var pendingRecommendedHEVCSettings: [String: Any]?
    private var pendingRecommendedH264Settings: [String: Any]?
    private var pendingRecommendedDefaultVideoSettings: [String: Any]?
    private var pendingRecommendedAudioSettings: [String: Any]?
    private var pendingAudioSampleRate: Double = 48_000
    private var pendingAudioChannels: Int = 1
    private var isFinishingWriter: Bool = false
    private var expectAudioTrackForSync: Bool = true
    private var writerArmedAt: CFAbsoluteTime = 0
    private var pendingSyncAudioBuffers: [CMSampleBuffer] = []
    private var sessionStartPTS: CMTime = .invalid
    private var lastVideoEndPTS: CMTime = .invalid
    private var lastAudioEndPTS: CMTime = .invalid
    private var lastWriterFailureReason: String?
    private var writerFirstFrameTimeoutWorkItem: DispatchWorkItem?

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

    // Audio metering & peak-hold state (strictly accessed on audioDataQueue)
    private var lastMeterUpdateTime: CFAbsoluteTime = 0
    private var pcmFloatScratchOnAudioQueue: [Float] = []
    private var leftPeakHoldValue: Float = 0.0
    private var rightPeakHoldValue: Float = 0.0
    private var leftPeakHoldTime: CFAbsoluteTime = 0
    private var rightPeakHoldTime: CFAbsoluteTime = 0

    // MARK: - Published Live State (Low-frequency only! Never publish 1Hz recordingSeconds here!)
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
    @Published var activeISOLabel: String = "AUTO"
    @Published var activeKelvinLabel: String = "自动"
    /// True when 50Hz anti-flicker shutter hits minISO in bright light and highlights are clipping
    @Published var antiFlickerOverexposureWarning: Bool = false
    /// Orphaned / interrupted fragmented clips found in `Application Support/PendingRecordings/`
    @Published var pendingRecoveryClips: [PendingRecoveryClip] = []

    /// Called when recording finishes with a playable file: (fileURL, duration, wasInterrupted)
    var onRecordingFinished: ((URL, TimeInterval, Bool) -> Void)?
    var onRecordingError: ((String) -> Void)?
    var onLowDiskSpaceWarning: ((String) -> Void)?
    var onSessionInterrupted: (() -> Void)?
    /// Called strictly AFTER camera and microphone authorization flows have both completed (Iron Rule #2)
    var onCameraAndMicPermissionsReady: (() -> Void)?
    /// Real-time audio CMSampleBuffer hook for offline Voice-Follow speech recognition (called on audioDataQueue)
    var onAudioSampleBufferForSpeech: ((CMSampleBuffer) -> Void)?
    /// Called when external audio route hot-plugs or unplugs so VoiceFollowEngine can adapt
    var onAudioRouteSwitched: (() -> Void)?

    private var recordingStartTime: Date?
    private var recordTimer: Timer?
    private var autoISOTimer: DispatchSourceTimer?
    private var telemetryTimer: DispatchSourceTimer?
    private var isConfigured = false
    private var shouldPauseSessionAfterRecording = false
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var pendingFocusRestoreWorkItem: DispatchWorkItem?

    // Prevent circular re-apply when lockCurrentWhiteBalance writes rounded Kelvin/Tint back to CameraSettings
    private(set) var isSyncingLockedWhiteBalanceFromHardware = false
    private var hardwareLockedWBSnapshot: (kelvin: Float, tint: Float)?

    // Anti-breathing EMA state for standby Auto-ISO
    private var filteredErrorEV: Float = 0.0
    private var isActivelyAdjustingISO: Bool = false

    // Recording auto-lock restoration flags
    private var didAutoLockWBForRecording: Bool = false
    private var didAutoLockExposureForRecording: Bool = false

    // External mic (e.g. DJI Mic receiver-only) silence / no-fluctuation detection (strictly on sessionQueue!)
    private var isExternalMicOnSessionQueue: Bool = false
    private var externalMicNameOnSessionQueue: String = ""
    private var externalMicConnectedAt: Date?
    private var lastExternalMicSignalTime: Date?
    private var hasDetectedExternalMicSignalSinceConnect: Bool = false
    private var recentExternalMicAvgDB: [Float] = []
    private var isExternalMicNoSignalOnSessionQueue: Bool = false
    private var lastAudioRebindTime: Date = .distantPast
    private var lastActiveAudioRouteUID: String?
    /// nil = Auto priority (USB > [optional Bluetooth HFP] > Built-in); non-nil = user explicitly picked UID
    private var manualPreferredInputUIDOnSessionQueue: String?

    override init() {
        super.init()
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
    private static func pendingRecordingsDirectoryURL() -> URL {
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let dir = appSupport.appendingPathComponent("PendingRecordings", isDirectory: true)
            if FileManager.default.fileExists(atPath: dir.path) {
                return dir
            }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                if FileManager.default.fileExists(atPath: dir.path) {
                    return dir
                }
            } catch {
                // Fall back cleanly to temporaryDirectory if Application Support cannot be created
            }
        }
        return FileManager.default.temporaryDirectory
    }

    func scanPendingRecoveryClips() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let dir = Self.pendingRecordingsDirectoryURL()
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { return }

            self.stateLock.lock()
            let activeURL = self.activeRecordingURLOnLock
            self.stateLock.unlock()

            var found: [PendingRecoveryClip] = []
            for url in items where url.pathExtension.lowercased() == "mov" {
                if let activeURL, activeURL.standardizedFileURL == url.standardizedFileURL {
                    continue
                }
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
                let sizeBytes = Int64(values?.fileSize ?? 0)
                // Clean up empty / uninitialized stub headers (< 32KB)
                if sizeBytes < 32 * 1024 {
                    try? FileManager.default.removeItem(at: url)
                    continue
                }
                let created = values?.creationDate ?? values?.contentModificationDate ?? Date()
                found.append(PendingRecoveryClip(url: url, createdAt: created, fileSizeBytes: sizeBytes))
            }
            found.sort { $0.createdAt > $1.createdAt }

            DispatchQueue.main.async {
                if self.pendingRecoveryClips != found {
                    self.pendingRecoveryClips = found
                }
            }
        }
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
        try? FileManager.default.removeItem(at: clip.url)
        DispatchQueue.main.async {
            self.pendingRecoveryClips.removeAll { $0.id == clip.id || $0.url == clip.url }
        }
    }

    // MARK: - Telemetry (Storage, Thermal, Battery)
    private func startTelemetryTimer() {
        telemetryTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: 5.0)
        timer.setEventHandler { [weak self] in
            self?.runPeriodicTelemetryOnSessionQueue()
        }
        telemetryTimer = timer
        timer.resume()
    }

    private func runPeriodicTelemetryOnSessionQueue() {
        let snap = currentSnapshot()
        let freeBytes = availableDiskSpaceBytes()

        if let freeBytes {
            let mins = computeRemainingMinutes(freeBytes: freeBytes, preset: snap.frameRate, bitratePreset: snap.bitratePreset)
            let isLow = (freeBytes < 1024 * 1024 * 1024) || (mins <= 2)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.recordingStatus.remainingMinutes != mins {
                    self.recordingStatus.remainingMinutes = mins
                }
                if !self.recordingStatus.hasStorageEstimate {
                    self.recordingStatus.hasStorageEstimate = true
                }
                if self.recordingStatus.isLowStorage != isLow {
                    self.recordingStatus.isLowStorage = isLow
                }
                self.refreshThermalAndBatteryOnMain()
            }

            // Active mid-recording storage guard: auto-stop safely before disk fills completely
            let midRecordingStopFloorBytes: Int64 = 450 * 1024 * 1024
            if isRecordingOnSessionQueue && freeBytes < midRecordingStopFloorBytes {
                logger.error("Critically low disk space during recording (\(freeBytes) bytes); auto-stopping to preserve footage")
                finishWriterRecording(wasInterrupted: true)
                DispatchQueue.main.async { [weak self] in
                    self?.onLowDiskSpaceWarning?("⚠️ 存储空间即将耗尽，已自动安全停止并保存视频")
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
        if recordingStatus.thermalState != combinedThermal {
            recordingStatus.thermalState = combinedThermal
        }

        let batLevel = UIDevice.current.batteryLevel
        let batState = UIDevice.current.batteryState
        let charging = (batState == .charging || batState == .full)
        if abs(recordingStatus.batteryLevel - batLevel) >= 0.01 {
            recordingStatus.batteryLevel = batLevel
        }
        if recordingStatus.isCharging != charging {
            recordingStatus.isCharging = charging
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
                if self.recordingStatus.telephotoZoomDisplay != label {
                    self.recordingStatus.telephotoZoomDisplay = label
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

        // Because the app UI is locked to Portrait in Info.plist, videoRotationAngleForHorizonLevelPreview
        // always provides the exact hardware-native Portrait baseline angle for this sensor (including 18MP square front)
        // WITHOUT ever hardcoding 90° (Iron Rule #3).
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

    func startSessionDirectly(with settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        refreshDiagnostics()

        DispatchQueue.main.async {
            self.permissionError = nil
            self.startupStatusText = "正在直连 4K 相机硬件..."
            self.recordingStatus.currentEVOffset = snap.exposureBias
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
            self.runPeriodicTelemetryOnSessionQueue()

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
                self.sessionQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self, self.session.isRunning, !self.isRecordingOnSessionQueue, !self.isInPlaybackModeOnSessionQueue else { return }
                    let latest = self.currentSnapshot()
                    self.applyWhiteBalance(snapshot: latest)
                    self.applyExposure(snapshot: latest)
                }
            }
        }
    }

    func start(with settings: CameraSettings, forcePrompt: Bool = false) {
        _ = updateSnapshot(from: settings)
        refreshDiagnostics()

        let vStatus = AVCaptureDevice.authorizationStatus(for: .video)
        if vStatus == .authorized {
            let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            if audioStatus == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                    guard let self else { return }
                    self.refreshDiagnostics()
                    self.startSessionDirectly(with: settings)
                }
            } else {
                startSessionDirectly(with: settings)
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
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.pendingFocusRestoreWorkItem?.cancel()
            self.pendingFocusRestoreWorkItem = nil

            if self.isRecordingOnSessionQueue {
                self.shouldPauseSessionAfterRecording = true
                self.finishWriterRecording(wasInterrupted: false)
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
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard !self.isRecordingOnSessionQueue else { return }
            self.isInPlaybackModeOnSessionQueue = true
            self.stopAutoISOLoop()
            self.resetExternalMicSilenceWindowOnSessionQueue(clearHistory: true)

            // Snapshot converged hardware optical state BEFORE stopping the sensor so returning from review
            // restores the exact same brightness, metering point, zoom, WB & AE/AF lock (zero dark shift!).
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

                // If a USB-C receiver (e.g. DJI Mic RX with 3.5mm monitor jack) still claims output in .playback,
                // switch to .playAndRecord + .defaultToSpeaker + explicit speaker override to force phone speaker!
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
                    // No saved snapshot: wait briefly for ISP warm-up before reading exposureDuration
                    self.sessionQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                        guard let self, self.session.isRunning, !self.isRecordingOnSessionQueue, !self.isInPlaybackModeOnSessionQueue else { return }
                        let snap = self.currentSnapshot()
                        self.applyWhiteBalance(snapshot: snap)
                        self.applyExposure(snapshot: snap)
                    }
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

        // 1. Restore exact zoom + focus/exposure points of interest first (stopRunning resets POI to 0.5, 0.5!)
        do {
            try device.lockForConfiguration()
            let clampedZoom = min(max(saved.zoomFactor, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
            device.videoZoomFactor = clampedZoom
            if let fPOI = saved.focusPointOfInterest, device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = fPOI
            }
            if let ePOI = saved.exposurePointOfInterest, device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = ePOI
            }
            // Prime auto WB from saved gains to prevent cold-boot color shift before handing back to continuousAutoWhiteBalance
            if snapshot.wbMode == .auto, let gains = saved.wbGains, device.isWhiteBalanceModeSupported(.locked) {
                device.setWhiteBalanceModeLocked(with: clampedGains(gains, maxGain: device.maxWhiteBalanceGain), completionHandler: nil)
            }
            device.unlockForConfiguration()
            stateLock.lock()
            cachedCurrentZoom = clampedZoom
            stateLock.unlock()
        } catch {}

        // 2. Restore White Balance according to user settings (manual/locked re-locks exact Kelvin; auto resumes smoothly)
        applyWhiteBalance(snapshot: snapshot)

        // 3. Restore Exposure & AE/AF Lock with exact pre-playback ISO/shutter (NEVER multiply by cold-boot exposureDuration!)
        if saved.wasUserAEAFLocked && isUserAEAFLockedOnSessionQueue {
            stopAutoISOLoop()
            do {
                try device.lockForConfiguration()
                if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                } else if device.isFocusModeSupported(.locked) {
                    device.focusMode = .locked
                }
                if device.isExposureModeSupported(.custom) {
                    let targetDuration: CMTime
                    if snapshot.antiFlicker50Hz {
                        targetDuration = clampedDuration(CMTime(value: 1, timescale: snapshot.frameRate.antiFlickerShutterDenominator), device: device)
                    } else {
                        targetDuration = clampedDuration(saved.exposureDuration, device: device)
                    }
                    device.setExposureModeCustom(duration: targetDuration, iso: restoredISO, completionHandler: nil)
                } else if device.isExposureModeSupported(.locked) {
                    device.exposureMode = .locked
                }
                device.unlockForConfiguration()
            } catch {}

            let lockedISOInt = Int(restoredISO)
            DispatchQueue.main.async {
                self.recordingStatus.isAEAFLocked = true
                if snapshot.antiFlicker50Hz {
                    self.activeShutterLabel = "1/\(snapshot.frameRate.antiFlickerShutterDenominator)s"
                    self.activeISOLabel = "ISO \(lockedISOInt) 锁"
                } else {
                    self.activeISOLabel = "AE/AF锁"
                }
            }
            return
        }

        if snapshot.antiFlicker50Hz {
            // Directly restore exact pre-playback ISO (bypass cold-boot duration scaling!) and give ISP 0.25s grace before Auto-ISO ticks
            applyExposure(snapshot: snapshot, preferredInitialISO: restoredISO, autoISOStartDelay: 0.28)
        } else {
            applyExposure(snapshot: snapshot)
        }
    }

    // MARK: - Foreground / Background Lifecycle
    func handleEnterBackground() {
        // Synchronously acquire background task on main thread BEFORE async queue handoff so iOS grants full budget
        beginShortBackgroundTaskSynchronouslyIfMain()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.isConfigured else {
                self.endShortBackgroundTask()
                return
            }

            if self.isRecordingOnSessionQueue {
                self.shouldPauseSessionAfterRecording = true
                self.finishWriterRecording(wasInterrupted: true)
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
            self.runPeriodicTelemetryOnSessionQueue()
            DispatchQueue.main.async {
                self.isSessionRunning = running
                if running {
                    self.startupStatusText = nil
                    self.refreshAudioRouteInfo()
                }
            }

            if running && !wasRunning {
                self.sessionQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self, self.session.isRunning, !self.isRecordingOnSessionQueue,
                          !self.isInPlaybackModeOnSessionQueue, !self.isUserAEAFLockedOnSessionQueue else { return }
                    let latest = self.currentSnapshot()
                    self.applyWhiteBalance(snapshot: latest)
                    self.applyExposure(snapshot: latest)
                }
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
        audioMeter.leftLevel = 0
        audioMeter.rightLevel = 0
        audioMeter.leftPeak = 0
        audioMeter.rightPeak = 0
        audioMeter.leftClipping = false
        audioMeter.rightClipping = false
        audioMeter.activeSegments = 0
        audioMeter.isClipping = false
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

    /// Call from UI layer strictly AFTER PhotoLibraryManager.saveVideoToPhotos finishes committing.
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
            if alertEnabled && self.isExternalMicOnSessionQueue {
                let now = Date()
                let connectedElapsed = self.externalMicConnectedAt.map { now.timeIntervalSince($0) } ?? 0
                let neverHadSignalAfterGrace = !self.hasDetectedExternalMicSignalSinceConnect && connectedElapsed >= 1.0
                if self.isExternalMicNoSignalOnSessionQueue || neverHadSignalAfterGrace {
                    let micName = self.externalMicNameOnSessionQueue.isEmpty ? "外接麦克风" : self.externalMicNameOnSessionQueue
                    DispatchQueue.main.async {
                        completion(.externalMicNoSignal(micName: micName))
                    }
                    return
                }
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
                self.isExternalMicNoSignalOnSessionQueue = false
                self.recentExternalMicAvgDB.removeAll(keepingCapacity: true)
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
        isExternalMicNoSignalOnSessionQueue = false
        if clearHistory {
            recentExternalMicAvgDB.removeAll(keepingCapacity: true)
        }
        if isExternalMicOnSessionQueue {
            externalMicConnectedAt = Date()
            lastExternalMicSignalTime = hasDetectedExternalMicSignalSinceConnect ? Date() : nil
        }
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
                    self.finishWriterRecording(wasInterrupted: true)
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
                self.finishWriterRecording(wasInterrupted: true)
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

    /// Configures AVAudioSession with .allowBluetooth + .defaultToSpeaker so BOTH USB-C mics (DJI Mic)
    /// and Bluetooth HFP headsets appear in availableInputs for manual selection (Iron Rule #8).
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
    /// Pass nil to return to Auto priority (USB/Wired > [optional Bluetooth HFP] > iPhone Built-in Mic).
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
    /// Manual selection of a Bluetooth HFP device is ALWAYS honored.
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

    /// Handles hot-plugging or unplugging an external USB-C mic or Bluetooth headset.
    /// NEVER reconfigures AVAudioSession or rebinds capture input while recording or in playback mode!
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
                self.finishWriterRecording(wasInterrupted: true)
            }
            self.sessionQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, !self.isInPlaybackModeOnSessionQueue else { return }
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
    }

    @objc private func handleSessionInterrupted(_ notification: Notification) {
        logger.warning("AVCaptureSession was interrupted by system")
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.isRecordingOnSessionQueue {
                // Immediately finalize AVAssetWriter so PTS jump on resume never ruins footage!
                self.finishWriterRecording(wasInterrupted: true)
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
                self.sessionQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self, self.session.isRunning, !self.isRecordingOnSessionQueue,
                          !self.isInPlaybackModeOnSessionQueue, !self.isUserAEAFLockedOnSessionQueue else { return }
                    let latest = self.currentSnapshot()
                    self.applyWhiteBalance(snapshot: latest)
                    self.applyExposure(snapshot: latest)
                }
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

            let routeChanged = (self.isExternalMicOnSessionQueue != isExternal) ||
                (isExternal && self.externalMicNameOnSessionQueue != displayName)

            self.isExternalMicOnSessionQueue = isExternal
            self.externalMicNameOnSessionQueue = isExternal ? displayName : ""

            self.audioStateLock.lock()
            self.isExternalMicCachedForAudioQueue = isExternal
            self.audioStateLock.unlock()

            if routeChanged {
                self.externalMicConnectedAt = isExternal ? Date() : nil
                self.lastExternalMicSignalTime = nil
                self.hasDetectedExternalMicSignalSinceConnect = false
                self.recentExternalMicAvgDB.removeAll(keepingCapacity: true)
                self.isExternalMicNoSignalOnSessionQueue = false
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

    // MARK: - Session Configuration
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
        appliedFrameRateOnSessionQueue = snapshot.frameRate
        appliedLensOnSessionQueue = targetLens
        appliedMirrorOnSessionQueue = snapshot.mirrorRecordedVideo
        appliedFrontStabOnSessionQueue = snapshot.frontVideoStabilization
        appliedRearStabOnSessionQueue = snapshot.rearStabilization
        appliedLockPortraitOnSessionQueue = snapshot.lockPortraitOrientation
        appliedAllowBTAutoOnSessionQueue = snapshot.allowBluetoothHFPAuto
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
                if self.recordingStatus.isAEAFLocked {
                    self.recordingStatus.isAEAFLocked = false
                }
            }

            self.stopAutoISOLoop()
            self.filteredErrorEV = 0.0
            self.isActivelyAdjustingISO = false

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
                self.appliedFrameRateOnSessionQueue = snap.frameRate
                self.appliedLensOnSessionQueue = lens
                self.appliedMirrorOnSessionQueue = snap.mirrorRecordedVideo
                self.appliedFrontStabOnSessionQueue = snap.frontVideoStabilization
                self.appliedRearStabOnSessionQueue = snap.rearStabilization
                self.appliedLockPortraitOnSessionQueue = snap.lockPortraitOrientation
                self.updateCachedCapabilitiesOnSessionQueue(for: targetDevice)

                // Rebuild RotationCoordinator immediately on main thread so capture angle updates before next take
                DispatchQueue.main.async { [weak self] in
                    guard let self, let layer = self.previewLayer else { return }
                    self.setupRotationCoordinatorOnMain(device: targetDevice, previewLayer: layer)
                }

                self.sessionQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self, self.session.isRunning, !self.isRecordingOnSessionQueue, !self.isInPlaybackModeOnSessionQueue else { return }
                    let latest = self.currentSnapshot()
                    self.applyWhiteBalance(snapshot: latest)
                    self.applyExposure(snapshot: latest)
                }
            } catch {
                self.logger.error("Failed to switch lens to \(lens.rawValue): \(error.localizedDescription)")
                rollbackToPreviousLens(restoreExposure: true)
            }
        }
    }

    private func applyZoomFactor(_ zoom: CGFloat, to device: AVCaptureDevice) {
        let clamped = min(max(zoom, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = clamped
            device.unlockForConfiguration()
            stateLock.lock()
            cachedCurrentZoom = clamped
            stateLock.unlock()
        } catch {}
    }

    // MARK: - Pro Gesture Controls (Focus / AE-AF Lock / Pinch Zoom / Live EV)
    func currentZoomFactor() -> CGFloat {
        stateLock.lock()
        let z = cachedCurrentZoom
        stateLock.unlock()
        return z
    }

    /// Single-tap focus & metering. Returns `true` ONLY when hardware supports focus or exposure POI (zero fake feedback!).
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
            self.isUserAEAFLockedOnSessionQueue = false
            if wasLocked {
                DispatchQueue.main.async {
                    self.recordingStatus.isAEAFLocked = false
                }
            }

            let snap = self.currentSnapshot()
            var shouldScheduleContinuousRestore = false
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                    if device.isFocusModeSupported(.continuousAutoFocus) {
                        device.focusMode = .continuousAutoFocus
                    } else if device.isFocusModeSupported(.autoFocus) {
                        device.focusMode = .autoFocus
                        shouldScheduleContinuousRestore = true
                    }
                } else if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }

                // Always update exposurePointOfInterest in standby (even under 50Hz anti-flicker,
                // exposurePointOfInterest governs exposureTargetOffset metering!)
                if device.isExposurePointOfInterestSupported && !self.isRecordingOnSessionQueue {
                    device.exposurePointOfInterest = devicePoint
                    if !snap.antiFlicker50Hz {
                        if device.isExposureModeSupported(.continuousAutoExposure) {
                            device.exposureMode = .continuousAutoExposure
                        }
                    } else if !snap.lockISO {
                        if self.autoISOTimer == nil {
                            self.startAutoISOLoop(shutterDenominator: snap.frameRate.antiFlickerShutterDenominator)
                        }
                        self.isActivelyAdjustingISO = true
                    }
                }
                device.unlockForConfiguration()
            } catch {}

            if wasLocked && !self.isRecordingOnSessionQueue && snap.antiFlicker50Hz && !snap.lockISO {
                self.startAutoISOLoop(shutterDenominator: snap.frameRate.antiFlickerShutterDenominator)
                self.isActivelyAdjustingISO = true
            }

            if shouldScheduleContinuousRestore {
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self, !self.isUserAEAFLockedOnSessionQueue,
                          let currentDevice = self.videoDevice, currentDevice === device else { return }
                    guard currentDevice.isFocusModeSupported(.continuousAutoFocus) else { return }
                    do {
                        try currentDevice.lockForConfiguration()
                        currentDevice.focusMode = .continuousAutoFocus
                        currentDevice.unlockForConfiguration()
                    } catch {}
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
            self.isUserAEAFLockedOnSessionQueue = true
            self.stopAutoISOLoop()

            let snap = self.currentSnapshot()
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                }
                // .autoFocus focuses once on the point and automatically transitions to .locked
                if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                } else if device.isFocusModeSupported(.locked) {
                    device.focusMode = .locked
                }

                if !snap.antiFlicker50Hz {
                    if device.isExposurePointOfInterestSupported {
                        device.exposurePointOfInterest = devicePoint
                    }
                    // .autoExpose meters once on the point and automatically transitions to .locked
                    if device.isExposureModeSupported(.autoExpose) {
                        device.exposureMode = .autoExpose
                    } else if device.isExposureModeSupported(.locked) {
                        device.exposureMode = .locked
                    }
                }
                device.unlockForConfiguration()
            } catch {}

            let lockedISO = Int(device.iso)
            DispatchQueue.main.async {
                self.recordingStatus.isAEAFLocked = true
                if snap.antiFlicker50Hz {
                    self.activeISOLabel = "ISO \(lockedISO) 锁"
                }
            }
        }
        return true
    }

    func unlockFocusAndExposure() {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            self.isUserAEAFLockedOnSessionQueue = false

            do {
                try device.lockForConfiguration()
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                device.unlockForConfiguration()
            } catch {}

            if !self.isRecordingOnSessionQueue && self.session.isRunning {
                self.applyExposure(snapshot: self.currentSnapshot())
            }

            DispatchQueue.main.async {
                self.recordingStatus.isAEAFLocked = false
            }
        }
    }

    func setPinchZoom(factor: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice, device.position == .back else { return }
            let upper = min(device.maxAvailableVideoZoomFactor, 12.0)
            let clamped = min(max(factor, device.minAvailableVideoZoomFactor), upper)
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = clamped
                device.unlockForConfiguration()
                self.stateLock.lock()
                self.cachedCurrentZoom = clamped
                self.stateLock.unlock()
            } catch {}
        }
    }

    func setEVBias(_ ev: Float) {
        let clamped = min(max(ev, -2.0), 2.0)

        stateLock.lock()
        let prev = latestSettingsSnapshot
        latestSettingsSnapshot = CameraSettingsSnapshot(
            selectedLens: prev.selectedLens,
            frameRate: prev.frameRate,
            bitratePreset: prev.bitratePreset,
            rearStabilization: prev.rearStabilization,
            antiFlicker50Hz: prev.antiFlicker50Hz,
            lockISO: prev.lockISO,
            lockExposureAndWBDuringRecording: prev.lockExposureAndWBDuringRecording,
            externalMicNoSignalAlert: prev.externalMicNoSignalAlert,
            frontVideoStabilization: prev.frontVideoStabilization,
            lockPortraitOrientation: prev.lockPortraitOrientation,
            allowBluetoothHFPAuto: prev.allowBluetoothHFPAuto,
            exposureBias: clamped,
            wbMode: prev.wbMode,
            wbKelvin: prev.wbKelvin,
            wbTint: prev.wbTint,
            mirrorRecordedVideo: prev.mirrorRecordedVideo
        )
        let updatedSnap = latestSettingsSnapshot
        stateLock.unlock()

        DispatchQueue.main.async {
            if abs(self.recordingStatus.currentEVOffset - clamped) >= 0.005 {
                self.recordingStatus.currentEVOffset = clamped
            }
        }

        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.session.isRunning, !self.isRecordingOnSessionQueue else { return }
            guard let device = self.videoDevice else { return }
            if updatedSnap.antiFlicker50Hz && !updatedSnap.lockISO && !self.isUserAEAFLockedOnSessionQueue {
                if self.autoISOTimer == nil {
                    self.startAutoISOLoop(shutterDenominator: updatedSnap.frameRate.antiFlickerShutterDenominator)
                }
                self.isActivelyAdjustingISO = true
            } else {
                do {
                    try device.lockForConfiguration()
                    let safeBias = min(max(clamped, device.minExposureTargetBias), device.maxExposureTargetBias)
                    device.setExposureTargetBias(safeBias, completionHandler: nil)
                    device.unlockForConfiguration()
                } catch {}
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
            if abs(self.recordingStatus.currentEVOffset - snap.exposureBias) >= 0.005 {
                self.recordingStatus.currentEVOffset = snap.exposureBias
            }
        }

        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice, self.isConfigured else { return }

            // Diff strictly against actual hardware-applied state on sessionQueue so rapid multi-control updates
            // or debounce races can NEVER cause frameRate/stabilization changes to be silently skipped!
            let formatChanged = (self.appliedFrameRateOnSessionQueue != snap.frameRate)
                || (self.appliedLensOnSessionQueue != snap.selectedLens)
            let connectionChanged = (self.appliedMirrorOnSessionQueue != snap.mirrorRecordedVideo)
                || (self.appliedFrontStabOnSessionQueue != snap.frontVideoStabilization)
                || (self.appliedRearStabOnSessionQueue != snap.rearStabilization)
                || (self.appliedLockPortraitOnSessionQueue != snap.lockPortraitOrientation)
            let audioPolicyChanged = (self.appliedAllowBTAutoOnSessionQueue != snap.allowBluetoothHFPAuto)

            if !self.isRecordingOnSessionQueue {
                if formatChanged {
                    self.session.beginConfiguration()
                    self.configureBestSDRFormatInsideConfiguration(
                        device: device,
                        targetPreset: snap.frameRate,
                        zoomFactor: snap.selectedLens.targetZoomFactor
                    )
                    self.configureVideoDataConnection(device: device, snapshot: snap)
                    self.session.commitConfiguration()
                    self.appliedFrameRateOnSessionQueue = snap.frameRate
                    self.appliedLensOnSessionQueue = snap.selectedLens
                    self.appliedMirrorOnSessionQueue = snap.mirrorRecordedVideo
                    self.appliedFrontStabOnSessionQueue = snap.frontVideoStabilization
                    self.appliedRearStabOnSessionQueue = snap.rearStabilization
                    self.appliedLockPortraitOnSessionQueue = snap.lockPortraitOrientation
                    self.updateCachedCapabilitiesOnSessionQueue(for: device)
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

            // Refresh storage estimate whenever bitrate or frameRate changes
            if prev.bitratePreset != snap.bitratePreset || prev.frameRate != snap.frameRate || formatChanged {
                self.runPeriodicTelemetryOnSessionQueue()
            }
        }
    }

    func applyWhiteBalanceLive(_ settings: CameraSettings) {
        let snap = updateSnapshot(from: settings)
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.session.isRunning, !self.isRecordingOnSessionQueue else { return }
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
            if abs(self.recordingStatus.currentEVOffset - snap.exposureBias) >= 0.005 {
                self.recordingStatus.currentEVOffset = snap.exposureBias
            }
        }
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.session.isRunning, !self.isRecordingOnSessionQueue else { return }
            if snap.antiFlicker50Hz {
                guard !snap.lockISO && !self.isUserAEAFLockedOnSessionQueue else { return }
                if self.autoISOTimer == nil {
                    self.startAutoISOLoop(shutterDenominator: snap.frameRate.antiFlickerShutterDenominator)
                }
                self.isActivelyAdjustingISO = true
            } else {
                guard let device = self.videoDevice else { return }
                do {
                    try device.lockForConfiguration()
                    let clampedBias = min(max(snap.exposureBias, device.minExposureTargetBias), device.maxExposureTargetBias)
                    device.setExposureTargetBias(clampedBias, completionHandler: nil)
                    device.unlockForConfiguration()
                } catch {}
            }
        }
    }

    func applyMirrorSettingOnly(_ settings: CameraSettings) {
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
        sessionQueue.async { [weak self] in
            self?.runPeriodicTelemetryOnSessionQueue()
        }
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
            // Prefer widest native sensor FOV (eliminates unnecessary 10%~12% crop on front camera!)
            pts += Int(format.videoFieldOfView * 100.0)
            // Strictly prefer 8-bit Video Range (420v) for clean Rec.709 SDR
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
            // Safe downgrade to 30fps on cameras that don't support 4K60/50 without losing HDR-off & FPS lock
            let fallback30 = findMatchingFormats(fps: 30.0, exactDimensionsOnly: false)
            if let best30 = fallback30.max(by: { score($0) < score($1) }) {
                chosenFormat = best30
                chosenFPS = 30.0
            }
        }

        if let chosenFormat {
            let dims = CMVideoFormatDescriptionGetDimensions(chosenFormat.formatDescription)
            do {
                session.sessionPreset = .inputPriority
                try device.lockForConfiguration()
                device.activeFormat = chosenFormat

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
                device.activeVideoMinFrameDuration = frameDuration
                device.activeVideoMaxFrameDuration = frameDuration

                device.automaticallyAdjustsVideoHDREnabled = false
                if chosenFormat.isVideoHDRSupported {
                    device.isVideoHDREnabled = false
                }

                device.isSubjectAreaChangeMonitoringEnabled = true
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if device.isSmoothAutoFocusSupported {
                    device.isSmoothAutoFocusEnabled = true
                }
                let clampedZoom = min(max(zoomFactor, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
                device.videoZoomFactor = clampedZoom
                device.unlockForConfiguration()

                self.activeConfiguredFPS = Int(chosenFPS)
                let resTag = dims.width >= 3840 ? "4K" : "\(dims.height)P"
                DispatchQueue.main.async {
                    self.activeResolutionLabel = "\(resTag) \(Int(chosenFPS))P SDR"
                }
                return
            } catch {
                logger.error("Failed applying custom format: \(error.localizedDescription)")
            }
        }

        // Ultimate sessionPreset fallback (still enforces HDR off, zoom, AF, and syncs activeConfiguredFPS!)
        if targetPreset.is4K && session.canSetSessionPreset(.hd4K3840x2160) {
            session.sessionPreset = .hd4K3840x2160
        } else if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
        } else {
            session.sessionPreset = .high
        }

        var actualFPS = 30
        do {
            try device.lockForConfiguration()
            device.automaticallyAdjustsVideoHDREnabled = false
            if device.activeFormat.isVideoHDRSupported {
                device.isVideoHDREnabled = false
            }
            if let bestRange = device.activeFormat.videoSupportedFrameRateRanges.first(where: { $0.minFrameRate <= desiredFPS && desiredFPS <= $0.maxFrameRate }) {
                let dur = CMTime(value: 1, timescale: Int32(min(desiredFPS, bestRange.maxFrameRate)))
                device.activeVideoMinFrameDuration = dur
                device.activeVideoMaxFrameDuration = dur
                actualFPS = Int(min(desiredFPS, bestRange.maxFrameRate))
            } else if let maxRange = device.activeFormat.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) {
                let capped = min(desiredFPS, maxRange.maxFrameRate)
                let dur = CMTime(value: 1, timescale: max(1, Int32(capped.rounded())))
                device.activeVideoMinFrameDuration = dur
                device.activeVideoMaxFrameDuration = dur
                actualFPS = max(1, Int(capped.rounded()))
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            let clampedZoom = min(max(zoomFactor, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
            device.videoZoomFactor = clampedZoom
            device.unlockForConfiguration()
        } catch {}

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

            do {
                try device.lockForConfiguration()
                if device.isWhiteBalanceModeSupported(.locked) {
                    device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
                }
                device.unlockForConfiguration()
                self.hardwareLockedWBSnapshot = (kelvin: roundedK, tint: roundedTint)
            } catch {}

            DispatchQueue.main.async {
                self.isSyncingLockedWhiteBalanceFromHardware = true
                settings.wbKelvin = roundedK
                settings.wbTint = roundedTint
                settings.wbMode = .lockedCurrent
                _ = self.updateSnapshot(from: settings)
                self.activeKelvinLabel = "\(Int(roundedK))K 锁"
                DispatchQueue.main.async {
                    self.isSyncingLockedWhiteBalanceFromHardware = false
                }
            }
        }
    }

    private func applyWhiteBalance(snapshot: CameraSettingsSnapshot) {
        guard let device = videoDevice else { return }
        do {
            try device.lockForConfiguration()
            switch snapshot.wbMode {
            case .auto:
                if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                DispatchQueue.main.async { self.activeKelvinLabel = "自动" }

            case .lockedCurrent, .manualKelvin:
                if device.isWhiteBalanceModeSupported(.locked) {
                    let tempTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                        temperature: snapshot.wbKelvin,
                        tint: snapshot.wbTint
                    )
                    let raw = device.deviceWhiteBalanceGains(for: tempTint)
                    let safe = clampedGains(raw, maxGain: device.maxWhiteBalanceGain)
                    device.setWhiteBalanceModeLocked(with: safe, completionHandler: nil)
                }
                let k = Int(snapshot.wbKelvin)
                let suffix = snapshot.wbMode == .lockedCurrent ? " 锁" : ""
                DispatchQueue.main.async { self.activeKelvinLabel = "\(k)K\(suffix)" }
            }
            device.unlockForConfiguration()
        } catch {}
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
            do {
                try device.lockForConfiguration()
                device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
                device.unlockForConfiguration()
                didAutoLockWBForRecording = true
                DispatchQueue.main.async {
                    self.activeKelvinLabel = "\(approxK)K 录锁"
                }
            } catch {}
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
                    self.activeISOLabel = "ISO \(lockedISO) 录锁"
                }
            }
        } else if device.isExposureModeSupported(.locked) {
            do {
                try device.lockForConfiguration()
                device.exposureMode = .locked
                device.unlockForConfiguration()
                didAutoLockExposureForRecording = true
                DispatchQueue.main.async {
                    self.activeISOLabel = "曝光录锁"
                }
            } catch {}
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

    // MARK: - Exposure & Anti-Breathing 50Hz Shutter Priority (Proportional ISO Scaling)
    private func applyExposure(
        snapshot: CameraSettingsSnapshot,
        preferredInitialISO: Float? = nil,
        autoISOStartDelay: TimeInterval = 0.12
    ) {
        guard let device = videoDevice else { return }
        filteredErrorEV = 0.0
        isActivelyAdjustingISO = false

        if snapshot.antiFlicker50Hz && device.isExposureModeSupported(.custom) {
            let denom = snapshot.frameRate.antiFlickerShutterDenominator
            let targetDuration = clampedDuration(CMTime(value: 1, timescale: denom), device: device)
            let minISO = device.activeFormat.minISO
            let maxISO = device.activeFormat.maxISO

            let scaledISO: Float
            if let preferred = preferredInitialISO, preferred.isFinite && preferred > 0 {
                // Direct 1:1 restore (e.g. returning from playback) — never use cold-boot exposureDuration!
                scaledISO = preferred
            } else {
                // Proportionally scale initial ISO by (oldDuration / newDuration) so switching from 1/500s -> 1/100s
                // NEVER produces a +2.3 EV bright flash!
                let oldDurSec = device.exposureDuration.seconds
                let newDurSec = targetDuration.seconds
                let currentISO = device.iso > 0 ? device.iso : min(max(200, minISO), maxISO)
                if oldDurSec.isFinite && oldDurSec > 0 && newDurSec.isFinite && newDurSec > 0 {
                    scaledISO = currentISO * Float(oldDurSec / newDurSec)
                } else {
                    scaledISO = currentISO
                }
            }
            let safeISO = min(max(scaledISO, minISO), maxISO)

            do {
                try device.lockForConfiguration()
                device.setExposureModeCustom(duration: targetDuration, iso: safeISO, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {}

            let hitMinFloor = (scaledISO < minISO * 0.85)
            DispatchQueue.main.async {
                self.activeShutterLabel = "1/\(denom)s"
                self.activeISOLabel = snapshot.lockISO ? "ISO \(Int(safeISO)) 锁" : "ISO \(Int(safeISO))"
                if self.antiFlickerOverexposureWarning != hitMinFloor {
                    self.antiFlickerOverexposureWarning = hitMinFloor
                }
            }

            if snapshot.lockISO {
                stopAutoISOLoop()
            } else {
                startAutoISOLoop(shutterDenominator: denom, initialDelay: autoISOStartDelay)
            }
        } else {
            stopAutoISOLoop()
            do {
                try device.lockForConfiguration()
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                let clampedBias = min(max(snapshot.exposureBias, device.minExposureTargetBias), device.maxExposureTargetBias)
                device.setExposureTargetBias(clampedBias, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {}

            DispatchQueue.main.async {
                self.activeShutterLabel = "自动快门"
                self.activeISOLabel = "AUTO"
                if self.antiFlickerOverexposureWarning {
                    self.antiFlickerOverexposureWarning = false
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

            let rawErrorEV = device.exposureTargetOffset - snap.exposureBias
            self.filteredErrorEV = self.filteredErrorEV * 0.65 + rawErrorEV * 0.35

            let minISO = device.activeFormat.minISO
            let maxISO = device.activeFormat.maxISO
            let currentISO = max(device.iso, minISO)

            // Detect bright-light overexposure when ISO hits hardware minimum under 1/100s or 1/50s shutter
            let isOverexposed = (currentISO <= minISO + 2.0) && (self.filteredErrorEV > 0.35)
            let isCleared = (currentISO > minISO + 5.0) || (self.filteredErrorEV < 0.20)
            if isOverexposed || isCleared {
                let flag = isOverexposed
                DispatchQueue.main.async {
                    if self.antiFlickerOverexposureWarning != flag {
                        self.antiFlickerOverexposureWarning = flag
                    }
                }
            }

            if !self.isActivelyAdjustingISO {
                if abs(self.filteredErrorEV) < 0.18 {
                    return
                }
                self.isActivelyAdjustingISO = true
            } else if abs(self.filteredErrorEV) < 0.08 {
                self.isActivelyAdjustingISO = false
                return
            }

            // Adaptive step: converges promptly on large brightness jumps while remaining silky smooth near target
            let absError = abs(self.filteredErrorEV)
            let maxStepEV: Float = absError > 0.6 ? 0.18 : 0.07
            let gainScale: Float = absError > 0.6 ? 0.30 : 0.20
            let stepEV = min(max(-self.filteredErrorEV * gainScale, -maxStepEV), maxStepEV)
            let factor = pow(2.0, stepEV)
            let nextISO = min(max(currentISO * factor, minISO), maxISO)

            // Relative threshold (1% or >= 0.5 ISO) fixes permanent deadlock when currentISO < 47 (iPhone 17 Pro Max minISO ~23-45)!
            let minDeltaISO = max(0.5, currentISO * 0.01)
            guard abs(nextISO - currentISO) >= minDeltaISO else { return }

            let targetDuration = self.clampedDuration(CMTime(value: 1, timescale: shutterDenominator), device: device)
            do {
                try device.lockForConfiguration()
                device.setExposureModeCustom(duration: targetDuration, iso: nextISO, completionHandler: nil)
                device.unlockForConfiguration()
                let isoInt = Int(nextISO)
                DispatchQueue.main.async {
                    let label = "ISO \(isoInt)"
                    if self.activeISOLabel != label {
                        self.activeISOLabel = label
                    }
                }
            } catch {}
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

            // Check available storage before starting capture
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

            // Ensure hardware format is already aligned with requested frameRate (guards against 35ms debounce race)
            if self.appliedFrameRateOnSessionQueue != snap.frameRate {
                self.session.beginConfiguration()
                self.configureBestSDRFormatInsideConfiguration(
                    device: device,
                    targetPreset: snap.frameRate,
                    zoomFactor: snap.selectedLens.targetZoomFactor
                )
                self.configureVideoDataConnection(device: device, snapshot: snap)
                self.session.commitConfiguration()
                self.appliedFrameRateOnSessionQueue = snap.frameRate
                self.appliedLensOnSessionQueue = snap.selectedLens
                self.appliedMirrorOnSessionQueue = snap.mirrorRecordedVideo
                self.appliedFrontStabOnSessionQueue = snap.frontVideoStabilization
                self.appliedRearStabOnSessionQueue = snap.rearStabilization
                self.appliedLockPortraitOnSessionQueue = snap.lockPortraitOrientation
                self.updateCachedCapabilitiesOnSessionQueue(for: device)
            }

            // Lock White Balance & Exposure right before first frame is encoded!
            self.lockColorAndExposureForRecordingIfNeeded(snapshot: snap)
            self.configureVideoDataConnection(device: device, snapshot: snap)

            // Stage in Application Support/PendingRecordings/ with UUID so crashes never lose 10s fragments
            let fileName = "PurePrompter_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(8)).mov"
            let outputURL = Self.pendingRecordingsDirectoryURL().appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: outputURL)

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

            // Iron Rule #10: STRICTLY check availableVideoCodecTypesForAssetWriter BEFORE querying
            // recommendedVideoSettings(forVideoCodecType:). At 4K 60fps, .h264 is NOT in availableVideoCodecTypes
            // and passing an unsupported codec throws an uncaught ObjC NSInvalidArgumentException!
            let supportedCodecs = self.videoDataOutput.availableVideoCodecTypesForAssetWriter(writingTo: .mov)
            let recHEVCSettings: [String: Any]? = supportedCodecs.contains(.hevc)
                ? self.videoDataOutput.recommendedVideoSettings(forVideoCodecType: .hevc, assetWriterOutputFileType: .mov)
                : nil
            let recH264Settings: [String: Any]? = supportedCodecs.contains(.h264)
                ? self.videoDataOutput.recommendedVideoSettings(forVideoCodecType: .h264, assetWriterOutputFileType: .mov)
                : nil
            let recDefaultVideoSettings = self.videoDataOutput.recommendedVideoSettingsForAssetWriter(writingTo: .mov)
            let recAudioSettings = expectAudio ? self.audioDataOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov) : nil

            // Synchronously read cached audio format & enable forwarding under audioStateLock (ZERO 2-hop race!)
            self.audioStateLock.lock()
            self.isRecordingForAudioQueue = true
            self.shouldForwardAudioToWriter = true
            let cachedSR = self.cachedAudioSampleRate
            let cachedCh = self.cachedAudioChannels
            self.audioStateLock.unlock()

            // Single direct FIFO dispatch to writerQueue guarantees arming ALWAYS precedes any subsequent stop
            self.writerQueue.async { [weak self] in
                guard let self else { return }
                self.pendingRecommendedHEVCSettings = recHEVCSettings
                self.pendingRecommendedH264Settings = recH264Settings
                self.pendingRecommendedDefaultVideoSettings = recDefaultVideoSettings
                self.pendingRecommendedAudioSettings = recAudioSettings
                self.pendingAudioSampleRate = cachedSR
                self.pendingAudioChannels = cachedCh
                self.currentOutputURL = outputURL
                self.pendingWriterFPS = actualFPS
                self.pendingTargetBitrateBps = scaledBitrate
                self.expectAudioTrackForSync = expectAudio
                self.writerArmedAt = CFAbsoluteTimeGetCurrent()
                self.pendingSyncAudioBuffers.removeAll(keepingCapacity: true)
                self.sessionStartPTS = .invalid
                self.lastVideoEndPTS = .invalid
                self.lastAudioEndPTS = .invalid
                self.lastWriterFailureReason = nil
                self.assetWriter = nil
                self.videoWriterInput = nil
                self.audioWriterInput = nil
                self.hasStartedWriterSession = false
                self.isFinishingWriter = false
                self.isWriterActive = true

                // First-frame safety timeout (3.0s) so isStartingRecording can never hang forever
                self.writerFirstFrameTimeoutWorkItem?.cancel()
                let timeoutItem = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    guard self.isWriterActive && !self.hasStartedWriterSession && !self.isFinishingWriter else { return }
                    self.logger.error("Timed out waiting for first video frame on writerQueue")
                    self.isWriterActive = false
                    let urlToClean = self.currentOutputURL
                    self.cleanupWriterStateOnWriterQueue()
                    if let urlToClean { try? FileManager.default.removeItem(at: urlToClean) }
                    self.finalizeRecordingLifecycle(
                        outputURL: nil,
                        isPlayable: false,
                        wasInterrupted: false,
                        errorDescription: "相机首帧响应超时，请重试"
                    )
                }
                self.writerFirstFrameTimeoutWorkItem = timeoutItem
                self.writerQueue.asyncAfter(deadline: .now() + 3.0, execute: timeoutItem)
            }
        }
    }

    func stopRecording() {
        sessionQueue.async { [weak self] in
            guard let self, self.isRecordingOnSessionQueue else { return }
            self.finishWriterRecording(wasInterrupted: false)
        }
    }

    private func finishWriterRecording(wasInterrupted: Bool) {
        writerQueue.async { [weak self] in
            guard let self else { return }
            guard self.isWriterActive && !self.isFinishingWriter else { return }
            self.isWriterActive = false
            self.isFinishingWriter = true
            self.writerFirstFrameTimeoutWorkItem?.cancel()
            self.writerFirstFrameTimeoutWorkItem = nil

            guard let writer = self.assetWriter,
                  let outputURL = self.currentOutputURL,
                  self.hasStartedWriterSession else {
                let urlToClean = self.currentOutputURL
                self.cleanupWriterStateOnWriterQueue()
                if let urlToClean { try? FileManager.default.removeItem(at: urlToClean) }
                self.finalizeRecordingLifecycle(
                    outputURL: nil,
                    isPlayable: false,
                    wasInterrupted: wasInterrupted,
                    errorDescription: "录制时间过短，未捕获到有效视频帧"
                )
                return
            }

            // Only call endSession & markAsFinished when writer is actively .writing
            if writer.status == .writing {
                if self.lastVideoEndPTS.isValid && self.lastAudioEndPTS.isValid {
                    let gap = CMTimeSubtract(self.lastVideoEndPTS, self.lastAudioEndPTS).seconds
                    // If audio dropped out > 0.5s early, do NOT truncate valid trailing video!
                    let endPTS = (gap > 0.5) ? self.lastVideoEndPTS : CMTimeMinimum(self.lastVideoEndPTS, self.lastAudioEndPTS)
                    if self.sessionStartPTS.isValid && CMTimeCompare(endPTS, self.sessionStartPTS) > 0 {
                        writer.endSession(atSourceTime: endPTS)
                    }
                } else if self.lastVideoEndPTS.isValid && self.sessionStartPTS.isValid && CMTimeCompare(self.lastVideoEndPTS, self.sessionStartPTS) > 0 {
                    writer.endSession(atSourceTime: self.lastVideoEndPTS)
                }
                self.videoWriterInput?.markAsFinished()
                self.audioWriterInput?.markAsFinished()
            }

            writer.finishWriting { [weak self] in
                guard let self else { return }
                let status = writer.status
                let errDesc: String?
                if let err = writer.error as NSError? {
                    if let underlying = err.userInfo[NSUnderlyingErrorKey] as? NSError {
                        errDesc = "\(err.localizedDescription) (code \(err.code)/\(underlying.code))"
                    } else {
                        errDesc = "\(err.localizedDescription) (code \(err.code))"
                    }
                } else {
                    errDesc = nil
                }
                let fileExists = FileManager.default.fileExists(atPath: outputURL.path)
                let fileSize = (try? outputURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                let isPlayable = (status == .completed) && fileExists && fileSize > 0

                if !isPlayable {
                    // Preserve any already-flushed 10s fragmented footage (>= 64KB) for crash/failure recovery!
                    if fileExists && fileSize >= 64 * 1024 {
                        self.logger.warning("Writer failed (\(errDesc ?? "unknown")), preserving \(fileSize) bytes for PendingRecordings recovery")
                    } else {
                        try? FileManager.default.removeItem(at: outputURL)
                    }
                }

                self.writerQueue.async { [weak self] in
                    self?.cleanupWriterStateOnWriterQueue()
                }
                self.finalizeRecordingLifecycle(
                    outputURL: isPlayable ? outputURL : nil,
                    isPlayable: isPlayable,
                    wasInterrupted: wasInterrupted,
                    errorDescription: isPlayable ? nil : (errDesc ?? "视频封装失败（已保留可抢救片段）")
                )
            }
        }
    }

    private func cleanupWriterStateOnWriterQueue() {
        writerFirstFrameTimeoutWorkItem?.cancel()
        writerFirstFrameTimeoutWorkItem = nil
        assetWriter = nil
        videoWriterInput = nil
        audioWriterInput = nil
        pendingRecommendedHEVCSettings = nil
        pendingRecommendedH264Settings = nil
        pendingRecommendedDefaultVideoSettings = nil
        pendingRecommendedAudioSettings = nil
        currentOutputURL = nil
        hasStartedWriterSession = false
        isWriterActive = false
        isFinishingWriter = false
        pendingSyncAudioBuffers.removeAll(keepingCapacity: true)
        sessionStartPTS = .invalid
        lastVideoEndPTS = .invalid
        lastAudioEndPTS = .invalid
        lastWriterFailureReason = nil
    }

    private func handleRecordingDidStartOnMain() {
        DispatchQueue.main.async {
            self.isStartingRecording = false
            self.isRecording = true
            self.recordingStartTime = Date()
            self.recordingStatus.recordingSeconds = 0

            self.recordTimer?.invalidate()
            self.recordTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                guard let self, let start = self.recordingStartTime else { return }
                let secs = max(0, Int(Date().timeIntervalSince(start)))
                if self.recordingStatus.recordingSeconds != secs {
                    self.recordingStatus.recordingSeconds = secs
                }
            }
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

        DispatchQueue.main.async {
            let elapsed = self.recordingStartTime.map { Date().timeIntervalSince($0) } ?? TimeInterval(self.recordingStatus.recordingSeconds)

            self.isStartingRecording = false
            self.isRecording = false
            self.recordTimer?.invalidate()
            self.recordTimer = nil
            self.recordingStartTime = nil

            if isPlayable, let url = outputURL {
                self.onRecordingFinished?(url, elapsed, wasInterrupted)
            } else {
                if let errorDescription {
                    self.onRecordingError?("录制出错：\(errorDescription)")
                }
                // Surface any preserved fragmented file in PendingRecordings recovery banner
                self.scanPendingRecoveryClips()
                // No Photos save will run, so release any background task now
                self.endShortBackgroundTask()
            }

            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                self.isRecordingOnSessionQueue = false
                if self.shouldPauseSessionAfterRecording {
                    self.shouldPauseSessionAfterRecording = false
                    self.didAutoLockWBForRecording = false
                    self.didAutoLockExposureForRecording = false
                    self.pauseSessionAndTimersOnSessionQueue()
                    // Do NOT prematurely cut off backgroundTask at 2.0s; let MainCameraView call
                    // notifyBackgroundSaveCompleted() when PhotoLibraryManager finishes (or iOS expiration handler).
                } else {
                    self.restoreColorAndExposureAfterRecording()
                }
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
        let alertEnabled = currentSnapshot().externalMicNoSignalAlert
        guard alertEnabled && isExternalMicOnSessionQueue else {
            if isExternalMicNoSignalOnSessionQueue {
                isExternalMicNoSignalOnSessionQueue = false
                DispatchQueue.main.async {
                    self.audioMeter.isExternalMicNoSignal = false
                    self.audioMeter.isNoSignalAlertDismissed = false
                }
            }
            return
        }

        let now = Date()
        recentExternalMicAvgDB.append(avgDB)
        if recentExternalMicAvgDB.count > 16 {
            recentExternalMicAvgDB.removeFirst(recentExternalMicAvgDB.count - 16)
        }

        let fluctuationDB: Float
        if recentExternalMicAvgDB.count >= 4,
           let minDB = recentExternalMicAvgDB.min(),
           let maxDB = recentExternalMicAvgDB.max() {
            fluctuationDB = maxDB - minDB
        } else {
            fluctuationDB = 0.0
        }

        let hasClearVoice = (segments >= 2) || (peakDB > -42.0)
        let hasSubtleFluctuation = (segments >= 1 || peakDB > -48.0) && (fluctuationDB >= 1.2)
        let hasActiveSignal = hasClearVoice || hasSubtleFluctuation

        if hasActiveSignal {
            lastExternalMicSignalTime = now
            hasDetectedExternalMicSignalSinceConnect = true
            if isExternalMicNoSignalOnSessionQueue {
                isExternalMicNoSignalOnSessionQueue = false
                DispatchQueue.main.async {
                    self.audioMeter.isExternalMicNoSignal = false
                    self.audioMeter.isNoSignalAlertDismissed = false
                }
            }
            return
        }

        let referenceTime = lastExternalMicSignalTime ?? externalMicConnectedAt ?? now
        let silentSeconds = now.timeIntervalSince(referenceTime)
        let threshold: TimeInterval
        if !hasDetectedExternalMicSignalSinceConnect {
            threshold = 2.5
        } else if isRecordingOnSessionQueue {
            threshold = 4.0
        } else {
            threshold = 5.0
        }

        if silentSeconds >= threshold && !isExternalMicNoSignalOnSessionQueue {
            isExternalMicNoSignalOnSessionQueue = true
            // Pure UI/state alert — STRICTLY NO UINotificationFeedbackGenerator during recording (Iron Rule #8)!
            DispatchQueue.main.async {
                self.audioMeter.isExternalMicNoSignal = true
            }
        }
    }

    // MARK: - Dynamic Stereo/Mono vDSP Audio Metering + Peak Hold (audioDataQueue)
    private func computeChannelRMSAndPeak(
        dataPtr: UnsafeMutableRawPointer,
        byteSize: Int,
        isFloat: Bool,
        bitsPerChannel: UInt32,
        stride: Int,
        channelOffset: Int
    ) -> (rms: Float, peak: Float)? {
        if isFloat && bitsPerChannel == 32 {
            let totalSamples = byteSize / MemoryLayout<Float>.size
            let frameCount = totalSamples / max(1, stride)
            guard frameCount > 0, channelOffset < totalSamples else { return nil }
            let basePtr = dataPtr.assumingMemoryBound(to: Float.self).advanced(by: channelOffset)
            var rms: Float = 0
            var peak: Float = 0
            vDSP_rmsqv(basePtr, vDSP_Stride(stride), &rms, vDSP_Length(frameCount))
            vDSP_maxmgv(basePtr, vDSP_Stride(stride), &peak, vDSP_Length(frameCount))
            return (rms, peak)
        } else if bitsPerChannel == 16 {
            let totalSamples = byteSize / MemoryLayout<Int16>.size
            let frameCount = totalSamples / max(1, stride)
            guard frameCount > 0, channelOffset < totalSamples else { return nil }
            if pcmFloatScratchOnAudioQueue.count < frameCount {
                pcmFloatScratchOnAudioQueue = [Float](repeating: 0, count: frameCount)
            }
            let basePtr = dataPtr.assumingMemoryBound(to: Int16.self).advanced(by: channelOffset)
            var rms: Float = 0
            var peak: Float = 0
            pcmFloatScratchOnAudioQueue.withUnsafeMutableBufferPointer { buf in
                guard let dst = buf.baseAddress else { return }
                vDSP_vflt16(basePtr, vDSP_Stride(stride), dst, 1, vDSP_Length(frameCount))
                vDSP_rmsqv(dst, 1, &rms, vDSP_Length(frameCount))
                vDSP_maxmgv(dst, 1, &peak, vDSP_Length(frameCount))
            }
            let invMax: Float = 1.0 / 32768.0
            return (rms * invMax, peak * invMax)
        }
        return nil
    }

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

        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }
        let asbd = asbdPtr.pointee

        // Dynamically size AudioBufferList so non-interleaved stereo (e.g. DJI Mic dual-TX split track) NEVER fails!
        var neededSize: Int = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard sizeStatus == noErr, neededSize >= MemoryLayout<AudioBufferList>.size else { return }

        let rawABL = UnsafeMutableRawPointer.allocate(byteCount: neededSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawABL.deallocate() }
        let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: neededSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard !abl.isEmpty else { return }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let bits = asbd.mBitsPerChannel

        var leftStats: (rms: Float, peak: Float)?
        var rightStats: (rms: Float, peak: Float)?
        var isStereo = false

        if abl.count >= 2 {
            // Non-interleaved stereo (Buffer 0 = Left, Buffer 1 = Right)
            isStereo = true
            if let d0 = abl[0].mData, abl[0].mDataByteSize > 0 {
                leftStats = computeChannelRMSAndPeak(dataPtr: d0, byteSize: Int(abl[0].mDataByteSize), isFloat: isFloat, bitsPerChannel: bits, stride: 1, channelOffset: 0)
            }
            if let d1 = abl[1].mData, abl[1].mDataByteSize > 0 {
                rightStats = computeChannelRMSAndPeak(dataPtr: d1, byteSize: Int(abl[1].mDataByteSize), isFloat: isFloat, bitsPerChannel: bits, stride: 1, channelOffset: 0)
            }
        } else if let d0 = abl[0].mData, abl[0].mDataByteSize > 0 {
            let channels = max(1, Int(asbd.mChannelsPerFrame))
            if channels >= 2 {
                // Interleaved stereo (L, R, L, R...)
                isStereo = true
                leftStats = computeChannelRMSAndPeak(dataPtr: d0, byteSize: Int(abl[0].mDataByteSize), isFloat: isFloat, bitsPerChannel: bits, stride: channels, channelOffset: 0)
                rightStats = computeChannelRMSAndPeak(dataPtr: d0, byteSize: Int(abl[0].mDataByteSize), isFloat: isFloat, bitsPerChannel: bits, stride: channels, channelOffset: 1)
            } else {
                // Mono
                isStereo = false
                leftStats = computeChannelRMSAndPeak(dataPtr: d0, byteSize: Int(abl[0].mDataByteSize), isFloat: isFloat, bitsPerChannel: bits, stride: 1, channelOffset: 0)
                rightStats = leftStats
            }
        }

        // Keep retained blockBuffer alive until all pointer reads above have finished
        _ = blockBuffer

        guard let lStats = leftStats else { return }
        let rStats = rightStats ?? lStats

        let leftAvgDB: Float = lStats.rms > 1e-8 ? (20.0 * log10(lStats.rms)) : -160.0
        let leftPeakDB: Float = lStats.peak > 1e-8 ? (20.0 * log10(lStats.peak)) : -160.0
        let rightAvgDB: Float = rStats.rms > 1e-8 ? (20.0 * log10(rStats.rms)) : -160.0
        let rightPeakDB: Float = rStats.peak > 1e-8 ? (20.0 * log10(rStats.peak)) : -160.0

        let leftNorm = min(max((leftAvgDB + 55.0) / 55.0, 0.0), 1.0)
        let rightNorm = min(max((rightAvgDB + 55.0) / 55.0, 0.0), 1.0)
        let leftClip = leftPeakDB > -1.5
        let rightClip = rightPeakDB > -1.5

        // Peak-hold with 0.7s hold window and smooth decay
        let holdDuration: CFAbsoluteTime = 0.7
        let decayPerSec: Float = 0.65
        let safeDt = Float(min(max(dt, 0.01), 0.5))

        if leftNorm >= leftPeakHoldValue {
            leftPeakHoldValue = leftNorm
            leftPeakHoldTime = now
        } else if now - leftPeakHoldTime > holdDuration {
            leftPeakHoldValue = max(leftNorm, leftPeakHoldValue - decayPerSec * safeDt)
        }

        if rightNorm >= rightPeakHoldValue {
            rightPeakHoldValue = rightNorm
            rightPeakHoldTime = now
        } else if now - rightPeakHoldTime > holdDuration {
            rightPeakHoldValue = max(rightNorm, rightPeakHoldValue - decayPerSec * safeDt)
        }

        let peakHoldL = leftPeakHoldValue
        let peakHoldR = rightPeakHoldValue

        let combinedAvgDB = max(leftAvgDB, rightAvgDB)
        let combinedPeakDB = max(leftPeakDB, rightPeakDB)
        let combinedNorm = max(leftNorm, rightNorm)
        let segments = Int((combinedNorm * 10.0).rounded())
        let clipping = leftClip || rightClip

        // Only dispatch silence check to sessionQueue when an external mic is actually active!
        if isExternalMic {
            sessionQueue.async { [weak self] in
                self?.evaluateExternalMicSignalOnSessionQueue(avgDB: combinedAvgDB, peakDB: combinedPeakDB, segments: segments)
            }
        }

        DispatchQueue.main.async {
            if abs(self.audioMeter.leftLevel - leftNorm) >= 0.01 {
                self.audioMeter.leftLevel = leftNorm
            }
            if abs(self.audioMeter.rightLevel - rightNorm) >= 0.01 {
                self.audioMeter.rightLevel = rightNorm
            }
            if abs(self.audioMeter.leftPeak - peakHoldL) >= 0.01 {
                self.audioMeter.leftPeak = peakHoldL
            }
            if abs(self.audioMeter.rightPeak - peakHoldR) >= 0.01 {
                self.audioMeter.rightPeak = peakHoldR
            }
            if self.audioMeter.isStereo != isStereo {
                self.audioMeter.isStereo = isStereo
            }
            if self.audioMeter.leftClipping != leftClip {
                self.audioMeter.leftClipping = leftClip
            }
            if self.audioMeter.rightClipping != rightClip {
                self.audioMeter.rightClipping = rightClip
            }
            if self.audioMeter.activeSegments != segments {
                self.audioMeter.activeSegments = segments
            }
            if self.audioMeter.isClipping != clipping {
                self.audioMeter.isClipping = clipping
            }
        }
    }

    // MARK: - AVAssetWriter Setup with 4-Tier Verified First-Frame Rescue Fallback (Iron Rule #10)
    private enum WriterAttemptTier: String {
        case customHEVC
        case safeAppleHEVC
        case appleDefault
        case rescueH264
    }

    private func describeWriterError(_ error: Error?) -> String {
        guard let err = error as NSError? else { return "unknown" }
        if let underlying = err.userInfo[NSUnderlyingErrorKey] as? NSError {
            return "\(err.localizedDescription) (code \(err.code)/\(underlying.code))"
        }
        return "\(err.localizedDescription) (code \(err.code))"
    }

    private func setupAssetWriterOnWriterQueue(firstVideoSampleBuffer: CMSampleBuffer, startPTS: CMTime) -> Bool {
        guard let baseOutputURL = currentOutputURL,
              let formatDesc = CMSampleBufferGetFormatDescription(firstVideoSampleBuffer) else {
            return false
        }
        let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
        let width = Int(dims.width)
        let height = Int(dims.height)
        guard width > 0 && height > 0 else { return false }

        lastWriterFailureReason = nil

        func attemptURL(for tier: WriterAttemptTier) -> URL {
            if tier == .customHEVC { return baseOutputURL }
            let baseName = baseOutputURL.deletingPathExtension().lastPathComponent
            let ext = baseOutputURL.pathExtension
            return baseOutputURL.deletingLastPathComponent().appendingPathComponent("\(baseName)_\(tier.rawValue).\(ext)")
        }

        // Tier 1: Pure HEVC with user bitrate preset, IPPP, 1s GOP (verified through actual first-frame VideoToolbox append!)
        if tryStartWriterOnWriterQueue(
            outputURL: attemptURL(for: .customHEVC),
            width: width,
            height: height,
            startPTS: startPTS,
            firstVideoSampleBuffer: firstVideoSampleBuffer,
            tier: .customHEVC
        ) {
            return true
        }

        // Tier 2: Unmodified Apple HEVC recommended settings + safe audio (fresh URL avoids cancelWriting file race)
        logger.warning("Tier 1 custom HEVC failed (\(self.lastWriterFailureReason ?? "unknown")); retrying Tier 2 safe Apple HEVC")
        try? FileManager.default.removeItem(at: baseOutputURL)
        let tier2URL = attemptURL(for: .safeAppleHEVC)
        if tryStartWriterOnWriterQueue(
            outputURL: tier2URL,
            width: width,
            height: height,
            startPTS: startPTS,
            firstVideoSampleBuffer: firstVideoSampleBuffer,
            tier: .safeAppleHEVC
        ) {
            DispatchQueue.main.async {
                self.onLowDiskSpaceWarning?("⚠️ 已自动切回原生 HEVC 保底参数继续录制")
            }
            return true
        }

        // Tier 3: 100% unmodified Apple default recommendedVideoSettingsForAssetWriter + raw recommended audio
        logger.warning("Tier 2 safe Apple HEVC failed (\(self.lastWriterFailureReason ?? "unknown")); retrying Tier 3 Apple default")
        try? FileManager.default.removeItem(at: tier2URL)
        let tier3URL = attemptURL(for: .appleDefault)
        if tryStartWriterOnWriterQueue(
            outputURL: tier3URL,
            width: width,
            height: height,
            startPTS: startPTS,
            firstVideoSampleBuffer: firstVideoSampleBuffer,
            tier: .appleDefault
        ) {
            DispatchQueue.main.async {
                self.onLowDiskSpaceWarning?("⚠️ 已自动切回系统原生保底参数继续录制")
            }
            return true
        }

        // Tier 4: H.264 rescue fallback (strictly only when supported by hardware for this resolution/FPS)
        logger.warning("Tier 3 Apple default failed (\(self.lastWriterFailureReason ?? "unknown")); retrying Tier 4 H.264 rescue")
        try? FileManager.default.removeItem(at: tier3URL)
        let tier4URL = attemptURL(for: .rescueH264)
        if tryStartWriterOnWriterQueue(
            outputURL: tier4URL,
            width: width,
            height: height,
            startPTS: startPTS,
            firstVideoSampleBuffer: firstVideoSampleBuffer,
            tier: .rescueH264
        ) {
            DispatchQueue.main.async {
                self.onLowDiskSpaceWarning?("⚠️ 已自动切回 H.264 终极保底编码继续录制")
            }
            return true
        }

        try? FileManager.default.removeItem(at: tier4URL)
        return false
    }

    private func adaptiveAudioBitrate(sampleRate: Double, channels: Int) -> Int {
        if sampleRate <= 16_000 { return 64_000 }
        if sampleRate <= 24_000 { return 96_000 }
        return channels >= 2 ? 192_000 : 128_000
    }

    private func buildCustomAudioOutputSettings() -> [String: Any]? {
        guard var recAudio = pendingRecommendedAudioSettings else { return nil }
        let safeSampleRate = pendingAudioSampleRate > 8000 ? pendingAudioSampleRate : 48_000
        let safeChannels = min(max(pendingAudioChannels, 1), 2)
        let sr = (recAudio[AVSampleRateKey] as? NSNumber)?.doubleValue ?? safeSampleRate
        let ch = (recAudio[AVNumberOfChannelsKey] as? NSNumber)?.intValue ?? safeChannels

        // Strictly remove mutually exclusive keys before setting AVEncoderBitRateKey (prevents NSInvalidArgumentException!)
        recAudio.removeValue(forKey: AVEncoderBitRatePerChannelKey)
        recAudio.removeValue(forKey: AVEncoderBitRateStrategyKey)
        recAudio.removeValue(forKey: AVEncoderAudioQualityForVBRKey)
        recAudio[AVEncoderBitRateKey] = adaptiveAudioBitrate(sampleRate: sr, channels: ch)
        return recAudio
    }

    private func buildSafeGenericAudioOutputSettings() -> [String: Any] {
        let safeSampleRate = pendingAudioSampleRate > 8000 ? pendingAudioSampleRate : 48_000
        let safeChannels = min(max(pendingAudioChannels, 1), 2)

        var channelLayout = AudioChannelLayout()
        channelLayout.mChannelLayoutTag = (safeChannels >= 2)
            ? kAudioChannelLayoutTag_Stereo
            : kAudioChannelLayoutTag_Mono
        let channelLayoutData = withUnsafeBytes(of: &channelLayout) { Data($0) }

        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: safeSampleRate,
            AVNumberOfChannelsKey: safeChannels,
            AVChannelLayoutKey: channelLayoutData,
            AVEncoderBitRateKey: adaptiveAudioBitrate(sampleRate: safeSampleRate, channels: safeChannels)
        ]
    }

    private func tryStartWriterOnWriterQueue(
        outputURL: URL,
        width: Int,
        height: Int,
        startPTS: CMTime,
        firstVideoSampleBuffer: CMSampleBuffer,
        tier: WriterAttemptTier
    ) -> Bool {
        do {
            let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
            // Write fragmented headers every 10s so unexpected termination preserves recorded footage
            writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)

            var videoSettings: [String: Any]
            switch tier {
            case .customHEVC, .safeAppleHEVC:
                // Never seed HEVC from an H.264 default dictionary; only use pure HEVC recommended settings or clean minimal HEVC.
                videoSettings = pendingRecommendedHEVCSettings ?? [:]
                videoSettings[AVVideoCodecKey] = AVVideoCodecType.hevc
                videoSettings[AVVideoWidthKey] = width
                videoSettings[AVVideoHeightKey] = height

                var compression = (videoSettings[AVVideoCompressionPropertiesKey] as? [String: Any]) ?? [:]
                // Strictly strip H.264-only keys that trigger VideoToolbox -17691 SessionMalfunction on HEVC (Iron Rule #10)
                compression.removeValue(forKey: AVVideoH264EntropyModeKey)
                compression.removeValue(forKey: AVVideoProfileLevelKey)

                if tier == .customHEVC {
                    compression[AVVideoAverageBitRateKey] = pendingTargetBitrateBps
                    compression[AVVideoExpectedSourceFrameRateKey] = pendingWriterFPS
                    compression[AVVideoMaxKeyFrameIntervalKey] = max(1, pendingWriterFPS)
                    compression[AVVideoAllowFrameReorderingKey] = false
                }
                if !compression.isEmpty {
                    videoSettings[AVVideoCompressionPropertiesKey] = compression
                }

            case .appleDefault:
                guard var defaultSettings = pendingRecommendedDefaultVideoSettings else {
                    return false
                }
                defaultSettings[AVVideoWidthKey] = width
                defaultSettings[AVVideoHeightKey] = height
                videoSettings = defaultSettings

            case .rescueH264:
                if var h264Settings = pendingRecommendedH264Settings {
                    h264Settings[AVVideoCodecKey] = AVVideoCodecType.h264
                    h264Settings[AVVideoWidthKey] = width
                    h264Settings[AVVideoHeightKey] = height
                    videoSettings = h264Settings
                } else if max(width, height) <= 1920 {
                    videoSettings = [
                        AVVideoCodecKey: AVVideoCodecType.h264,
                        AVVideoWidthKey: width,
                        AVVideoHeightKey: height
                    ]
                } else {
                    // Never force H.264 at 4K when hardware did not advertise H.264 support
                    return false
                }
            }

            // Validate settings BEFORE creating AVAssetWriterInput so invalid combinations return false instead of throwing NSException
            guard writer.canApply(outputSettings: videoSettings, forMediaType: .video) else {
                lastWriterFailureReason = "video outputSettings rejected by AVAssetWriter (tier=\(tier.rawValue))"
                logger.error("\(self.lastWriterFailureReason ?? "")")
                return false
            }

            let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vInput.expectsMediaDataInRealTime = true
            guard writer.canAdd(vInput) else {
                lastWriterFailureReason = "AVAssetWriter cannot add video input (tier=\(tier.rawValue))"
                logger.error("\(self.lastWriterFailureReason ?? "")")
                return false
            }
            writer.add(vInput)

            var createdAudioInput: AVAssetWriterInput?
            if expectAudioTrackForSync {
                var audioCandidates: [[String: Any]] = []
                if tier == .customHEVC, let customAudio = buildCustomAudioOutputSettings() {
                    audioCandidates.append(customAudio)
                }
                if let rawRecAudio = pendingRecommendedAudioSettings {
                    audioCandidates.append(rawRecAudio)
                }
                audioCandidates.append(buildSafeGenericAudioOutputSettings())

                for candidate in audioCandidates {
                    guard writer.canApply(outputSettings: candidate, forMediaType: .audio) else {
                        continue
                    }
                    let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: candidate)
                    aInput.expectsMediaDataInRealTime = true
                    if writer.canAdd(aInput) {
                        writer.add(aInput)
                        createdAudioInput = aInput
                        break
                    }
                }
            }

            guard writer.startWriting() else {
                let errInfo = describeWriterError(writer.error)
                lastWriterFailureReason = errInfo
                logger.error("AVAssetWriter failed startWriting (tier=\(tier.rawValue)): \(errInfo)")
                return false
            }

            writer.startSession(atSourceTime: startPTS)

            // Verify VideoToolbox actually accepts the first real frame BEFORE committing to this tier!
            // VideoToolbox -17691 / -11822 frequently surfaces on the first append(), not startWriting().
            guard vInput.isReadyForMoreMediaData,
                  vInput.append(firstVideoSampleBuffer),
                  writer.status == .writing else {
                let errInfo = describeWriterError(writer.error)
                lastWriterFailureReason = errInfo
                logger.error("AVAssetWriter failed first-frame append (tier=\(tier.rawValue)): \(errInfo)")
                writer.cancelWriting()
                return false
            }

            let videoPTS = CMSampleBufferGetPresentationTimeStamp(firstVideoSampleBuffer)
            let dur = CMSampleBufferGetDuration(firstVideoSampleBuffer)
            self.lastVideoEndPTS = (dur.isValid && dur.seconds > 0) ? CMTimeAdd(videoPTS, dur) : videoPTS

            self.assetWriter = writer
            self.videoWriterInput = vInput
            self.audioWriterInput = createdAudioInput
            self.currentOutputURL = outputURL
            self.stateLock.lock()
            self.activeRecordingURLOnLock = outputURL
            self.stateLock.unlock()
            self.sessionStartPTS = startPTS
            self.hasStartedWriterSession = true
            self.writerFirstFrameTimeoutWorkItem?.cancel()
            self.writerFirstFrameTimeoutWorkItem = nil
            return true
        } catch {
            let errInfo = describeWriterError(error)
            lastWriterFailureReason = errInfo
            logger.error("Failed creating AVAssetWriter (tier=\(tier.rawValue)): \(errInfo)")
            return false
        }
    }

    /// Zero-video-buffer-retain A/V sync startup (Iron Rule #9): waits up to 250ms for first audio packet
    /// (accommodating USB-C & Bluetooth route warm-up) without ever retaining CVPixelBuffers.
    private func startSynchronizedWriterOnFirstVideoFrame(_ videoSampleBuffer: CMSampleBuffer) {
        guard isWriterActive && !hasStartedWriterSession && !isFinishingWriter else { return }

        let waitedEnough = (CFAbsoluteTimeGetCurrent() - writerArmedAt) >= 0.25
        if expectAudioTrackForSync && pendingSyncAudioBuffers.isEmpty && !waitedEnough {
            return
        }

        let videoPTS = CMSampleBufferGetPresentationTimeStamp(videoSampleBuffer)
        if let firstAudio = pendingSyncAudioBuffers.first {
            let firstAudioPTS = CMSampleBufferGetPresentationTimeStamp(firstAudio)
            // If first buffered audio is slightly ahead of this video frame, wait 1 frame (~16ms)
            // without retaining videoSampleBuffer so startPTS == videoPTS >= firstAudioPTS!
            if CMTimeCompare(videoPTS, firstAudioPTS) < 0 && !waitedEnough {
                return
            }
        }
        let startPTS = videoPTS

        guard setupAssetWriterOnWriterQueue(firstVideoSampleBuffer: videoSampleBuffer, startPTS: startPTS) else {
            let reason = lastWriterFailureReason
            isWriterActive = false
            let urlToClean = currentOutputURL
            cleanupWriterStateOnWriterQueue()
            if let urlToClean { try? FileManager.default.removeItem(at: urlToClean) }
            let detail = reason.map { "无法初始化高清视频写入器（\($0)）" } ?? "无法初始化高清视频写入器"
            finalizeRecordingLifecycle(outputURL: nil, isPlayable: false, wasInterrupted: false, errorDescription: detail)
            return
        }

        handleRecordingDidStartOnMain()

        let bufferedAudios = pendingSyncAudioBuffers
        pendingSyncAudioBuffers.removeAll(keepingCapacity: true)
        for aBuf in bufferedAudios {
            let pts = CMSampleBufferGetPresentationTimeStamp(aBuf)
            guard CMTimeCompare(pts, startPTS) >= 0 else { continue }
            if let aInput = audioWriterInput, aInput.isReadyForMoreMediaData {
                if aInput.append(aBuf) {
                    let dur = CMSampleBufferGetDuration(aBuf)
                    lastAudioEndPTS = dur.isValid && dur.seconds > 0 ? CMTimeAdd(pts, dur) : pts
                } else if assetWriter?.status == .failed {
                    finishWriterRecording(wasInterrupted: true)
                    return
                }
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
            // Runs on writerQueue (Iron Rule #9: zero work in standby!)
            guard isWriterActive && !isFinishingWriter else { return }

            if !hasStartedWriterSession {
                startSynchronizedWriterOnFirstVideoFrame(sampleBuffer)
                return
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard !sessionStartPTS.isValid || CMTimeCompare(pts, sessionStartPTS) >= 0 else { return }
            if let vInput = videoWriterInput, vInput.isReadyForMoreMediaData {
                if vInput.append(sampleBuffer) {
                    let dur = CMSampleBufferGetDuration(sampleBuffer)
                    let endPTS = dur.isValid && dur.seconds > 0 ? CMTimeAdd(pts, dur) : pts
                    lastVideoEndPTS = endPTS
                } else if assetWriter?.status == .failed {
                    finishWriterRecording(wasInterrupted: true)
                }
            }
        } else if output === audioDataOutput {
            // Runs on audioDataQueue
            // 1. Update stereo/mono vDSP PCM audio meter & DJI Mic silence detector (throttled 8~12Hz)
            processAudioMeteringOnAudioQueue(sampleBuffer)

            // 2. Feed audio directly to offline Voice-Follow speech recognizer (zero AVAudioEngine conflict!)
            onAudioSampleBufferForSpeech?(sampleBuffer)

            // 3. Cache source audio format & check forwarding gate under lock (zero standby writerQueue dispatch!)
            var shouldForward = false
            if let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                audioStateLock.lock()
                if asbd.mSampleRate > 8000 { cachedAudioSampleRate = asbd.mSampleRate }
                if asbd.mChannelsPerFrame >= 1 { cachedAudioChannels = min(Int(asbd.mChannelsPerFrame), 2) }
                shouldForward = shouldForwardAudioToWriter
                audioStateLock.unlock()
            } else {
                audioStateLock.lock()
                shouldForward = shouldForwardAudioToWriter
                audioStateLock.unlock()
            }

            guard shouldForward else { return }
            writerQueue.async { [weak self] in
                guard let self, self.isWriterActive && !self.isFinishingWriter else { return }

                if !self.hasStartedWriterSession {
                    self.pendingSyncAudioBuffers.append(sampleBuffer)
                    if self.pendingSyncAudioBuffers.count > 8 {
                        self.pendingSyncAudioBuffers.removeFirst(self.pendingSyncAudioBuffers.count - 8)
                    }
                    return
                }

                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                guard !self.sessionStartPTS.isValid || CMTimeCompare(pts, self.sessionStartPTS) >= 0 else { return }
                if let aInput = self.audioWriterInput, aInput.isReadyForMoreMediaData {
                    if aInput.append(sampleBuffer) {
                        let dur = CMSampleBufferGetDuration(sampleBuffer)
                        let endPTS = dur.isValid && dur.seconds > 0 ? CMTimeAdd(pts, dur) : pts
                        self.lastAudioEndPTS = endPTS
                    } else if self.assetWriter?.status == .failed {
                        self.finishWriterRecording(wasInterrupted: true)
                    }
                }
            }
        }
    }
}
