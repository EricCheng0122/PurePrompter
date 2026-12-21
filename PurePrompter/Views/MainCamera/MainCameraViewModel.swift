import SwiftUI
import Photos
import UIKit

struct PendingFailedSave: Equatable {
    let url: URL
    let duration: TimeInterval
    let errorMessage: String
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

    private var toastGeneration: Int = 0
    private var toastTask: Task<Void, Never>?
    private var startupCameraTask: Task<Void, Never>?
    private var sequentialPhotosAuthTask: Task<Void, Never>?
    private var lastRecordTapTime: Date = .distantPast
    private var hasTriggeredSequentialPhotosAuth: Bool = false
    private var lensSwitchGeneration: Int = 0

    private enum Constants {
        static let startupDelayNanoseconds: UInt64 = 300_000_000
        static let sequentialPhotosDelayNanoseconds: UInt64 = 350_000_000
        static let recordDebounceSeconds: TimeInterval = 0.35
        static let toastDurationNanoseconds: UInt64 = 2_600_000_000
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
            cameraManager.start(with: settings, forcePrompt: false)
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

        cameraManager.onRecordingFinished = { [weak self, weak cameraManager, weak photoManager] fileURL, duration, wasInterrupted in
            Task { @MainActor [weak self, weak cameraManager, weak photoManager] in
                guard let photoManager else {
                    cameraManager?.notifyBackgroundSaveCompleted()
                    return
                }
                self?.saveRecordedClipToPhotos(
                    cameraManager: cameraManager,
                    photoManager: photoManager,
                    fileURL: fileURL,
                    duration: duration,
                    wasInterrupted: wasInterrupted
                )
            }
        }

        cameraManager.onRecordingError = { [weak self, weak cameraManager, weak prompterRuntime] msg in
            Task { @MainActor [weak self, weak cameraManager, weak prompterRuntime] in
                cameraManager?.isStartingRecording = false
                prompterRuntime?.isAutoScrolling = false
                self?.showToast(msg, isError: true)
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

    func unbindCallbacks(cameraManager: CameraManager, scriptStore: ScriptStore) {
        cancelPendingTasks()
        cameraManager.onCameraAndMicPermissionsReady = nil
        cameraManager.setSpeechAudioHandler(nil)
        cameraManager.onAudioRouteSwitched = nil
        cameraManager.onSessionInterrupted = nil
        cameraManager.onRecordingFinished = nil
        cameraManager.onRecordingError = nil
        cameraManager.onLowDiskSpaceWarning = nil
        scriptStore.onStorageError = nil
    }

    // MARK: - Lens Switching (Generation-Guarded Against Rapid Tap Rollback Races)
    func switchToLens(
        _ lens: CameraLensOption,
        settings: CameraSettings,
        cameraManager: CameraManager,
        prompterRuntime: PrompterRuntimeState,
        isRecordEngaged: Bool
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
        cameraManager.switchLens(to: lens, from: previousLens, settings: settings) { [weak self, weak settings] rollbackLens in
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

    func handleRecordButtonTap(
        cameraManager: CameraManager,
        settings: CameraSettings,
        prompterRuntime: PrompterRuntimeState,
        voiceFollowEngine: VoiceFollowEngine
    ) {
        guard !cameraManager.isStartingRecording else { return }

        let now = Date()
        guard now.timeIntervalSince(lastRecordTapTime) >= Constants.recordDebounceSeconds else { return }
        lastRecordTapTime = now

        if cameraManager.isRecording {
            // Iron Rule #8: strictly NO haptic motor burst while recording is stopping/finalizing audio!
            prompterRuntime.isAutoScrolling = false
            prompterRuntime.isPausedByUser = false
            voiceFollowEngine.setPaused(false)
            cameraManager.stopRecording()
            return
        }

        guard cameraManager.isSessionRunning else {
            showToast("相机正在启动中，请稍候...", isError: true)
            cameraManager.start(with: settings)
            return
        }

        cameraManager.isStartingRecording = true

        cameraManager.checkAudioReadyForRecording { [weak self, weak cameraManager, weak settings, weak prompterRuntime, weak voiceFollowEngine] status in
            Task { @MainActor [weak self, weak cameraManager, weak settings, weak prompterRuntime, weak voiceFollowEngine] in
                guard let self, let cameraManager, let settings, let prompterRuntime, let voiceFollowEngine else { return }
                guard !cameraManager.isRecording && cameraManager.isSessionRunning else {
                    cameraManager.isStartingRecording = false
                    return
                }
                switch status {
                case .ready:
                    cameraManager.audioMeter.isNoSignalAlertDismissed = false
                    self.beginRecordingTake(
                        cameraManager: cameraManager,
                        settings: settings,
                        prompterRuntime: prompterRuntime,
                        voiceFollowEngine: voiceFollowEngine
                    )
                case .noAudioInput:
                    cameraManager.isStartingRecording = false
                    prompterRuntime.isAutoScrolling = false
                    self.showNoAudioWarningAlert = true
                case .externalMicNoSignal(let micName):
                    cameraManager.isStartingRecording = false
                    prompterRuntime.isAutoScrolling = false
                    self.externalMicNoSignalName = micName
                    // Standby warning haptic (not recording yet)
                    let generator = UINotificationFeedbackGenerator()
                    generator.notificationOccurred(.warning)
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
        guard !cameraManager.isRecording && cameraManager.isSessionRunning else {
            cameraManager.isStartingRecording = false
            return
        }
        cameraManager.isStartingRecording = true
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
        cameraManager.startRecording(settings: settings)
    }

    // MARK: - Photos Save / Retry / Delete
    func saveRecordedClipToPhotos(
        cameraManager: CameraManager?,
        photoManager: PhotoLibraryManager,
        fileURL: URL,
        duration: TimeInterval,
        wasInterrupted: Bool
    ) {
        let resolutionLabel = cameraManager?.activeResolutionLabel ?? "4K SDR"
        Task { [weak self, weak cameraManager, weak photoManager] in
            defer {
                cameraManager?.notifyBackgroundSaveCompleted()
            }
            guard let photoManager else { return }
            do {
                _ = try await photoManager.saveVideoToPhotos(fileURL: fileURL, duration: duration)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isRetryingSave = false
                    if self.pendingFailedSave?.url == fileURL {
                        self.pendingFailedSave = nil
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
                        errorMessage: error.localizedDescription
                    )
                    self.showToast(error.localizedDescription, isError: true)
                }
            }
        }
    }

    func retryFailedSave(cameraManager: CameraManager, photoManager: PhotoLibraryManager) {
        guard !isRetryingSave, let failed = pendingFailedSave else { return }
        isRetryingSave = true
        saveRecordedClipToPhotos(
            cameraManager: cameraManager,
            photoManager: photoManager,
            fileURL: failed.url,
            duration: failed.duration,
            wasInterrupted: false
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
        switch result {
        case .deleted:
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
