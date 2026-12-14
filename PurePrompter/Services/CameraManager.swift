import Foundation
import AVFoundation
import UIKit
import os

/// Isolated observable audio meter state so high-frequency bar updates ONLY re-render the tiny top-right badge
/// and NEVER trigger full-screen SwiftUI redraws of the 4K preview or teleprompter during recording.
final class AudioMeterModel: ObservableObject {
    @Published var activeSegments: Int = 0 // 0 ... 10
    @Published var isClipping: Bool = false
    @Published var micName: String = "iPhone 麦克风"
    @Published var isExternalMic: Bool = false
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
    private let movieOutput = AVCaptureMovieFileOutput()
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var previewRotationObservation: NSKeyValueObservation?
    private var captureRotationObservation: NSKeyValueObservation?
    private var currentCaptureRotationAngle: CGFloat = 0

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

    private var currentSettings: CameraSettings?
    private var recordingStartTime: Date?
    private var recordTimer: Timer?
    private var meteringTimer: DispatchSourceTimer?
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
        recordTimer?.invalidate()
        meteringTimer?.cancel()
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
                self.configureCaptureSession(settings: settings, includeAudio: includeAudio)
            } else {
                // Re-attach microphone input if user enabled audio permission after initial startup
                self.ensureAudioInputAttachedIfAuthorized()
            }

            if !self.session.isRunning {
                self.session.startRunning()
            }

            let running = self.session.isRunning
            if running {
                self.startMeteringTimerOnSessionQueue(isRecording: self.movieOutput.isRecording)
            }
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
                    guard let self, self.session.isRunning, !self.movieOutput.isRecording,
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

            if self.movieOutput.isRecording {
                // Defer stopping session & timers until didFinishRecordingTo finishes finalizing the clip
                self.shouldPauseSessionAfterRecording = true
                self.movieOutput.stopRecording()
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

            if self.movieOutput.isRecording {
                // Keep app alive briefly so didFinishRecordingTo can finalize file and trigger Photos save
                self.beginShortBackgroundTask()
                self.shouldPauseSessionAfterRecording = true
                self.movieOutput.stopRecording()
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
            self.ensureAudioInputAttachedIfAuthorized()

            let wasRunning = self.session.isRunning
            if !wasRunning {
                self.session.startRunning()
            }

            let running = self.session.isRunning
            if running {
                self.resetExternalMicSilenceWindowOnSessionQueue(clearHistory: true)
                if !self.movieOutput.isRecording, let latest = self.currentSettings {
                    self.applyWhiteBalance(settings: latest)
                    self.applyExposure(settings: latest)
                }
                self.startMeteringTimerOnSessionQueue(isRecording: self.movieOutput.isRecording)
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
                    guard let self, self.session.isRunning, !self.movieOutput.isRecording,
                          let latest = self.currentSettings else { return }
                    self.applyWhiteBalance(settings: latest)
                    self.applyExposure(settings: latest)
                }
            }
        }
    }

    private func pauseSessionAndTimersOnSessionQueue() {
        stopAutoISOLoop()
        stopMeteringTimerOnSessionQueue()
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
            let audioConn = self.movieOutput.connection(with: .audio)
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
                if !self.movieOutput.isRecording, let latest = self.currentSettings {
                    self.applyWhiteBalance(settings: latest)
                    self.applyExposure(settings: latest)
                }
                self.startMeteringTimerOnSessionQueue(isRecording: self.movieOutput.isRecording)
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
                    guard let self, self.session.isRunning, !self.movieOutput.isRecording,
                          let latest = self.currentSettings else { return }
                    self.applyWhiteBalance(settings: latest)
                    self.applyExposure(settings: latest)
                }
            }
        }
    }

    func refreshAudioRouteInfo() {
        let route = AVAudioSession.sharedInstance().currentRoute
        let input = route.inputs.first
        let isExternal = input.map { $0.portType != .builtInMic } ?? false
        let displayName = (isExternal ? input?.portName : nil) ?? "iPhone 麦克风"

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

        if session.canAddOutput(movieOutput) {
            session.addOutput(movieOutput)
            // Write fragmented movie headers every 10s so unexpected termination/power loss preserves recorded segments
            movieOutput.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
            // Keep a 500MB free disk space floor so recording stops gracefully before storage runs out
            movieOutput.minFreeDiskSpaceLimit = 500 * 1024 * 1024
        }

        configureBest4KSDRFormatInsideConfiguration(device: device, targetFPS: settings.frameRate, zoomFactor: targetLens.targetZoomFactor)
        configureMovieConnection(isFrontCamera: device.position == .front, mirrorRecordedVideo: settings.mirrorRecordedVideo)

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

            guard self.isConfigured, !self.movieOutput.isRecording else {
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

                // Rebuild RotationCoordinator immediately on main thread so capture angle updates before next take
                DispatchQueue.main.async { [weak self] in
                    guard let self, let layer = self.previewLayer else { return }
                    self.setupRotationCoordinatorOnMain(device: targetDevice, previewLayer: layer)
                }

                self.sessionQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self, self.session.isRunning, !self.movieOutput.isRecording,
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

    func applyWhiteBalanceLive(_ settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.session.isRunning, !self.movieOutput.isRecording else { return }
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
            guard let self, self.isConfigured, self.session.isRunning, !self.movieOutput.isRecording else { return }
            self.applyExposure(settings: settings)
        }
    }

    /// Updates EV bias live without restarting autoISOTimer or clearing EMA state under 50Hz anti-flicker mode.
    func applyExposureBiasLive(_ settings: CameraSettings) {
        self.currentSettings = settings
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, self.session.isRunning, !self.movieOutput.isRecording else { return }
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
                    && !self.movieOutput.isRecording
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

    // MARK: - Recording Control
    func startRecording(settings: CameraSettings) {
        self.currentSettings = settings
        DispatchQueue.main.async {
            self.isStartingRecording = true
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard !self.movieOutput.isRecording else {
                DispatchQueue.main.async {
                    self.isStartingRecording = false
                }
                return
            }

            guard self.isConfigured,
                  self.session.isRunning,
                  let videoConn = self.movieOutput.connection(with: .video),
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

    // MARK: - Low-Overhead Isolated Audio Metering (Scheduled on sessionQueue for thread safety!)
    private func startMeteringTimerOnSessionQueue(isRecording: Bool) {
        meteringTimer?.cancel()
        let intervalMs = isRecording ? 125 : 85 // 8 Hz during 4K60 recording, ~12 Hz in standby
        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        timer.schedule(deadline: .now() + .milliseconds(intervalMs), repeating: .milliseconds(intervalMs))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard let connection = self.movieOutput.connection(with: .audio),
                  connection.isActive,
                  let channel = connection.audioChannels.first else {
                DispatchQueue.main.async {
                    if self.audioMeter.activeSegments != 0 {
                        self.audioMeter.activeSegments = 0
                    }
                    if self.audioMeter.isClipping != false {
                        self.audioMeter.isClipping = false
                    }
                }
                return
            }

            let avgDB = channel.averagePowerLevel
            let peakDB = channel.peakHoldLevel

            let normAvg = min(max((avgDB + 55.0) / 55.0, 0.0), 1.0)
            let segments = Int((normAvg * 10.0).rounded())
            let clipping = peakDB > -2.0

            // Evaluate external mic (e.g. DJI Mic receiver-only) silence / no-fluctuation state on sessionQueue
            self.evaluateExternalMicSignalOnSessionQueue(avgDB: avgDB, peakDB: peakDB, segments: segments)

            DispatchQueue.main.async {
                if self.audioMeter.activeSegments != segments {
                    self.audioMeter.activeSegments = segments
                }
                if self.audioMeter.isClipping != clipping {
                    self.audioMeter.isClipping = clipping
                }
            }
        }
        meteringTimer = timer
        timer.resume()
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
        } else if movieOutput.isRecording {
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

    private func stopMeteringTimerOnSessionQueue() {
        meteringTimer?.cancel()
        meteringTimer = nil
    }
}

// MARK: - AVCaptureFileOutputRecordingDelegate
extension CameraManager: AVCaptureFileOutputRecordingDelegate {
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        sessionQueue.async { [weak self] in
            // Drop meter polling frequency to 8Hz while recording 4K 60fps
            self?.startMeteringTimerOnSessionQueue(isRecording: true)
        }
        DispatchQueue.main.async {
            self.isStartingRecording = false
            self.isRecording = true
            self.recordingStartTime = Date()
            self.recordingSeconds = 0

            self.recordTimer?.invalidate()
            // Update only when integer second changes (reduces main-thread diffs by 90%)
            self.recordTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                guard let self, let start = self.recordingStartTime else { return }
                let secs = max(0, Int(Date().timeIntervalSince(start)))
                if self.recordingSeconds != secs {
                    self.recordingSeconds = secs
                }
            }
        }
    }

    func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        let finishedSuccessfully = (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? false
        let isPlayableResult = (error == nil) || finishedSuccessfully
        let wasInterrupted = (error != nil) && finishedSuccessfully

        if !isPlayableResult {
            // Remove incomplete/corrupted temp file when recording truly failed
            try? FileManager.default.removeItem(at: outputFileURL)
        }

        DispatchQueue.main.async {
            // Compute elapsed duration on main thread before resetting recordingStartTime
            let elapsed = self.recordingStartTime.map { Date().timeIntervalSince($0) } ?? TimeInterval(self.recordingSeconds)

            self.isStartingRecording = false
            self.isRecording = false
            self.recordTimer?.invalidate()
            self.recordTimer = nil
            self.recordingStartTime = nil

            // Trigger save / error callback first before pausing session when entering background
            if isPlayableResult {
                self.onRecordingFinished?(outputFileURL, elapsed, wasInterrupted)
            } else if let error {
                self.onRecordingError?("录制出错：\(error.localizedDescription)")
            }

            self.sessionQueue.async { [weak self] in
                guard let self else { return }
                if self.shouldPauseSessionAfterRecording {
                    self.shouldPauseSessionAfterRecording = false
                    self.didAutoLockWBForRecording = false
                    self.didAutoLockExposureForRecording = false
                    self.pauseSessionAndTimersOnSessionQueue()
                    // Give the triggered Photos save task a brief window before ending background task
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                        self?.endShortBackgroundTask()
                    }
                } else {
                    self.restoreColorAndExposureAfterRecording()
                    if self.session.isRunning {
                        self.startMeteringTimerOnSessionQueue(isRecording: false)
                    }
                }
            }
        }
    }
}
