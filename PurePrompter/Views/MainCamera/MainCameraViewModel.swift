import SwiftUI
import Photos
import UIKit

struct PendingFailedSave: Equatable {
    let url: URL
    let duration: TimeInterval
    let errorMessage: String
    let recordingID: UInt64?

    init(url: URL, duration: TimeInterval, errorMessage: String, recordingID: UInt64? = nil) {
        self.url = url
        self.duration = duration
        self.errorMessage = errorMessage
        self.recordingID = recordingID
    }
}

/// ViewModel orchestrating transient UI workflows for `MainCameraView`:
/// - Recording start/stop state machine & pre-record audio readiness guard
/// - Lens switch concurrency guard (prevents stale rollback overwrites on rapid taps)
/// - Cancellable startup task, Photos save/retry/delete flow, and toast queue
///
/// Strictly preserves Iron Rule #2 (serial Camera -> Mic -> Photos permissions)
/// and Iron Rule #8 (zero haptic motor bursts during recording).
@MainActor
final class MainCameraViewModel: ObservableObject {
    /// Lightweight dependency context enabling deterministic unit tests of record tap & error flows without hardware.
    /// All closures are invoked strictly on `@MainActor`.
    struct RecordActionContext: @unchecked Sendable {
        let isStartingRecording: () -> Bool
        let setStartingRecording: (Bool) -> Void
        let isRecording: () -> Bool
        let isSessionRunning: () -> Bool
        let startSession: () -> Void
        let stopRecording: () -> Void
        let checkAudioReady: (@escaping @Sendable (AudioReadinessStatus) -> Void) -> Void
        let dismissExternalMicNoSignalAlert: () -> Void
        let startRecording: () -> Void
        let triggerWarningHaptic: () -> Void
    }

    @Published var toastMessage: String?
    @Published var toastIsError: Bool = false
    @Published var pendingFailedSave: PendingFailedSave?
    @Published var isRetryingSave: Bool = false
    @Published var isRecoveringClipID: UUID? = nil
    @Published var presentingClip: RecordedClipInfo? = nil

    @Published var showPhotosDeniedAlert: Bool = false
    @Published var showLimitedPhotosDeleteAlert: Bool = false
    @Published var showNoAudioWarningAlert: Bool = false
    @Published var showExternalMicNoSignalAlert: Bool = false
    @Published var externalMicNoSignalName: String = "外接麦克风"

    private let clock: Clock
    private var toastGeneration: Int = 0
    private var toastTask: Task<Void, Never>?
    private var startupCameraTask: Task<Void, Never>?
    private var sequentialPhotosAuthTask: Task<Void, Never>?
    private var lastRecordTapTime: Date = .distantPast
    private var hasTriggeredSequentialPhotosAuth: Bool = false
    private var lensSwitchGeneration: Int = 0
    /// Strictly FIFO serial save queue so rapid consecutive takes commit to Photos in stop order.
    private var activeSaveTailTask: Task<Void, Never>?
    private var localSaveSequenceID: UInt64 = 0
    private var latestConfirmedRecordingID: UInt64 = 0
    /// Most recently confirmed clip tracked by the ViewModel (mirrors `PhotoLibraryManager.lastClip` ordering invariant).
    @Published private(set) var latestConfirmedClip: RecordedClipInfo? = nil

    private enum Constants {
        static let startupDelayNanoseconds: UInt64 = 300_000_000
        static let sequentialPhotosDelayNanoseconds: UInt64 = 350_000_000
        static let recordDebounceSeconds: TimeInterval = 0.35
        static let toastDurationNanoseconds: UInt64 = 2_600_000_000
    }

    init(clock: Clock = SystemClock()) {
        self.clock = clock
    }

    deinit {
        toastTask?.cancel()
        startupCameraTask?.cancel()
        sequentialPhotosAuthTask?.cancel()
    }

    // MARK: - Startup & Lifecycle
    func scheduleCameraStartup(cameraManager: CameraManager, settings: CameraSettings) {
        startupCameraTask?.cancel()
        startupCameraTask = Task { [weak self, weak cameraManager, weak settings] in
            try? await Task.sleep(nanoseconds: Constants.startupDelayNanoseconds)
            guard !Task.isCancelled, self != nil, let cameraManager, let settings else { return }
            cameraManager.start(with: settings, forcePrompt: true)
        }
    }

    func cancelPendingTasks() {
        startupCameraTask?.cancel()
        startupCameraTask = nil
        sequentialPhotosAuthTask?.cancel()
        sequentialPhotosAuthTask = nil
        toastTask?.cancel()
        toastTask = nil
    }

    func bindCallbacks(
        cameraManager: CameraManager,
        photoManager: PhotoLibraryManager,
        scriptStore: ScriptStore,
        prompterRuntime: PrompterRuntimeState,
        voiceFollowEngine: VoiceFollowEngine
    ) {
        cameraManager.onCameraAndMicPermissionsReady = { [weak self, weak photoManager] in
            Task { @MainActor [weak self, weak photoManager] in
                guard let self, !self.hasTriggeredSequentialPhotosAuth else { return }
                self.hasTriggeredSequentialPhotosAuth = true
                self.sequentialPhotosAuthTask?.cancel()
                self.sequentialPhotosAuthTask = Task { [weak self, weak photoManager] in
                    try? await Task.sleep(nanoseconds: Constants.sequentialPhotosDelayNanoseconds)
                    guard !Task.isCancelled, let self, let photoManager else { return }
                    let status = await photoManager.requestPermissionSequentiallyIfNotDetermined()
                    guard !Task.isCancelled else { return }
                    if status == .denied || status == .restricted {
                        self.showPhotosDeniedAlert = true
                    }
                }
            }
        }

        photoManager.onSaveMetricsRecorded = { [weak cameraManager] recordingID, durationSeconds, errorCategory in
            cameraManager?.diagnosticsService.recordPhotoSaveResult(
                recordingID: recordingID,
                durationSeconds: durationSeconds,
                errorCategory: errorCategory
            )
        }

        voiceFollowEngine.loadScript(scriptStore.activeScript)

        cameraManager.setSpeechAudioHandler { [weak voiceFollowEngine] sampleBuffer in
            voiceFollowEngine?.appendAudioSampleBuffer(sampleBuffer)
        }

        cameraManager.onAudioRouteSwitched = { [weak voiceFollowEngine] in
            voiceFollowEngine?.handleAudioRouteChanged()
        }

        cameraManager.onSessionInterrupted = { [weak prompterRuntime] in
            DispatchQueue.main.async {
                prompterRuntime?.pauseAll()
            }
        }

        cameraManager.onRecordingFinished = { [weak self, weak cameraManager, weak photoManager] recordingID, fileURL, duration, wasInterrupted in
            Task { @MainActor [weak self, weak cameraManager, weak photoManager] in
                guard let photoManager else {
                    cameraManager?.notifyBackgroundSaveCompleted()
                    return
                }
                self?.saveRecordedClipToPhotos(
                    cameraManager: cameraManager,
                    photoManager: photoManager,
                    recordingID: recordingID,
                    fileURL: fileURL,
                    duration: duration,
                    wasInterrupted: wasInterrupted
                )
            }
        }

        cameraManager.onRecordingError = { [weak self, weak cameraManager, weak prompterRuntime] msg in
            Task { @MainActor [weak self, weak cameraManager, weak prompterRuntime] in
                guard let self, let prompterRuntime else { return }
                self.handleRecordingError(
                    msg,
                    setStartingRecording: { cameraManager?.isStartingRecording = $0 },
                    prompterRuntime: prompterRuntime
                )
            }
        }

        cameraManager.onLowDiskSpaceWarning = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.showToast(msg, isError: true)
            }
        }

        scriptStore.onStorageError = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.showToast(msg, isError: true)
            }
        }

        if let existingScriptErr = scriptStore.storageErrorMessage {
            showToast(existingScriptErr, isError: true)
        }
    }

    func unbindCallbacks(
        cameraManager: CameraManager,
        scriptStore: ScriptStore,
        photoManager: PhotoLibraryManager? = nil
    ) {
        cancelPendingTasks()
        cameraManager.onCameraAndMicPermissionsReady = nil
        cameraManager.setSpeechAudioHandler(nil)
        cameraManager.onAudioRouteSwitched = nil
        cameraManager.onSessionInterrupted = nil
        cameraManager.onRecordingFinished = nil
        cameraManager.onRecordingError = nil
        cameraManager.onLowDiskSpaceWarning = nil
        scriptStore.onStorageError = nil
        photoManager?.onSaveMetricsRecorded = nil
    }

    // MARK: - Lens Switching (Generation-Guarded Against Rapid Tap Rollback Races)
    func switchToLens(
        _ lens: CameraLensOption,
        settings: CameraSettings,
        cameraManager: CameraManager,
        prompterRuntime: PrompterRuntimeState,
        isRecordEngaged: Bool
    ) {
        switchToLens(
            lens,
            settings: settings,
            prompterRuntime: prompterRuntime,
            isRecordEngaged: isRecordEngaged
        ) { toLens, fromLens, onFailure in
            cameraManager.switchLens(to: toLens, from: fromLens, settings: settings, onFailure: onFailure)
        }
    }

    func switchToLens(
        _ lens: CameraLensOption,
        settings: CameraSettings,
        prompterRuntime: PrompterRuntimeState,
        isRecordEngaged: Bool,
        performSwitch: (_ to: CameraLensOption, _ from: CameraLensOption, _ onFailure: @escaping @Sendable (CameraLensOption) -> Void) -> Void
    ) {
        guard settings.selectedLens != lens else { return }
        let previousLens = settings.selectedLens
        lensSwitchGeneration += 1
        let activeGeneration = lensSwitchGeneration

        if !isRecordEngaged {
            triggerStandbyHaptic(.light, isRecordEngaged: false)
        }
        withAnimation(.easeInOut(duration: 0.18)) {
            settings.selectedLens = lens
            if !lens.isFront {
                prompterRuntime.isAutoScrolling = false
            }
        }
        performSwitch(lens, previousLens) { [weak self, weak settings] rollbackLens in
            Task { @MainActor [weak self, weak settings] in
                guard let self, let settings else { return }
                guard self.lensSwitchGeneration == activeGeneration else { return }
                withAnimation(.easeInOut(duration: 0.18)) {
                    settings.selectedLens = rollbackLens
                }
                self.showToast("镜头切换失败，已保持原镜头", isError: true)
            }
        }
    }

    // MARK: - Recording & Prompter Flow
    func toggleUnifiedPrompterPause(
        prompterRuntime: PrompterRuntimeState,
        voiceFollowEngine: VoiceFollowEngine
    ) {
        if voiceFollowEngine.state.isEnabled {
            let nextPaused = !voiceFollowEngine.state.isPaused
            voiceFollowEngine.setPaused(nextPaused)
            prompterRuntime.isPausedByUser = nextPaused
            prompterRuntime.isAutoScrolling = false
        } else {
            if prompterRuntime.isAutoScrolling {
                prompterRuntime.pauseAll()
            } else {
                prompterRuntime.resumeAutoScroll()
            }
        }
    }

    func handleRecordingError(
        _ message: String,
        setStartingRecording: (Bool) -> Void,
        prompterRuntime: PrompterRuntimeState
    ) {
        setStartingRecording(false)
        prompterRuntime.isAutoScrolling = false
        showToast(message, isError: true)
    }

    func handleRecordButtonTap(
        cameraManager: CameraManager,
        settings: CameraSettings,
        prompterRuntime: PrompterRuntimeState,
        voiceFollowEngine: VoiceFollowEngine
    ) {
        let context = makeRecordActionContext(cameraManager: cameraManager, settings: settings)
        handleRecordButtonTap(
            context: context,
            settings: settings,
            prompterRuntime: prompterRuntime,
            voiceFollowEngine: voiceFollowEngine
        )
    }

    func handleRecordButtonTap(
        context: RecordActionContext,
        settings: CameraSettings,
        prompterRuntime: PrompterRuntimeState,
        voiceFollowEngine: VoiceFollowEngine
    ) {
        guard !context.isStartingRecording() else { return }

        let now = clock.now()
        guard now.timeIntervalSince(lastRecordTapTime) >= Constants.recordDebounceSeconds else { return }
        lastRecordTapTime = now

        if context.isRecording() {
            // Iron Rule #8: strictly NO haptic motor burst while recording is stopping/finalizing audio!
            prompterRuntime.isAutoScrolling = false
            prompterRuntime.isPausedByUser = false
            voiceFollowEngine.setPaused(false)
            context.stopRecording()
            return
        }

        guard context.isSessionRunning() else {
            showToast("相机正在启动中，请稍候...", isError: true)
            context.startSession()
            return
        }

        context.setStartingRecording(true)

        context.checkAudioReady { [weak self, weak settings, weak prompterRuntime, weak voiceFollowEngine] status in
            Task { @MainActor [weak self, weak settings, weak prompterRuntime, weak voiceFollowEngine] in
                guard let self, let settings, let prompterRuntime, let voiceFollowEngine else { return }
                guard !context.isRecording() && context.isSessionRunning() else {
                    context.setStartingRecording(false)
                    return
                }
                switch status {
                case .ready:
                    context.dismissExternalMicNoSignalAlert()
                    self.beginRecordingTake(
                        context: context,
                        settings: settings,
                        prompterRuntime: prompterRuntime,
                        voiceFollowEngine: voiceFollowEngine
                    )
                case .noAudioInput:
                    context.setStartingRecording(false)
                    prompterRuntime.isAutoScrolling = false
                    self.showNoAudioWarningAlert = true
                case .externalMicNoSignal(let micName):
                    context.setStartingRecording(false)
                    prompterRuntime.isAutoScrolling = false
                    self.externalMicNoSignalName = micName
                    // Standby warning haptic (not recording yet)
                    context.triggerWarningHaptic()
                    self.showExternalMicNoSignalAlert = true
                }
            }
        }
    }

    func beginRecordingTake(
        cameraManager: CameraManager,
        settings: CameraSettings,
        prompterRuntime: PrompterRuntimeState,
        voiceFollowEngine: VoiceFollowEngine
    ) {
        let context = makeRecordActionContext(cameraManager: cameraManager, settings: settings)
        beginRecordingTake(
            context: context,
            settings: settings,
            prompterRuntime: prompterRuntime,
            voiceFollowEngine: voiceFollowEngine
        )
    }

    func beginRecordingTake(
        context: RecordActionContext,
        settings: CameraSettings,
        prompterRuntime: PrompterRuntimeState,
        voiceFollowEngine: VoiceFollowEngine
    ) {
        guard !context.isRecording() && context.isSessionRunning() else {
            context.setStartingRecording(false)
            return
        }
        context.setStartingRecording(true)
        // Strictly NO countdown — instant take start!
        if settings.selectedLens.isFront {
            // Respect user's jump-cut habit: only reset to top if explicitly enabled (default false)
            if settings.autoResetOnNewTake {
                prompterRuntime.triggerResetToTop()
                voiceFollowEngine.resetToTop()
            }
            if settings.staticPrompterOnRecord {
                // Short-script static mode: keep teleprompter completely still during recording
                prompterRuntime.pauseAll()
                voiceFollowEngine.setPaused(true)
            } else {
                prompterRuntime.isPausedByUser = false
                if voiceFollowEngine.state.isEnabled {
                    voiceFollowEngine.setPaused(false)
                    prompterRuntime.isAutoScrolling = false
                } else {
                    prompterRuntime.resumeAutoScroll()
                }
            }
        }
        context.startRecording()
    }

    private func makeRecordActionContext(
        cameraManager: CameraManager,
        settings: CameraSettings
    ) -> RecordActionContext {
        RecordActionContext(
            isStartingRecording: { [weak cameraManager] in cameraManager?.isStartingRecording ?? false },
            setStartingRecording: { [weak cameraManager] value in cameraManager?.isStartingRecording = value },
            isRecording: { [weak cameraManager] in cameraManager?.isRecording ?? false },
            isSessionRunning: { [weak cameraManager] in cameraManager?.isSessionRunning ?? false },
            startSession: { [weak cameraManager, weak settings] in
                guard let cameraManager, let settings else { return }
                cameraManager.start(with: settings, forcePrompt: true)
            },
            stopRecording: { [weak cameraManager] in cameraManager?.stopRecording() },
            checkAudioReady: { [weak cameraManager] completion in
                cameraManager?.checkAudioReadyForRecording(completion: completion)
            },
            dismissExternalMicNoSignalAlert: { [weak cameraManager] in
                cameraManager?.audioMeter.isNoSignalAlertDismissed = false
            },
            startRecording: { [weak cameraManager, weak settings] in
                guard let cameraManager, let settings else { return }
                cameraManager.startRecording(settings: settings)
            },
            triggerWarningHaptic: {
                let generator = UINotificationFeedbackGenerator()
                generator.notificationOccurred(.warning)
            }
        )
    }

    // MARK: - Photos Save / Retry / Delete (FIFO Serial + RecordingID Guard)
    @discardableResult
    func saveRecordedClipToPhotos(
        cameraManager: CameraManager?,
        photoManager: any PhotoSaving,
        recordingID: UInt64? = nil,
        fileURL: URL,
        duration: TimeInterval,
        wasInterrupted: Bool
    ) -> Task<Void, Never> {
        let resolutionLabel = cameraManager?.activeResolutionLabel ?? "4K SDR"
        return saveRecordedClipToPhotos(
            photoSaver: photoManager,
            recordingID: recordingID,
            fileURL: fileURL,
            duration: duration,
            wasInterrupted: wasInterrupted,
            resolutionLabel: resolutionLabel,
            onBackgroundSaveCompleted: { [weak cameraManager] in
                cameraManager?.notifyBackgroundSaveCompleted()
            }
        )
    }

    @discardableResult
    func saveRecordedClipToPhotos(
        photoSaver: any PhotoSaving,
        recordingID: UInt64? = nil,
        fileURL: URL,
        duration: TimeInterval,
        wasInterrupted: Bool,
        resolutionLabel: String = "4K SDR",
        onBackgroundSaveCompleted: (@Sendable () -> Void)? = nil
    ) -> Task<Void, Never> {
        let resolvedRecordingID: UInt64
        if let recordingID {
            resolvedRecordingID = recordingID
            if recordingID > localSaveSequenceID {
                localSaveSequenceID = recordingID
            }
        } else {
            localSaveSequenceID += 1
            resolvedRecordingID = localSaveSequenceID
        }

        let previousTask = activeSaveTailTask
        let jobTask = Task { [weak self, weak photoSaver] in
            // FIFO serialization: wait for earlier stop-order save to finish before committing this take.
            if let previousTask {
                await previousTask.value
            }
            defer {
                onBackgroundSaveCompleted?()
            }
            guard let photoSaver else { return }
            do {
                let savedClip = try await photoSaver.saveVideoToPhotos(
                    fileURL: fileURL,
                    duration: duration,
                    recordingID: resolvedRecordingID
                )
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isRetryingSave = false
                    if self.pendingFailedSave?.url == fileURL {
                        self.pendingFailedSave = nil
                    }
                    if resolvedRecordingID >= self.latestConfirmedRecordingID {
                        self.latestConfirmedRecordingID = resolvedRecordingID
                        self.latestConfirmedClip = savedClip
                    }
                    let prefix = wasInterrupted ? "✓ 因中断已自动保存至相册" : "✓ 已自动存进系统相册"
                    self.showToast("\(prefix)（\(resolutionLabel)）", isError: false)
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isRetryingSave = false
                    self.pendingFailedSave = PendingFailedSave(
                        url: fileURL,
                        duration: duration,
                        errorMessage: error.localizedDescription,
                        recordingID: resolvedRecordingID
                    )
                    self.showToast(error.localizedDescription, isError: true)
                }
            }
        }
        activeSaveTailTask = jobTask
        return jobTask
    }

    @discardableResult
    func retryFailedSave(cameraManager: CameraManager, photoManager: any PhotoSaving) -> Task<Void, Never>? {
        retryFailedSave(
            photoSaver: photoManager,
            resolutionLabel: cameraManager.activeResolutionLabel,
            onBackgroundSaveCompleted: { [weak cameraManager] in
                cameraManager?.notifyBackgroundSaveCompleted()
            }
        )
    }

    @discardableResult
    func retryFailedSave(
        photoSaver: any PhotoSaving,
        resolutionLabel: String = "4K SDR",
        onBackgroundSaveCompleted: (@Sendable () -> Void)? = nil
    ) -> Task<Void, Never>? {
        guard !isRetryingSave, let failed = pendingFailedSave else { return nil }
        isRetryingSave = true
        return saveRecordedClipToPhotos(
            photoSaver: photoSaver,
            recordingID: failed.recordingID,
            fileURL: failed.url,
            duration: failed.duration,
            wasInterrupted: false,
            resolutionLabel: resolutionLabel,
            onBackgroundSaveCompleted: onBackgroundSaveCompleted
        )
    }

    func recoverPendingClip(
        _ clip: PendingRecoveryClip,
        cameraManager: CameraManager,
        photoManager: PhotoLibraryManager
    ) {
        guard isRecoveringClipID != clip.id else { return }
        isRecoveringClipID = clip.id
        cameraManager.recoverPendingClip(clip, photoLibrary: photoManager) { [weak self] success in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isRecoveringClipID = nil
                if success {
                    self.showToast("✓ 断片已抢救导入系统相册", isError: false)
                } else {
                    self.showToast("导入失败，请检查相册完全访问权限后重试", isError: true)
                }
            }
        }
    }

    /// Returns `true` ONLY when the video was genuinely deleted from Photos.
    /// Respects user habit: deleting a bad take NEVER auto-resets teleprompter to top.
    func performDeleteLastClip(photoManager: PhotoLibraryManager) async -> Bool {
        let result = await photoManager.deleteLastClip()
        return handleDeleteClipResult(result, deletedClipID: latestConfirmedClip?.id)
    }

    /// Deletes a specific confirmed clip (e.g. the exact clip currently open in `LastClipPlayerView`).
    func performDeleteClip(_ clip: RecordedClipInfo, photoManager: PhotoLibraryManager) async -> Bool {
        let result = await photoManager.deleteClip(clip)
        return handleDeleteClipResult(result, deletedClipID: clip.id)
    }

    private func handleDeleteClipResult(_ result: DeleteClipResult, deletedClipID: String?) -> Bool {
        switch result {
        case .deleted:
            if let deletedClipID, latestConfirmedClip?.id == deletedClipID {
                latestConfirmedClip = nil
            }
            showToast("🗑 已从相册删除废片，随时重拍", isError: false)
            return true
        case .cancelledOrFailed:
            showToast("已取消删除", isError: false)
            return false
        case .limitedAccessBlocked:
            showLimitedPhotosDeleteAlert = true
            return false
        }
    }

    // MARK: - Toast & Utilities
    func showToast(_ text: String, isError: Bool) {
        toastGeneration += 1
        let gen = toastGeneration
        toastTask?.cancel()
        withAnimation {
            toastMessage = text
            toastIsError = isError
        }
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Constants.toastDurationNanoseconds)
            guard !Task.isCancelled, let self, self.toastGeneration == gen else { return }
            withAnimation {
                self.toastMessage = nil
            }
        }
    }

    func triggerStandbyHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle, isRecordEngaged: Bool) {
        guard !isRecordEngaged else { return }
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.impactOccurred()
    }

    func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }
}
