import Foundation
import Combine

/// Dedicated Combine coordinator that observes `CameraSettings` and pushes live hardware updates to `CameraManager`.
/// Decouples all hardware side-effects from transient UI views (`CameraSettingsSheet`) and coalesces rapid slider drags
/// so switching White Balance from `.auto` to `.manualKelvin` never double-fires on the capture queue.
final class CameraHardwareSyncCoordinator: ObservableObject {
    private var cancellables = Set<AnyCancellable>()
    private var isBound = false

    func bind(settings: CameraSettings, cameraManager: CameraManager) {
        guard !isBound else { return }
        isBound = true
        cancellables.removeAll()

        // 1. White Balance (wbMode + wbKelvin + wbTint) coalesced to prevent double-apply on auto->manual transition
        Publishers.Merge3(
            settings.$wbMode.dropFirst().map { _ in () },
            settings.$wbKelvin.dropFirst().map { _ in () },
            settings.$wbTint.dropFirst().map { _ in () }
        )
        .debounce(for: .milliseconds(25), scheduler: RunLoop.main)
        .sink { [weak settings, weak cameraManager] in
            guard let settings, let cameraManager else { return }
            guard !cameraManager.isSyncingLockedWhiteBalanceFromHardware else { return }
            cameraManager.applyWhiteBalanceLive(settings)
        }
        .store(in: &cancellables)

        // 2. Exposure mode / 50Hz Anti-Flicker / Lock ISO
        Publishers.Merge(
            settings.$antiFlicker50Hz.dropFirst().map { _ in () },
            settings.$lockISO.dropFirst().map { _ in () }
        )
        .debounce(for: .milliseconds(20), scheduler: RunLoop.main)
        .sink { [weak settings, weak cameraManager] in
            guard let settings, let cameraManager else { return }
            cameraManager.applyExposureLive(settings)
        }
        .store(in: &cancellables)

        // 3. Live Exposure Bias (EV)
        settings.$exposureBias
            .dropFirst()
            .removeDuplicates()
            .throttle(for: .milliseconds(20), scheduler: RunLoop.main, latest: true)
            .sink { [weak settings, weak cameraManager] _ in
                guard let settings, let cameraManager else { return }
                cameraManager.applyExposureBiasLive(settings)
            }
            .store(in: &cancellables)

        // 4. Mirror & Front Video Stabilization (connection-level only, no session format rebuild)
        Publishers.Merge(
            settings.$mirrorRecordedVideo.dropFirst().map { _ in () },
            settings.$frontVideoStabilization.dropFirst().map { _ in () }
        )
        .debounce(for: .milliseconds(20), scheduler: RunLoop.main)
        .sink { [weak settings, weak cameraManager] in
            guard let settings, let cameraManager else { return }
            cameraManager.applyMirrorSettingOnly(settings)
        }
        .store(in: &cancellables)

        // 5. External Mic No-Signal Alert Toggle
        settings.$externalMicNoSignalAlert
            .dropFirst()
            .removeDuplicates()
            .sink { [weak settings, weak cameraManager] _ in
                guard let settings, let cameraManager else { return }
                cameraManager.updateExternalMicAlertSetting(settings)
            }
            .store(in: &cancellables)

        // 6. Lightweight zero-jank policy updates (no session rebuild)
        settings.$bitratePreset
            .dropFirst()
            .removeDuplicates()
            .sink { [weak settings, weak cameraManager] _ in
                guard let settings, let cameraManager else { return }
                cameraManager.applyBitratePreset(settings)
            }
            .store(in: &cancellables)

        settings.$lockPortraitOrientation
            .dropFirst()
            .removeDuplicates()
            .sink { [weak settings, weak cameraManager] _ in
                guard let settings, let cameraManager else { return }
                cameraManager.applyOrientationLock(settings)
            }
            .store(in: &cancellables)

        settings.$allowBluetoothHFPAuto
            .dropFirst()
            .removeDuplicates()
            .sink { [weak settings, weak cameraManager] _ in
                guard let settings, let cameraManager else { return }
                cameraManager.applyAudioRoutePolicy(settings)
            }
            .store(in: &cancellables)

        // 7. Format / Stabilization Settings (diff-guarded inside CameraManager)
        Publishers.Merge(
            settings.$frameRate.dropFirst().map { _ in () },
            settings.$rearStabilization.dropFirst().map { _ in () }
        )
        .debounce(for: .milliseconds(35), scheduler: RunLoop.main)
        .sink { [weak settings, weak cameraManager] in
            guard let settings, let cameraManager else { return }
            cameraManager.applySettings(settings)
        }
        .store(in: &cancellables)
    }

    func unbind() {
        cancellables.removeAll()
        isBound = false
    }

    deinit {
        cancellables.removeAll()
    }
}
