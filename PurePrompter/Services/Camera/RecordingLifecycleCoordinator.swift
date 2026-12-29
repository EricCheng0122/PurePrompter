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

/// Orchestrates playback mode optical snapshots, stop/background pause flags, and a token-keyed iOS background task pool
/// so concurrent queued 4K Photos saves never prematurely terminate background execution (CODE-02, Iron Rule #11).
final class RecordingLifecycleCoordinator {
    typealias BeginBackgroundTaskClosure = (_ name: String, _ expiration: @escaping () -> Void) -> UIBackgroundTaskIdentifier
    typealias EndBackgroundTaskClosure = (_ id: UIBackgroundTaskIdentifier) -> Void

    // Strictly accessed on sessionQueue
    var isRecordingOnSessionQueue: Bool = false
    var isInPlaybackModeOnSessionQueue: Bool = false
    var shouldPauseSessionAfterRecording: Bool = false
    private var prePlaybackOpticalState: PrePlaybackOpticalState?

    // Protected by bgLock so tokens can be safely acquired/ended from any thread while UIKit calls run on main
    private let bgLock = NSLock()
    private var activeBackgroundTasks: [UUID: UIBackgroundTaskIdentifier] = [:]
    private var cancelledTokensBeforeStart: Set<UUID> = []
    private var lifecycleTransitionToken: UUID?

    private let beginHandler: BeginBackgroundTaskClosure
    private let endHandler: EndBackgroundTaskClosure

    init(
        beginHandler: @escaping BeginBackgroundTaskClosure = { name, expiration in
            UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expiration)
        },
        endHandler: @escaping EndBackgroundTaskClosure = { id in
            UIApplication.shared.endBackgroundTask(id)
        }
    ) {
        self.beginHandler = beginHandler
        self.endHandler = endHandler
    }

    var activeBackgroundOperationCount: Int {
        bgLock.lock()
        defer { bgLock.unlock() }
        return activeBackgroundTasks.count
    }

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

    /// Acquires an independent background execution token (CODE-02).
    /// Multiple queued Photos save jobs each hold their own token so Take 1 finishing never kills Take 2's background budget.
    @discardableResult
    func beginBackgroundOperation(named name: String = "PurePrompterFinishAndSaveRecording") -> UUID {
        let token = UUID()
        let startBlock = { [weak self] in
            guard let self else { return }
            self.bgLock.lock()
            if self.cancelledTokensBeforeStart.remove(token) != nil {
                self.bgLock.unlock()
                return
            }
            self.bgLock.unlock()

            let bgID = self.beginHandler(name) { [weak self] in
                self?.endBackgroundOperation(token)
            }
            guard bgID != .invalid else { return }

            var shouldEndImmediately = false
            self.bgLock.lock()
            if self.cancelledTokensBeforeStart.remove(token) != nil {
                shouldEndImmediately = true
            } else {
                self.activeBackgroundTasks[token] = bgID
            }
            self.bgLock.unlock()

            if shouldEndImmediately {
                self.endHandler(bgID)
            }
        }

        if Thread.isMainThread {
            startBlock()
        } else {
            DispatchQueue.main.async(execute: startBlock)
        }
        return token
    }

    /// Releases a specific background execution token once its corresponding operation finishes or expires.
    func endBackgroundOperation(_ token: UUID?) {
        guard let token else { return }
        let endBlock = { [weak self] in
            guard let self else { return }
            self.bgLock.lock()
            let existingID = self.activeBackgroundTasks.removeValue(forKey: token)
            if existingID == nil {
                self.cancelledTokensBeforeStart.insert(token)
            }
            self.bgLock.unlock()

            if let bgID = existingID, bgID != .invalid {
                self.endHandler(bgID)
            }
        }

        if Thread.isMainThread {
            endBlock()
        } else {
            DispatchQueue.main.async(execute: endBlock)
        }
    }

    func beginShortBackgroundTaskSynchronouslyIfMain() {
        bgLock.lock()
        let alreadyActive = (lifecycleTransitionToken != nil)
        bgLock.unlock()
        guard !alreadyActive else { return }

        let token = beginBackgroundOperation(named: "PurePrompterBackgroundTransition")
        bgLock.lock()
        if lifecycleTransitionToken == nil {
            lifecycleTransitionToken = token
            bgLock.unlock()
        } else {
            bgLock.unlock()
            endBackgroundOperation(token)
        }
    }

    func endShortBackgroundTask() {
        bgLock.lock()
        let token = lifecycleTransitionToken
        lifecycleTransitionToken = nil
        bgLock.unlock()
        endBackgroundOperation(token)
    }
}
