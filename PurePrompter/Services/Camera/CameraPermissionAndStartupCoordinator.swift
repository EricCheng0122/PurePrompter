import Foundation
import AVFoundation

/// Minimal TCC camera/microphone permission boundary for deterministic unit testing (PP-001, PP-007).
protocol CameraPermissionProviding: AnyObject {
    func authorizationStatus(for mediaType: AVMediaType) -> AVAuthorizationStatus
    func requestAccess(for mediaType: AVMediaType, completion: @escaping @Sendable (Bool) -> Void)
}

final class SystemCameraPermissionProvider: CameraPermissionProviding {
    func authorizationStatus(for mediaType: AVMediaType) -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: mediaType)
    }

    func requestAccess(for mediaType: AVMediaType, completion: @escaping @Sendable (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: mediaType) { granted in
            completion(granted)
        }
    }
}

/// Deterministic startup state machine (PP-001):
/// `idle -> requestingVideo -> requestingAudio -> startingSession -> running / denied / failed`
enum CameraStartupState: Equatable {
    case idle
    case requestingVideo
    case requestingAudio
    case startingSession
    case running(hasAudio: Bool)
    case denied
    case failed(String)
}

/// Pure, thread-safe coordinator enforcing strict serial TCC authorization (`camera -> microphone`)
/// with zero-tap first-launch auto-prompt, idempotent in-flight deduplication, and automatic recovery
/// when returning from System Settings (Iron Rule #2, PP-001).
/// Never touches `SFSpeechRecognizer` or `PHPhotoLibrary`.
final class CameraPermissionAndStartupCoordinator {
    private let permissionProvider: CameraPermissionProviding
    private let lock = NSLock()
    private var _state: CameraStartupState = .idle

    var state: CameraStartupState {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    var onStateChanged: ((CameraStartupState) -> Void)?
    var onDiagnosticsChanged: (() -> Void)?
    /// Invoked once video authorization is granted (and audio authorization has finished or been skipped).
    /// Caller starts the capture session and invokes `completion(started, errorMessage)`.
    var onStartSessionRequested: ((_ hasAudioPermission: Bool, _ completion: @escaping (Bool, String?) -> Void) -> Void)?

    init(permissionProvider: CameraPermissionProviding = SystemCameraPermissionProvider()) {
        self.permissionProvider = permissionProvider
    }

    /// Starts the serial permission & session startup flow.
    /// Calling `start` while a permission request or session startup is already in flight is a no-op (idempotent).
    func start(autoPrompt: Bool = true) {
        lock.lock()
        switch _state {
        case .requestingVideo, .requestingAudio, .startingSession:
            lock.unlock()
            return
        case .idle, .running, .denied, .failed:
            break
        }
        lock.unlock()

        onDiagnosticsChanged?()

        let videoStatus = permissionProvider.authorizationStatus(for: .video)
        switch videoStatus {
        case .authorized:
            continueAfterVideoAuthorized()

        case .denied, .restricted:
            transition(to: .denied)

        case .notDetermined:
            guard autoPrompt else {
                transition(to: .idle)
                return
            }
            transition(to: .requestingVideo)
            permissionProvider.requestAccess(for: .video) { [weak self] videoGranted in
                guard let self else { return }
                self.onDiagnosticsChanged?()
                guard videoGranted else {
                    self.transition(to: .denied)
                    return
                }
                self.continueAfterVideoAuthorized()
            }

        @unknown default:
            transition(to: .denied)
        }
    }

    /// Re-checks system authorization when returning from background or System Settings
    /// and automatically recovers into session startup if the user granted camera permission.
    func refreshAfterReturningFromSettings() {
        lock.lock()
        let isBusy: Bool
        switch _state {
        case .requestingVideo, .requestingAudio, .startingSession:
            isBusy = true
        default:
            isBusy = false
        }
        lock.unlock()
        guard !isBusy else { return }

        start(autoPrompt: true)
    }

    /// Marks session as stopped (e.g. entering background or explicit `stop()`), preserving `.denied` if denied.
    func markSessionStopped() {
        lock.lock()
        let shouldReset: Bool
        switch _state {
        case .running, .failed:
            shouldReset = true
        default:
            shouldReset = false
        }
        if shouldReset {
            _state = .idle
        }
        lock.unlock()
        if shouldReset {
            onStateChanged?(.idle)
        }
    }

    private func continueAfterVideoAuthorized() {
        let audioStatus = permissionProvider.authorizationStatus(for: .audio)
        switch audioStatus {
        case .authorized:
            beginStartingSession(hasAudio: true)

        case .notDetermined:
            transition(to: .requestingAudio)
            permissionProvider.requestAccess(for: .audio) { [weak self] audioGranted in
                guard let self else { return }
                self.onDiagnosticsChanged?()
                // Even if microphone is denied, still start silent camera session (PP-001)
                self.beginStartingSession(hasAudio: audioGranted)
            }

        case .denied, .restricted:
            // Microphone denied -> still start camera in silent mode with existing no-audio warning
            beginStartingSession(hasAudio: false)

        @unknown default:
            beginStartingSession(hasAudio: false)
        }
    }

    private func beginStartingSession(hasAudio: Bool) {
        transition(to: .startingSession)
        guard let starter = onStartSessionRequested else {
            transition(to: .running(hasAudio: hasAudio))
            return
        }
        starter(hasAudio) { [weak self] started, errorMessage in
            guard let self else { return }
            if started {
                self.transition(to: .running(hasAudio: hasAudio))
            } else {
                self.transition(to: .failed(errorMessage ?? "相机启动失败，请检查系统权限"))
            }
        }
    }

    private func transition(to newState: CameraStartupState) {
        lock.lock()
        let changed = (_state != newState)
        _state = newState
        lock.unlock()
        if changed {
            onStateChanged?(newState)
        }
    }
}
