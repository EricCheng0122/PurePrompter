import Foundation
import AVFoundation
import UIKit

struct PrePlaybackOpticalState {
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

/// Orchestrates playback mode optical snapshots, stop/background pause flags, and iOS background task budget
/// so `CameraManager` remains a thin observable facade (Iron Rule #11, PP-008).
final class RecordingLifecycleCoordinator {
    // Strictly accessed on sessionQueue
    var isRecordingOnSessionQueue: Bool = false
    var isInPlaybackModeOnSessionQueue: Bool = false
    var shouldPauseSessionAfterRecording: Bool = false
    private var prePlaybackOpticalState: PrePlaybackOpticalState?

    // Strictly accessed on main thread
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    func capturePrePlaybackOpticalState(
        device: AVCaptureDevice?,
        isUserAEAFLocked: Bool,
        clampedGains: (AVCaptureDevice.WhiteBalanceGains, Float) -> AVCaptureDevice.WhiteBalanceGains
    ) {
        guard let device else {
            prePlaybackOpticalState = nil
            return
        }
        let capturedGains: AVCaptureDevice.WhiteBalanceGains? = device.isWhiteBalanceModeSupported(.locked)
            ? clampedGains(device.deviceWhiteBalanceGains, device.maxWhiteBalanceGain)
            : nil
        prePlaybackOpticalState = PrePlaybackOpticalState(
            deviceUniqueID: device.uniqueID,
            iso: device.iso,
            exposureDuration: device.exposureDuration,
            exposureMode: device.exposureMode,
            exposurePointOfInterest: device.isExposurePointOfInterestSupported ? device.exposurePointOfInterest : nil,
            focusPointOfInterest: device.isFocusPointOfInterestSupported ? device.focusPointOfInterest : nil,
            wbGains: capturedGains,
            zoomFactor: device.videoZoomFactor,
            wasUserAEAFLocked: isUserAEAFLocked
        )
    }

    func consumePrePlaybackOpticalState() -> PrePlaybackOpticalState? {
        let saved = prePlaybackOpticalState
        prePlaybackOpticalState = nil
        return saved
    }

    func beginShortBackgroundTaskSynchronouslyIfMain() {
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
}
