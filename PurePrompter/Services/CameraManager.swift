import Foundation
import AVFoundation
import UIKit
import os

enum MicInputKind: Equatable {
    case builtIn
    case usbExternal
    case bluetooth
}

struct AudioInputOption: Identifiable, Equatable {
    let uid: String
    let name: String
    let portType: AVAudioSession.Port
    let kind: MicInputKind

    var id: String { uid }

    var kindLabel: String {
        switch kind {
        case .usbExternal: return "USB 外接麦"
        case .bluetooth: return "蓝牙耳机麦"
        case .builtIn: return "手机机内麦"
        }
    }

    var systemIcon: String {
        switch kind {
        case .usbExternal: return "mic.badge.plus"
        case .bluetooth: return "headphones"
        case .builtIn: return "mic.fill"
        }
    }
}

/// Isolated observable audio meter state so high-frequency bar updates ONLY re-render the tiny top-right badge
/// and NEVER trigger full-screen SwiftUI redraws of the 4K preview or teleprompter during recording.
final class AudioMeterModel: ObservableObject {
    @Published var activeSegments: Int = 0 // 0 ... 10
    @Published var isClipping: Bool = false
    @Published var micName: String = "iPhone 麦克风"
    @Published var isExternalMic: Bool = false
    @Published var micKind: MicInputKind = .builtIn
    @Published var activeInputUID: String = ""
    @Published var availableInputs: [AudioInputOption] = []
    /// nil = Auto priority (USB Mic > Bluetooth > Built-in); non-nil = user manually locked this input UID
    @Published var preferredInputUID: String? = nil
    /// True when an external mic receiver (e.g. DJI Mic RX) is connected but audio level has no fluctuation
    @Published var isExternalMicNoSignal: Bool = false
    /// Temporarily hides the large top warning banner until signal recovers, mic reconnects, or a new take begins
    @Published var isNoSignalAlertDismissed: Bool = false
}

enum AudioReadinessStatus {
    case ready
    case noAudioInput
    case externalMicNoSignal(micName: String)
}

final class CameraManager: NSObject, ObservableObject {
    private let logger = Logger(subsystem: "com.pureprompter.camera", category: "Camera")

    // MARK: - Capture Session
    let session = AVCaptureSession()
    let audioMeter = AudioMeterModel()
    private let sessionQueue = DispatchQueue(label: "com.pureprompter.camera.session")

    private var videoDevice: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private let videoDataOutput = AVCaptureVideoDataOutput()
    private let audioDataOutput = AVCaptureAudioDataOutput()
    private let writerQueue = DispatchQueue(label: "com.pureprompter.camera.writer", qos: .userInitiated)
    private let audioDataQueue = DispatchQueue(label: "com.pureprompter.camera.audio", qos: .userInitiated)
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var previewRotationObservation: NSKeyValueObservation?
    private var captureRotationObservation: NSKeyValueObservation?
    private var currentCaptureRotationAngle: CGFloat = 0

    // AVAssetWriter recording state (strictly accessed on writerQueue!)
    private var assetWriter: AVAssetWriter?
    private var videoWriterInput: AVAssetWriterInput?
    private var audioWriterInput: AVAssetWriterInput?
    private var isWriterActive: Bool = false
    private var hasStartedWriterSession: Bool = false
    private var currentOutputURL: URL?
    private var pendingWriterFPS: Int = 60
    private var pendingRecommendedVideoSettings: [String: Any]?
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

    // Mirrors recording state on sessionQueue so sessionQueue guards never block on writerQueue
    private var isRecordingOnSessionQueue: Bool = false

    // Audio metering & lightweight standby guard (strictly accessed on audioDataQueue)
    private var lastMeterUpdateTime: CFAbsoluteTime = 0
    private var isRecordingForMeterThrottle: Bool = false
    private var shouldForwardAudioToWriterOnAudioQueue: Bool = false
    private var cachedAudioSampleRateOnAudioQueue: Double = 48_000
    private var cachedAudioChannelsOnAudioQueue: Int = 1

    // MARK: - Published Live State (Low-frequency only!)
    @Published var isSessionRunning = false
    @Published var isStartingRecording = false
    @Published var isRecording = false
    @Published var recordingSeconds: Int = 0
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

    /// Called when recording finishes with a playable file: (fileURL, duration, wasInterrupted)
    var onRecordingFinished: ((URL, TimeInterval, Bool) -> Void)?
    var onRecordingError: ((String) -> Void)?
    var onLowDiskSpaceWarning: ((String) -> Void)?
    var onSessionInterrupted: (() -> Void)?
    /// Called strictly AFTER camera and microphone authorization flows have both completed (never concurrently with TCC)
    var onCameraAndMicPermissionsReady: (() -> Void)?
    /// Real-time audio CMSampleBuffer hook for offline Voice-Follow speech recognition (called on audioDataQueue)
    var onAudioSampleBufferForSpeech: ((CMSampleBuffer) -> Void)?
    /// Called when external audio route hot-plugs or unplugs so VoiceFollowEngine can adapt to the new audio stream format
    var onAudioRouteSwitched: (() -> Void)?

    private var currentSettings: CameraSettings?
    private var recordingStartTime: Date?
    private var recordTimer: Timer?
    private var autoISOTimer: DispatchSourceTimer?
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
    /// nil = Auto (USB > Bluetooth > Built-in); non-nil = user explicitly picked an audio input UID
    private var manualPreferredInputUIDOnSessionQueue: String?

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
            selector: #selector(handleCaptureDeviceHotPlug),
            name: AVCaptureDevice.wasConnectedNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCaptureDeviceHotPlug),
            name: AVCaptureDevice.wasDisconnectedNotification,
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
        recordTimer?.invalidate()
        autoISOTimer?.cancel()
    }

    // MARK: - Preview Layer & Official iOS 17+ RotationCoordinator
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
            if !self.isRecordingOnSessionQueue, let conn = self.videoDataOutput.connection(with: .video),
               conn.isVideoRotationAngleSupported(initialCaptureAngle) {
                conn.videoRotationAngle = initialCaptureAngle
            }
        }

        captureRotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { [weak self] _, change in
            guard let self, let angle = change.newValue else { return }
            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                self.currentCaptureRotationAngle = angle
                if !self.isRecordingOnSessionQueue, let conn = self.videoDataOutput.connection(with: .video),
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

    func startSessionDirectly(with settings: CameraSettings) {
        self.currentSettings = settings
        refreshDiagnostics()

        DispatchQueue.main.async {
            self.permissionError = nil
            self.startupStatusText = "正在直连 4K 相机硬件..."
        }

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.shouldPauseSessionAfterRecording = false
            let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            let includeAudio = (audioStatus == .authorized || audioStatus == .notDetermined)

            if !self.isConfigured {
                self.configureApplicationAudioSessionOnSessionQueue()
                self.configureCaptureSession(settings: settings, includeAudio: includeAudio)
            } else {
                self.configureApplicationAudioSessionOnSessionQueue()
                // Re-attach microphone input if user enabled audio permission after initial startup
                self.ensureAudioInputAttachedIfAuthorized()
            }
            self.applyPreferredAudioInputOnSessionQueue()

            if !self.session.isRunning {
                self.session.startRunning()
            }

            let running = self.session.isRunning
            self.refreshDiagnostics()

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
                    guard let self, self.session.isRunning, !self.isRecordingOnSessionQueue,
                          let latest = self.currentSettings else { return }
                    self.applyWhiteBalance(settings: latest)
                    self.applyExposure(settings: latest)
                }
            }
        }
    }

    func start(with settings: CameraSettings, forcePrompt: Bool = false) {
        self.currentSettings = settings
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
                // Defer stopping session & timers until AVAssetWriter finishes finalizing the clip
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

    // MARK: - Foreground / Background Lifecycle
    func handleEnterBackground() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard self.isConfigured else { return }

            if self.isRecordingOnSessionQueue {
                // Keep app alive briefly so AVAssetWriter can finalize file and trigger Photos save
                self.beginShortBackgroundTask()
                self.shouldPauseSessionAfterRecording = true
                self.finishWriterRecording(wasInterrupted: true)
            } else {
                self.shouldPauseSessionAfterRecording = false
                self.pauseSessionAndTimersOnSessionQueue()
            }
        }
    }

    func handleEnterForeground(with settings: CameraSettings) {
        self.currentSettings = settings
        refreshDiagnostics()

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

            // Re-attach audio input if user enabled Microphone in iOS Settings while in background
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
                if !self.isRecordingOnSessionQueue, let latest = self.currentSettings {
                    self.applyWhiteBalance(settings: latest)
                    self.applyExposure(settings: latest)
                }
            }

            self.refreshDiagnostics()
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
                          let latest = self.currentSettings else { return }
                    self.applyWhiteBalance(settings: latest)
                    self.applyExposure(settings: latest)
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
            self.audioMeter.activeSegments = 0
            self.audioMeter.isClipping = false
            self.audioMeter.isExternalMicNoSignal = false
        }
    }

    private func beginShortBackgroundTask() {
        DispatchQueue.main.async {
            guard self.backgroundTaskID == .invalid else { return }
            self.backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "PurePrompterFinishRecording") { [weak self] in
                guard let self else { return }
                self.endShortBackgroundTask()
            }
        }
    }

    private func endShortBackgroundTask() {
        DispatchQueue.main.async {
            guard self.backgroundTaskID != .invalid else { return }
            UIApplication.shared.endBackgroundTask(self.backgroundTaskID)
            self.backgroundTaskID = .invalid
        }
    }

    /// Checks on sessionQueue whether microphone permission, active audio connection, and external mic signal are ready before starting recording.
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

            let alertEnabled = self.currentSettings?.externalMicNoSignalAlert ?? true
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

    /// Updates external mic no-signal alert preference live from settings panel.
    func updateExternalMicAlertSetting(_ settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !settings.externalMicNoSignalAlert {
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
            if !hasDetectedExternalMicSignalSinceConnect {
                lastExternalMicSignalTime = nil
            } else {
                lastExternalMicSignalTime = Date()
            }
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

    @objc private func handleCaptureDeviceHotPlug(_ notification: Notification) {
        guard let device = notification.object as? AVCaptureDevice, device.hasMediaType(.audio) else { return }
        handleExternalAudioHotPlugOnSessionQueue()
    }

    /// Configures AVAudioSession with .allowBluetooth + .defaultToSpeaker so BOTH USB-C mics (DJI Mic)
    /// and Bluetooth HFP headsets (e.g. Huawei FreeClip 2) appear in availableInputs and switch reliably.
    private func configureApplicationAudioSessionOnSessionQueue() {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(
                .playAndRecord,
                mode: .videoRecording,
                options: [.allowBluetooth, .defaultToSpeaker]
            )
            // Allow Taptic Engine haptics while capture audio session is active in standby
            // (recording-time level haptics are strictly blocked by CameraLevelMotionManager)
            try audioSession.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try audioSession.setActive(true)
        } catch {
            logger.error("Failed configuring AVAudioSession: \(error.localizedDescription)")
        }
    }

    /// User-triggered manual mic selection from the top-right Audio Input Picker sheet.
    /// Pass nil to return to Auto priority (USB-C Mic > Bluetooth Headset > iPhone Built-in Mic).
    func selectAudioInput(uid: String?) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.manualPreferredInputUIDOnSessionQueue = uid
            DispatchQueue.main.async {
                self.audioMeter.preferredInputUID = uid
            }
            self.configureApplicationAudioSessionOnSessionQueue()
            self.applyPreferredAudioInputOnSessionQueue()

            if self.isConfigured && !self.isRecordingOnSessionQueue && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                self.rebindAudioInputOnSessionQueue()
            }

            self.refreshAudioRouteInfo()
            DispatchQueue.main.async {
                self.onAudioRouteSwitched?()
            }

            self.sessionQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return }
                self.refreshAudioRouteInfo()
                DispatchQueue.main.async {
                    self.onAudioRouteSwitched?()
                }
            }
        }
    }

    /// Refreshes available inputs list (called when opening the Mic Picker sheet).
    func refreshAvailableAudioInputs() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureApplicationAudioSessionOnSessionQueue()
            self.refreshAudioRouteInfo()
        }
    }

    /// Selects preferred input based on user manual choice or Auto priority (USB-C > Bluetooth > Built-in).
    private func applyPreferredAudioInputOnSessionQueue() {
        let audioSession = AVAudioSession.sharedInstance()
        let inputs = audioSession.availableInputs ?? []

        let targetPort: AVAudioSessionPortDescription?
        if let manualUID = manualPreferredInputUIDOnSessionQueue,
           let matchedManual = inputs.first(where: { $0.uid == manualUID }) {
            targetPort = matchedManual
        } else {
            // Auto priority: USB-C external mic (e.g. DJI Mic RX) > wired headset/line-in > Bluetooth HFP > built-in mic
            targetPort =
                inputs.first(where: { $0.portType == .usbAudio }) ??
                inputs.first(where: { $0.portType == .headsetMic || $0.portType == .lineIn }) ??
                inputs.first(where: { $0.portType == .bluetoothHFP }) ??
                inputs.first(where: { $0.portType == .builtInMic })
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

    /// Handles hot-plugging or unplugging an external USB-C mic (like DJI Mic RX) or Bluetooth headset.
    private func handleExternalAudioHotPlugOnSessionQueue() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.configureApplicationAudioSessionOnSessionQueue()
            // If a new USB-C mic was just plugged in while in manual Bluetooth/Built-in mode, keep manual lock
            // unless that manually locked device is no longer connected.
            self.applyPreferredAudioInputOnSessionQueue()

            let currentUID = AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid
            let now = Date()
            let shouldRebind = self.isConfigured
                && !self.isRecordingOnSessionQueue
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

            // USB-C & Bluetooth audio routes on iOS can take 200~350ms to finish settling; do one clean follow-up check
            self.sessionQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self else { return }
                self.applyPreferredAudioInputOnSessionQueue()
                let settledUID = AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid
                if settledUID != self.lastActiveAudioRouteUID,
                   self.isConfigured,
                   !self.isRecordingOnSessionQueue,
                   AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                    self.lastActiveAudioRouteUID = settledUID
                    self.rebindAudioInputOnSessionQueue()
                }
                self.refreshAudioRouteInfo()
                DispatchQueue.main.async {
                    self.onAudioRouteSwitched?()
                }
            }
        }
    }

    /// Must be called on sessionQueue while NOT recording. Re-binds audio input so AVCaptureAudioDataOutput
    /// switches cleanly to a hot-plugged USB-C mic (e.g. DJI Mic) or back to the iPhone built-in mic.
    private func rebindAudioInputOnSessionQueue() {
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

            self.shouldPauseSessionAfterRecording = false
            self.ensureAudioInputAttachedIfAuthorized()

            if !self.session.isRunning {
                self.session.startRunning()
            }

            let running = self.session.isRunning
            if running {
                self.resetExternalMicSilenceWindowOnSessionQueue(clearHistory: true)
                if !self.isRecordingOnSessionQueue, let latest = self.currentSettings {
                    self.applyWhiteBalance(settings: latest)
                    self.applyExposure(settings: latest)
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
                          let latest = self.currentSettings else { return }
                    self.applyWhiteBalance(settings: latest)
                    self.applyExposure(settings: latest)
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
        default:
            return .usbExternal
        }
    }

    func refreshAudioRouteInfo() {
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

        sessionQueue.async { [weak self] in
            guard let self else { return }
            let routeChanged = (self.isExternalMicOnSessionQueue != isExternal) ||
                (isExternal && self.externalMicNameOnSessionQueue != displayName)

            self.isExternalMicOnSessionQueue = isExternal
            self.externalMicNameOnSessionQueue = isExternal ? displayName : ""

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

    // MARK: - Session Configuration
    private func configureCaptureSession(settings: CameraSettings, includeAudio: Bool) {
        session.beginConfiguration()
        // Share our explicitly configured AVAudioSession (.playAndRecord + .allowBluetooth) so
        // AVCaptureSession never overrides USB-C / Bluetooth HFP preferredInput selection!
        session.usesApplicationAudioSession = true
        session.automaticallyConfiguresApplicationAudioSession = false
        session.automaticallyConfiguresCaptureDeviceForWideColor = false

        let targetLens = settings.selectedLens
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
        // Keep alwaysDiscardsLateVideoFrames = true so hardware CVPixelBufferPool NEVER stalls on writer startup
        videoDataOutput.alwaysDiscardsLateVideoFrames = true
        videoDataOutput.setSampleBufferDelegate(self, queue: writerQueue)
        if session.canAddOutput(videoDataOutput) {
            session.addOutput(videoDataOutput)
        }

        audioDataOutput.setSampleBufferDelegate(self, queue: audioDataQueue)
        if session.canAddOutput(audioDataOutput) {
            session.addOutput(audioDataOutput)
        }

        configureBestSDRFormatInsideConfiguration(device: device, targetPreset: settings.frameRate, zoomFactor: targetLens.targetZoomFactor)
        configureVideoDataConnection(
            isFrontCamera: device.position == .front,
            mirrorRecordedVideo: settings.mirrorRecordedVideo,
            frontStabilization: settings.frontVideoStabilization
        )

        session.commitConfiguration()
        isConfigured = true

        DispatchQueue.main.async { [weak self] in
            guard let self, let layer = self.previewLayer else { return }
            self.setupRotationCoordinatorOnMain(device: device, previewLayer: layer)
        }
    }

    /// Must be called on sessionQueue inside beginConfiguration()/commitConfiguration().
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

    /// Must be called on sessionQueue. Safely attaches audio input when user grants mic access after startup.
    private func ensureAudioInputAttachedIfAuthorized() {
        guard isConfigured else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        let hasAudioInput = audioInput.map { session.inputs.contains($0) } ?? false
        guard !hasAudioInput else { return }

        session.beginConfiguration()
        addAudioInputInsideConfigurationIfNeeded()
        session.commitConfiguration()
    }

    // MARK: - Switch Physical Lens Smoothly (Front / 0.5x / 1x / 2x / 4x)
    func switchLens(
        to lens: CameraLensOption,
        from previousLens: CameraLensOption,
        settings: CameraSettings,
        onFailure: ((CameraLensOption) -> Void)? = nil
    ) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self else { return }

            func rollbackToPreviousLens(restoreExposure: Bool) {
                if restoreExposure && self.session.isRunning {
                    self.applyExposure(settings: settings)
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
            self.stopAutoISOLoop()
            self.filteredErrorEV = 0.0
            self.isActivelyAdjustingISO = false

            let isSamePhysicalDevice = (self.videoDevice?.uniqueID == targetDevice.uniqueID)

            if isSamePhysicalDevice {
                self.applyZoomFactor(lens.targetZoomFactor, to: targetDevice)
                if self.session.isRunning {
                    self.applyExposure(settings: settings)
                }
                return
            }

            do {
                let newInput = try AVCaptureDeviceInput(device: targetDevice)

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
                    targetPreset: settings.frameRate,
                    zoomFactor: lens.targetZoomFactor
                )
                self.configureVideoDataConnection(
                    isFrontCamera: targetDevice.position == .front,
                    mirrorRecordedVideo: settings.mirrorRecordedVideo,
                    frontStabilization: settings.frontVideoStabilization
                )
                self.session.commitConfiguration()

                // Rebuild RotationCoordinator immediately on main thread so capture angle updates before next take
                DispatchQueue.main.async { [weak self] in
                    guard let self, let layer = self.previewLayer else { return }
                    self.setupRotationCoordinatorOnMain(device: targetDevice, previewLayer: layer)
                }

                self.sessionQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self, self.session.isRunning, !self.isRecordingOnSessionQueue,
                          let latest = self.currentSettings else { return }
                    self.applyWhiteBalance(settings: latest)
                    self.applyExposure(settings: latest)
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
        } catch {}
    }

    // MARK: - Apply Pro Camera Settings (Split for Zero-Stutter Live Preview!)
    func applySettings(_ settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice, self.isConfigured else { return }

            if !self.isRecordingOnSessionQueue {
                self.session.beginConfiguration()
                self.configureBestSDRFormatInsideConfiguration(
                    device: device,
                    targetPreset: settings.frameRate,
                    zoomFactor: settings.selectedLens.targetZoomFactor
                )
                self.configureVideoDataConnection(
                    isFrontCamera: device.position == .front,
                    mirrorRecordedVideo: settings.mirrorRecordedVideo,
                    frontStabilization: settings.frontVideoStabilization
                )
                self.session.commitConfiguration()
            }

            if self.session.isRunning {
                self.applyWhiteBalance(settings: settings)
                self.applyExposure(settings: settings)
            }
        }
    }

    func applyWhiteBalanceLive(_ settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.session.isRunning, !self.isRecordingOnSessionQueue else { return }
            // Skip circular re-apply right after lockCurrentWhiteBalance wrote rounded Kelvin/Tint back to settings
            if settings.wbMode == .lockedCurrent,
               let snap = self.hardwareLockedWBSnapshot,
               abs(snap.kelvin - settings.wbKelvin) < 0.01,
               abs(snap.tint - settings.wbTint) < 0.01 {
                return
            }
            self.hardwareLockedWBSnapshot = nil
            self.applyWhiteBalance(settings: settings)
        }
    }

    func applyExposureLive(_ settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.session.isRunning, !self.isRecordingOnSessionQueue else { return }
            self.applyExposure(settings: settings)
        }
    }

    /// Updates EV bias live without restarting autoISOTimer or clearing EMA state under 50Hz anti-flicker mode.
    func applyExposureBiasLive(_ settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.session.isRunning, !self.isRecordingOnSessionQueue else { return }
            if settings.antiFlicker50Hz {
                guard !settings.lockISO else { return }
                if self.autoISOTimer == nil {
                    self.startAutoISOLoop(shutterDenominator: settings.frameRate.antiFlickerShutterDenominator)
                }
                // Let the running Auto-ISO loop respond immediately to the new EV target without resetting filteredErrorEV
                self.isActivelyAdjustingISO = true
            } else {
                guard let device = self.videoDevice else { return }
                do {
                    try device.lockForConfiguration()
                    let clampedBias = min(max(settings.exposureBias, device.minExposureTargetBias), device.maxExposureTargetBias)
                    device.setExposureTargetBias(clampedBias, completionHandler: nil)
                    device.unlockForConfiguration()
                } catch {}
            }
        }
    }

    func applyMirrorSettingOnly(_ settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice, self.isConfigured, !self.isRecordingOnSessionQueue else { return }
            self.configureVideoDataConnection(
                isFrontCamera: device.position == .front,
                mirrorRecordedVideo: settings.mirrorRecordedVideo,
                frontStabilization: settings.frontVideoStabilization
            )
        }
    }

    private func configureBestSDRFormatInsideConfiguration(device: AVCaptureDevice, targetPreset: VideoFrameRate, zoomFactor: CGFloat = 1.0) {
        let desiredFPS = Double(targetPreset.actualFPS)
        let targetW = targetPreset.targetWidth
        let targetH = targetPreset.targetHeight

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

                // Enable native subject/face-driven AE & AF responsiveness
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

                let resTag = dims.width >= 3840 ? "4K" : "\(dims.height)P"
                DispatchQueue.main.async {
                    self.activeResolutionLabel = "\(resTag) \(Int(desiredFPS))P SDR"
                }
                return
            } catch {
                logger.error("Failed applying custom format: \(error.localizedDescription)")
            }
        }

        if targetPreset.is4K && session.canSetSessionPreset(.hd4K3840x2160) {
            session.sessionPreset = .hd4K3840x2160
            DispatchQueue.main.async { self.activeResolutionLabel = "4K SDR" }
        } else if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
            DispatchQueue.main.async { self.activeResolutionLabel = "1080P SDR" }
        } else {
            session.sessionPreset = .high
            DispatchQueue.main.async { self.activeResolutionLabel = "HD SDR" }
        }
    }

    private func configureVideoDataConnection(isFrontCamera: Bool, mirrorRecordedVideo: Bool, frontStabilization: Bool) {
        guard let videoConnection = videoDataOutput.connection(with: .video) else { return }

        if videoConnection.videoRotationAngle != currentCaptureRotationAngle,
           videoConnection.isVideoRotationAngleSupported(currentCaptureRotationAngle) {
            videoConnection.videoRotationAngle = currentCaptureRotationAngle
        }

        let desiredMirror = isFrontCamera ? mirrorRecordedVideo : false
        if videoConnection.isVideoMirroringSupported {
            if videoConnection.automaticallyAdjustsVideoMirroring {
                videoConnection.automaticallyAdjustsVideoMirroring = false
            }
            if videoConnection.isVideoMirrored != desiredMirror {
                videoConnection.isVideoMirrored = desiredMirror
            }
        }

        if videoConnection.isVideoStabilizationSupported {
            // Front camera defaults to .off (widest zero-crop FOV matching iOS Camera); rear keeps .standard EIS
            let desiredStab: AVCaptureVideoStabilizationMode = isFrontCamera ? (frontStabilization ? .standard : .off) : .standard
            if videoConnection.preferredVideoStabilizationMode != desiredStab {
                videoConnection.preferredVideoStabilizationMode = desiredStab
            }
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
                self.hardwareLockedWBSnapshot = (kelvin: roundedK, tint: roundedTint)
            } catch {}

            DispatchQueue.main.async {
                self.isSyncingLockedWhiteBalanceFromHardware = true
                settings.wbKelvin = roundedK
                settings.wbTint = roundedTint
                settings.wbMode = .lockedCurrent
                self.activeKelvinLabel = "\(Int(roundedK))K 锁"
                DispatchQueue.main.async {
                    self.isSyncingLockedWhiteBalanceFromHardware = false
                }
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

    /// Automatically freezes current white balance & exposure during recording when enabled so footage never shifts color or breathes.
    private func lockColorAndExposureForRecordingIfNeeded(settings: CameraSettings) {
        guard let device = videoDevice else { return }
        didAutoLockWBForRecording = false
        didAutoLockExposureForRecording = false

        guard settings.lockExposureAndWBDuringRecording else { return }

        // 1. Lock White Balance during recording if currently in Auto mode (prevents mid-take color shift!)
        if settings.wbMode == .auto && device.isWhiteBalanceModeSupported(.locked) {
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

        // 2. Lock Exposure / ISO during recording (prevents exposure breathing when raising product bottles!)
        if settings.antiFlicker50Hz {
            if !settings.lockISO {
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
        guard let settings = currentSettings else { return }
        if didAutoLockWBForRecording {
            didAutoLockWBForRecording = false
            applyWhiteBalance(settings: settings)
        }
        if didAutoLockExposureForRecording {
            didAutoLockExposureForRecording = false
            applyExposure(settings: settings)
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
    private func applyExposure(settings: CameraSettings) {
        guard let device = videoDevice else { return }
        filteredErrorEV = 0.0
        isActivelyAdjustingISO = false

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

    /// Cinema-damped EMA + hysteresis Auto-ISO loop to completely eliminate exposure breathing / pumping.
    private func startAutoISOLoop(shutterDenominator: Int32) {
        stopAutoISOLoop()
        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        // 120ms gentle cadence (~8.3 Hz) reduces CPU/power and avoids chasing 1-frame transient highlights
        timer.schedule(deadline: .now() + 0.12, repeating: 0.12)
        timer.setEventHandler { [weak self] in
            guard let self, let device = self.videoDevice, let settings = self.currentSettings else { return }
            guard self.session.isRunning, settings.antiFlicker50Hz, !settings.lockISO else { return }
            // Never pump ISO while hardware is still applying previous exposure change
            guard !device.isAdjustingExposure else { return }

            let rawErrorEV = device.exposureTargetOffset - settings.exposureBias
            // Exponential moving average suppresses momentary bottle reflections / hand gestures
            self.filteredErrorEV = self.filteredErrorEV * 0.65 + rawErrorEV * 0.35

            // Hysteresis band: require >0.18 EV drift to begin adjusting, settle cleanly once within 0.08 EV
            if !self.isActivelyAdjustingISO {
                if abs(self.filteredErrorEV) < 0.18 {
                    return
                }
                self.isActivelyAdjustingISO = true
            } else if abs(self.filteredErrorEV) < 0.08 {
                self.isActivelyAdjustingISO = false
                return
            }

            // Clamp per-step EV shift to max ±0.06 EV for invisible cinema-smooth transitions
            let stepEV = min(max(-self.filteredErrorEV * 0.18, -0.06), 0.06)
            let factor = pow(2.0, stepEV)
            let currentISO = max(device.iso, device.activeFormat.minISO)
            let nextISO = min(max(currentISO * factor, device.activeFormat.minISO), device.activeFormat.maxISO)

            guard abs(nextISO - currentISO) >= 2.0 else { return }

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

    // MARK: - Tap to Focus
    func focus(at devicePoint: CGPoint) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoDevice else { return }
            self.pendingFocusRestoreWorkItem?.cancel()
            self.pendingFocusRestoreWorkItem = nil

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
                if device.isExposurePointOfInterestSupported
                    && !self.isRecordingOnSessionQueue
                    && !(self.currentSettings?.antiFlicker50Hz ?? false) {
                    device.exposurePointOfInterest = devicePoint
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
                device.unlockForConfiguration()
            } catch {}

            if shouldScheduleContinuousRestore {
                let workItem = DispatchWorkItem { [weak self] in
                    guard let self, let currentDevice = self.videoDevice, currentDevice === device else { return }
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
    }

    // MARK: - Recording Control (Native 4K 60fps SDR HEVC AVAssetWriter Pipeline)
    func startRecording(settings: CameraSettings) {
        self.currentSettings = settings
        DispatchQueue.main.async {
            self.isStartingRecording = true
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard !self.isRecordingOnSessionQueue else {
                DispatchQueue.main.async {
                    self.isStartingRecording = false
                }
                return
            }

            guard self.isConfigured,
                  self.session.isRunning,
                  let videoConn = self.videoDataOutput.connection(with: .video),
                  videoConn.isEnabled,
                  videoConn.isActive else {
                DispatchQueue.main.async {
                    self.isStartingRecording = false
                    self.onRecordingError?("相机尚未就绪，请稍候或检查相机权限")
                }
                self.start(with: settings)
                return
            }

            // Check available storage before starting 4K 60fps capture
            let minHardLimitBytes: Int64 = 500 * 1024 * 1024
            let lowWarningThresholdBytes: Int64 = 1024 * 1024 * 1024
            if let freeBytes = self.availableDiskSpaceBytes() {
                let freeMB = max(0, freeBytes / (1024 * 1024))
                if freeBytes < minHardLimitBytes {
                    DispatchQueue.main.async {
                        self.isStartingRecording = false
                        self.onRecordingError?("手机剩余空间不足 500MB（约 \(freeMB)MB），无法录制 4K 视频，请先清理存储")
                    }
                    return
                } else if freeBytes < lowWarningThresholdBytes {
                    DispatchQueue.main.async {
                        self.onLowDiskSpaceWarning?("⚠️ 手机剩余空间不足 1GB（约 \(freeMB)MB），请尽快清理以防录影中断")
                    }
                }
            }

            // Lock White Balance & Exposure right before first frame is encoded!
            self.lockColorAndExposureForRecordingIfNeeded(settings: settings)

            self.configureVideoDataConnection(
                isFrontCamera: (self.videoDevice?.position == .front),
                mirrorRecordedVideo: settings.mirrorRecordedVideo,
                frontStabilization: settings.frontVideoStabilization
            )

            let fileName = "PurePrompter_\(Int(Date().timeIntervalSince1970)).mov"
            let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: outputURL)

            self.isRecordingOnSessionQueue = true
            let fps = settings.frameRate.actualFPS
            let audioConn = self.audioDataOutput.connection(with: .audio)
            let expectAudio = (audioConn != nil && audioConn!.isEnabled && audioConn!.isActive)
            // Capture Apple's pure HEVC hardware-validated settings on sessionQueue so 1080p60 never gets H.264 keys (-17691)
            let recVideoSettings = self.videoDataOutput.recommendedVideoSettings(forVideoCodecType: .hevc, assetWriterOutputFileType: .mov)
                ?? self.videoDataOutput.recommendedVideoSettingsForAssetWriter(writingTo: .mov)
            let recAudioSettings = expectAudio ? self.audioDataOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov) : nil
            self.audioDataQueue.async { [weak self] in
                guard let self else { return }
                self.isRecordingForMeterThrottle = true
                self.shouldForwardAudioToWriterOnAudioQueue = true
                let cachedSR = self.cachedAudioSampleRateOnAudioQueue
                let cachedCh = self.cachedAudioChannelsOnAudioQueue
                self.writerQueue.async { [weak self] in
                    guard let self else { return }
                    self.pendingRecommendedVideoSettings = recVideoSettings
                    self.pendingRecommendedAudioSettings = recAudioSettings
                    self.pendingAudioSampleRate = cachedSR
                    self.pendingAudioChannels = cachedCh
                    self.currentOutputURL = outputURL
                    self.pendingWriterFPS = fps
                    self.expectAudioTrackForSync = expectAudio
                    self.writerArmedAt = CFAbsoluteTimeGetCurrent()
                    self.pendingSyncAudioBuffers.removeAll(keepingCapacity: true)
                    self.sessionStartPTS = .invalid
                    self.lastVideoEndPTS = .invalid
                    self.lastAudioEndPTS = .invalid
                    self.assetWriter = nil
                    self.videoWriterInput = nil
                    self.audioWriterInput = nil
                    self.hasStartedWriterSession = false
                    self.isFinishingWriter = false
                    self.isWriterActive = true
                }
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

            guard let writer = self.assetWriter,
                  let outputURL = self.currentOutputURL,
                  self.hasStartedWriterSession else {
                // Stopped before first video frame arrived
                let urlToClean = self.currentOutputURL
                self.cleanupWriterStateOnWriterQueue()
                if let urlToClean { try? FileManager.default.removeItem(at: urlToClean) }
                self.finalizeRecordingLifecycle(outputURL: nil, isPlayable: false, wasInterrupted: wasInterrupted, errorDescription: "录制时间过短，未捕获到有效视频帧")
                return
            }

            // Only call endSession & markAsFinished when writer is actively .writing (prevents NSInternalInconsistencyException)
            if writer.status == .writing {
                if self.lastVideoEndPTS.isValid && self.lastAudioEndPTS.isValid {
                    let commonEnd = CMTimeMinimum(self.lastVideoEndPTS, self.lastAudioEndPTS)
                    if self.sessionStartPTS.isValid && CMTimeCompare(commonEnd, self.sessionStartPTS) > 0 {
                        writer.endSession(atSourceTime: commonEnd)
                    }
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
                let isPlayable = (status == .completed) && fileExists
                if !isPlayable {
                    try? FileManager.default.removeItem(at: outputURL)
                }
                self.writerQueue.async { [weak self] in
                    self?.cleanupWriterStateOnWriterQueue()
                }
                self.finalizeRecordingLifecycle(
                    outputURL: outputURL,
                    isPlayable: isPlayable,
                    wasInterrupted: wasInterrupted,
                    errorDescription: isPlayable ? nil : (errDesc ?? "视频封装失败")
                )
            }
        }
    }

    private func cleanupWriterStateOnWriterQueue() {
        assetWriter = nil
        videoWriterInput = nil
        audioWriterInput = nil
        pendingRecommendedVideoSettings = nil
        pendingRecommendedAudioSettings = nil
        currentOutputURL = nil
        hasStartedWriterSession = false
        isWriterActive = false
        isFinishingWriter = false
        pendingSyncAudioBuffers.removeAll(keepingCapacity: true)
        sessionStartPTS = .invalid
        lastVideoEndPTS = .invalid
        lastAudioEndPTS = .invalid
    }

    private func handleRecordingDidStartOnMain() {
        DispatchQueue.main.async {
            self.isStartingRecording = false
            self.isRecording = true
            self.recordingStartTime = Date()
            self.recordingSeconds = 0

            self.recordTimer?.invalidate()
            self.recordTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                guard let self, let start = self.recordingStartTime else { return }
                let secs = max(0, Int(Date().timeIntervalSince(start)))
                if self.recordingSeconds != secs {
                    self.recordingSeconds = secs
                }
            }
        }
    }

    private func finalizeRecordingLifecycle(outputURL: URL?, isPlayable: Bool, wasInterrupted: Bool, errorDescription: String?) {
        audioDataQueue.async { [weak self] in
            self?.isRecordingForMeterThrottle = false
            self?.shouldForwardAudioToWriterOnAudioQueue = false
        }

        DispatchQueue.main.async {
            let elapsed = self.recordingStartTime.map { Date().timeIntervalSince($0) } ?? TimeInterval(self.recordingSeconds)

            self.isStartingRecording = false
            self.isRecording = false
            self.recordTimer?.invalidate()
            self.recordTimer = nil
            self.recordingStartTime = nil

            if isPlayable, let url = outputURL {
                self.onRecordingFinished?(url, elapsed, wasInterrupted)
            } else if let errorDescription {
                self.onRecordingError?("录制出错：\(errorDescription)")
            }

            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                self.isRecordingOnSessionQueue = false
                if self.shouldPauseSessionAfterRecording {
                    self.shouldPauseSessionAfterRecording = false
                    self.didAutoLockWBForRecording = false
                    self.didAutoLockExposureForRecording = false
                    self.pauseSessionAndTimersOnSessionQueue()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                        self?.endShortBackgroundTask()
                    }
                } else {
                    self.restoreColorAndExposureAfterRecording()
                }
            }
        }
    }

    /// Estimates remaining recording minutes based on current preset's real video+audio bitrate
    /// and available disk space (minus 500MB safety floor). Call only at low frequency.
    func estimatedRemainingRecordingMinutes(for preset: VideoFrameRate) -> Int? {
        guard let freeBytes = availableDiskSpaceBytes() else { return nil }
        let safetyFloorBytes: Int64 = 500 * 1024 * 1024
        let usableBytes = max(0, freeBytes - safetyFloorBytes)
        let videoBitrateBps: Double
        switch preset {
        case .fps60: videoBitrateBps = 88_000_000
        case .fps50: videoBitrateBps = 73_333_333
        case .fps30: videoBitrateBps = 44_000_000
        case .fhd1080p60: videoBitrateBps = 35_000_000
        }
        let totalBytesPerSecond = (videoBitrateBps + 192_000.0) / 8.0
        guard totalBytesPerSecond > 0 else { return nil }
        let remainingSeconds = Double(usableBytes) / totalBytesPerSecond
        return max(0, Int(remainingSeconds / 60.0))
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

    /// Detects when an external mic receiver (e.g. DJI Mic RX) is plugged in but audio level is dead or flatlined
    /// (transmitter off, muted, left in charging case, or not worn by actor). Must run on sessionQueue.
    private func evaluateExternalMicSignalOnSessionQueue(avgDB: Float, peakDB: Float, segments: Int) {
        let alertEnabled = currentSettings?.externalMicNoSignalAlert ?? true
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

        // Clear voice/sound OR subtle real-mic fluctuation (distinguishes live TX room tone from RX-only digital zero / flatline)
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
            // Fast 2.5s alert right after plugging in DJI RX with TX off/unworn
            threshold = 2.5
        } else if isRecordingOnSessionQueue {
            // Mid-take alert if TX gets muted or battery dies
            threshold = 4.0
        } else {
            // Standby pause between takes: 5.0s grace before warning
            threshold = 5.0
        }

        if silentSeconds >= threshold && !isExternalMicNoSignalOnSessionQueue {
            isExternalMicNoSignalOnSessionQueue = true
            DispatchQueue.main.async {
                self.audioMeter.isExternalMicNoSignal = true
                if !self.audioMeter.isNoSignalAlertDismissed {
                    let generator = UINotificationFeedbackGenerator()
                    generator.notificationOccurred(.warning)
                }
            }
        }
    }

    // MARK: - Low-Overhead PCM Audio Metering (Called on audioDataQueue, throttled to 8~12Hz)
    private func processAudioMeteringOnAudioQueue(_ sampleBuffer: CMSampleBuffer) {
        let now = CFAbsoluteTimeGetCurrent()
        let minInterval: CFAbsoluteTime = isRecordingForMeterThrottle ? 0.125 : 0.085
        guard now - lastMeterUpdateTime >= minInterval else { return }
        lastMeterUpdateTime = now

        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }
        let asbd = asbdPtr.pointee

        var blockBuffer: CMBlockBuffer?
        var audioBufferList = AudioBufferList()
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: &audioBufferList,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: &blockBuffer
        )
        guard status == noErr, let dataPtr = audioBufferList.mBuffers.mData else { return }
        let byteSize = Int(audioBufferList.mBuffers.mDataByteSize)
        guard byteSize > 0 else { return }

        var sumSquares: Double = 0
        var peakAmp: Double = 0
        var sampleCount: Int = 0

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        if isFloat && asbd.mBitsPerChannel == 32 {
            let count = byteSize / MemoryLayout<Float>.size
            let samples = dataPtr.bindMemory(to: Float.self, capacity: count)
            sampleCount = count
            for i in 0..<count {
                let s = Double(samples[i])
                sumSquares += s * s
                let a = abs(s)
                if a > peakAmp { peakAmp = a }
            }
        } else if asbd.mBitsPerChannel == 16 {
            let count = byteSize / MemoryLayout<Int16>.size
            let samples = dataPtr.bindMemory(to: Int16.self, capacity: count)
            sampleCount = count
            let invMax = 1.0 / 32768.0
            for i in 0..<count {
                let s = Double(samples[i]) * invMax
                sumSquares += s * s
                let a = abs(s)
                if a > peakAmp { peakAmp = a }
            }
        }

        guard sampleCount > 0 else { return }
        let rms = sqrt(sumSquares / Double(sampleCount))
        let avgDB: Float = rms > 1e-8 ? Float(20.0 * log10(rms)) : -160.0
        let peakDB: Float = peakAmp > 1e-8 ? Float(20.0 * log10(peakAmp)) : -160.0

        let normAvg = min(max((avgDB + 55.0) / 55.0, 0.0), 1.0)
        let segments = Int((normAvg * 10.0).rounded())
        let clipping = peakDB > -2.0

        sessionQueue.async { [weak self] in
            self?.evaluateExternalMicSignalOnSessionQueue(avgDB: avgDB, peakDB: peakDB, segments: segments)
        }

        DispatchQueue.main.async {
            if self.audioMeter.activeSegments != segments {
                self.audioMeter.activeSegments = segments
            }
            if self.audioMeter.isClipping != clipping {
                self.audioMeter.isClipping = clipping
            }
        }
    }

    /// Initializes AVAssetWriter using Apple's pure HEVC recommended settings, overriding high bitrate
    /// (88 Mbps @ 4K60 / 35 Mbps @ 1080p60), IPPP (no B-frames), and 1s GOP. Automatically falls back
    /// to unmodified Apple HEVC recommended settings if hardware ever rejects custom overrides.
    private func setupAssetWriterOnWriterQueue(firstVideoSampleBuffer: CMSampleBuffer, startPTS: CMTime) -> Bool {
        guard let outputURL = currentOutputURL,
              let formatDesc = CMSampleBufferGetFormatDescription(firstVideoSampleBuffer) else {
            return false
        }
        let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
        let width = Int(dims.width)
        let height = Int(dims.height)
        guard width > 0 && height > 0 else { return false }

        if tryStartWriterOnWriterQueue(outputURL: outputURL, width: width, height: height, startPTS: startPTS, useCustomBitrateOverrides: true) {
            return true
        }

        // Automatic safe fallback to Apple's unmodified HEVC recommended settings so a shoot is never blocked
        logger.warning("Custom HEVC writer settings failed; retrying with unmodified Apple HEVC recommended settings")
        try? FileManager.default.removeItem(at: outputURL)
        if tryStartWriterOnWriterQueue(outputURL: outputURL, width: width, height: height, startPTS: startPTS, useCustomBitrateOverrides: false) {
            DispatchQueue.main.async {
                self.onLowDiskSpaceWarning?("⚠️ 已自动切回原生 HEVC 保底参数继续录制")
            }
            return true
        }
        return false
    }

    private func tryStartWriterOnWriterQueue(
        outputURL: URL,
        width: Int,
        height: Int,
        startPTS: CMTime,
        useCustomBitrateOverrides: Bool
    ) -> Bool {
        do {
            let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
            // Write fragmented headers every 10s so unexpected termination preserves recorded footage
            writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)

            var videoSettings: [String: Any] = pendingRecommendedVideoSettings ?? [:]
            videoSettings[AVVideoCodecKey] = AVVideoCodecType.hevc
            videoSettings[AVVideoWidthKey] = width
            videoSettings[AVVideoHeightKey] = height

            var compression = (videoSettings[AVVideoCompressionPropertiesKey] as? [String: Any]) ?? [:]
            // Strictly strip H.264-only keys that trigger VideoToolbox -17691 SessionMalfunction on HEVC
            compression.removeValue(forKey: AVVideoH264EntropyModeKey)
            compression.removeValue(forKey: AVVideoProfileLevelKey)

            if useCustomBitrateOverrides {
                let is4K = max(width, height) >= 3840
                let bitrate: Int
                if !is4K && max(width, height) >= 1920 && pendingWriterFPS >= 50 {
                    bitrate = 35_000_000
                } else {
                    let throughputRatio = (Double(width) * Double(height) * Double(pendingWriterFPS)) / (3840.0 * 2160.0 * 60.0)
                    bitrate = max(16_000_000, Int((88_000_000.0 * throughputRatio).rounded()))
                }
                compression[AVVideoAverageBitRateKey] = bitrate
                compression[AVVideoExpectedSourceFrameRateKey] = pendingWriterFPS
                compression[AVVideoMaxKeyFrameIntervalKey] = max(1, pendingWriterFPS)
                compression[AVVideoAllowFrameReorderingKey] = false
            }
            if !compression.isEmpty {
                videoSettings[AVVideoCompressionPropertiesKey] = compression
            }

            let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vInput.expectsMediaDataInRealTime = true
            guard writer.canAdd(vInput) else {
                logger.error("AVAssetWriter cannot add HEVC video input")
                return false
            }
            writer.add(vInput)

            var createdAudioInput: AVAssetWriterInput?
            if expectAudioTrackForSync {
                let audioSettings: [String: Any]
                if var recAudio = pendingRecommendedAudioSettings {
                    let sr = (recAudio[AVSampleRateKey] as? Double) ?? pendingAudioSampleRate
                    if sr > 24_000 {
                        recAudio[AVEncoderBitRateKey] = 192_000
                    }
                    audioSettings = recAudio
                } else {
                    let safeSampleRate = pendingAudioSampleRate > 8000 ? pendingAudioSampleRate : 48_000
                    let safeChannels = min(max(pendingAudioChannels, 1), 2)
                    let safeAudioBitrate: Int = safeSampleRate <= 16_000 ? 64_000 : (safeSampleRate <= 24_000 ? 96_000 : 192_000)
                    audioSettings = [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: safeSampleRate,
                        AVNumberOfChannelsKey: safeChannels,
                        AVEncoderBitRateKey: safeAudioBitrate
                    ]
                }
                let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                aInput.expectsMediaDataInRealTime = true
                if writer.canAdd(aInput) {
                    writer.add(aInput)
                    createdAudioInput = aInput
                }
            }

            guard writer.startWriting() else {
                logger.error("AVAssetWriter failed to start writing (custom=\(useCustomBitrateOverrides)): \(writer.error?.localizedDescription ?? "unknown")")
                return false
            }

            writer.startSession(atSourceTime: startPTS)

            self.assetWriter = writer
            self.videoWriterInput = vInput
            self.audioWriterInput = createdAudioInput
            self.sessionStartPTS = startPTS
            self.hasStartedWriterSession = true
            return true
        } catch {
            logger.error("Failed creating AVAssetWriter (custom=\(useCustomBitrateOverrides)): \(error.localizedDescription)")
            return false
        }
    }

    /// Zero-video-buffer-retain A/V sync startup: starts AVAssetWriter immediately on the first arriving
    /// video frame once audio is present (max 80ms fallback wait) using max(videoPTS, firstAudioPTS).
    private func startSynchronizedWriterOnFirstVideoFrame(_ videoSampleBuffer: CMSampleBuffer) {
        guard isWriterActive && !hasStartedWriterSession && !isFinishingWriter else { return }

        let waitedEnough = (CFAbsoluteTimeGetCurrent() - writerArmedAt) >= 0.08
        if expectAudioTrackForSync && pendingSyncAudioBuffers.isEmpty && !waitedEnough {
            // Do NOT retain videoSampleBuffer (avoids CVPixelBufferPool starvation!); wait for next 16ms frame
            return
        }

        let videoPTS = CMSampleBufferGetPresentationTimeStamp(videoSampleBuffer)
        let startPTS: CMTime
        if let firstAudio = pendingSyncAudioBuffers.first {
            let firstAudioPTS = CMSampleBufferGetPresentationTimeStamp(firstAudio)
            startPTS = CMTimeMaximum(videoPTS, firstAudioPTS)
        } else {
            startPTS = videoPTS
        }

        guard setupAssetWriterOnWriterQueue(firstVideoSampleBuffer: videoSampleBuffer, startPTS: startPTS) else {
            isWriterActive = false
            let urlToClean = currentOutputURL
            cleanupWriterStateOnWriterQueue()
            if let urlToClean { try? FileManager.default.removeItem(at: urlToClean) }
            finalizeRecordingLifecycle(outputURL: nil, isPlayable: false, wasInterrupted: false, errorDescription: "无法初始化高清视频写入器")
            return
        }

        handleRecordingDidStartOnMain()

        // Append current video frame if at or after startPTS
        if CMTimeCompare(videoPTS, startPTS) >= 0,
           let vInput = videoWriterInput, vInput.isReadyForMoreMediaData {
            if vInput.append(videoSampleBuffer) {
                let dur = CMSampleBufferGetDuration(videoSampleBuffer)
                lastVideoEndPTS = dur.isValid && dur.seconds > 0 ? CMTimeAdd(videoPTS, dur) : videoPTS
            }
        }

        // Flush tiny buffered PCM audio packets at or after startPTS
        let bufferedAudios = pendingSyncAudioBuffers
        pendingSyncAudioBuffers.removeAll(keepingCapacity: true)
        for aBuf in bufferedAudios {
            let pts = CMSampleBufferGetPresentationTimeStamp(aBuf)
            guard CMTimeCompare(pts, startPTS) >= 0 else { continue }
            if let aInput = audioWriterInput, aInput.isReadyForMoreMediaData {
                if aInput.append(aBuf) {
                    let dur = CMSampleBufferGetDuration(aBuf)
                    lastAudioEndPTS = dur.isValid && dur.seconds > 0 ? CMTimeAdd(pts, dur) : pts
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
            // Runs on writerQueue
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
                    finishWriterRecording(wasInterrupted: false)
                }
            }
        } else if output === audioDataOutput {
            // Runs on audioDataQueue
            // 1. Update real-time PCM audio meter & DJI Mic silence detector (throttled 8~12Hz)
            processAudioMeteringOnAudioQueue(sampleBuffer)

            // 2. Feed audio directly to offline Voice-Follow speech recognizer (zero AVAudioEngine conflict!)
            onAudioSampleBufferForSpeech?(sampleBuffer)

            // 3. Cache source audio format on audioDataQueue (zero writerQueue dispatch in standby!)
            if let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                if asbd.mSampleRate > 8000 { cachedAudioSampleRateOnAudioQueue = asbd.mSampleRate }
                if asbd.mChannelsPerFrame >= 1 { cachedAudioChannelsOnAudioQueue = min(Int(asbd.mChannelsPerFrame), 2) }
            }

            // 4. Only forward audio to writerQueue when recording is armed/active
            guard shouldForwardAudioToWriterOnAudioQueue else { return }
            writerQueue.async { [weak self] in
                guard let self, self.isWriterActive && !self.isFinishingWriter else { return }

                if !self.hasStartedWriterSession {
                    self.pendingSyncAudioBuffers.append(sampleBuffer)
                    if self.pendingSyncAudioBuffers.count > 4 {
                        self.pendingSyncAudioBuffers.removeFirst(self.pendingSyncAudioBuffers.count - 4)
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
                        self.finishWriterRecording(wasInterrupted: false)
                    }
                }
            }
        }
    }
}
