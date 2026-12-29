import Foundation
import AVFoundation
import os

/// Owns hardware optical controls exclusively on `sessionQueue`:
/// White Balance, 50Hz Auto-ISO loop, Exposure Bias, Focus / AE-AF Lock, and Zoom (Iron Rules #4, #5, #11, PP-008).
final class CameraHardwareControlService {
    private let logger = Logger(subsystem: "com.pureprompter.camera", category: "HardwareControl")
    private let sessionQueue: DispatchQueue

    private var autoISOController = AutoISOController()
    private var autoISOTimer: DispatchSourceTimer?
    private var pendingFocusRestoreWorkItem: DispatchWorkItem?
    private var pendingAEAFLockMeterWorkItem: DispatchWorkItem?
    private var hardwareLockedWBSnapshot: (kelvin: Float, tint: Float)?

    private(set) var isUserAEAFLockedOnSessionQueue: Bool = false
    private(set) var didAutoLockWBForRecording: Bool = false
    private(set) var didAutoLockExposureForRecording: Bool = false

    // Callbacks wired by CameraManager (all UI updates dispatched to Main by caller)
    var onKelvinLabelChanged: ((String) -> Void)?
    var onExposureLabelsChanged: ((_ shutterLabel: String, _ isAutoShutter: Bool, _ isoLabel: String, _ overexposureWarning: Bool?) -> Void)?
    var onISOLabelChanged: ((String) -> Void)?
    var onOverexposureWarningChanged: ((Bool) -> Void)?
    var onAEAFLockChanged: ((Bool) -> Void)?
    var onZoomCached: ((CGFloat) -> Void)?

    init(sessionQueue: DispatchQueue) {
        self.sessionQueue = sessionQueue
    }

    deinit {
        autoISOTimer?.cancel()
        pendingFocusRestoreWorkItem?.cancel()
        pendingAEAFLockMeterWorkItem?.cancel()
    }

    // MARK: - Device Configuration Lock Helper (H-07)
    @discardableResult
    func withLockedDevice(
        _ device: AVCaptureDevice,
        context: String,
        _ body: (AVCaptureDevice) -> Void
    ) -> Bool {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            body(device)
            return true
        } catch {
            logger.error("[\(context)] Failed lockForConfiguration: \(error.localizedDescription)")
            return false
        }
    }

    func clampedGains(_ gains: AVCaptureDevice.WhiteBalanceGains, maxGain: Float) -> AVCaptureDevice.WhiteBalanceGains {
        let upper = max(1.0, maxGain - 0.01)
        return AVCaptureDevice.WhiteBalanceGains(
            redGain: min(max(gains.redGain, 1.0), upper),
            greenGain: min(max(gains.greenGain, 1.0), upper),
            blueGain: min(max(gains.blueGain, 1.0), upper)
        )
    }

    func clampedDuration(_ desired: CMTime, device: AVCaptureDevice) -> CMTime {
        let minD = device.activeFormat.minExposureDuration
        let maxD = device.activeFormat.maxExposureDuration
        if CMTimeCompare(desired, minD) < 0 { return minD }
        if CMTimeCompare(desired, maxD) > 0 { return maxD }
        return desired
    }

    func cancelPendingFocusRestore() {
        pendingFocusRestoreWorkItem?.cancel()
        pendingFocusRestoreWorkItem = nil
        pendingAEAFLockMeterWorkItem?.cancel()
        pendingAEAFLockMeterWorkItem = nil
    }

    func resetForLensSwitch() {
        cancelPendingFocusRestore()
        isUserAEAFLockedOnSessionQueue = false
        stopAutoISOLoop()
        autoISOController.reset()
        onAEAFLockChanged?(false)
    }

    func clearRecordingAutoLockFlags() {
        didAutoLockWBForRecording = false
        didAutoLockExposureForRecording = false
    }

    // MARK: - Zoom
    func applyZoomFactor(_ zoom: CGFloat, to device: AVCaptureDevice) {
        let clamped = min(max(zoom, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        if withLockedDevice(device, context: "applyZoomFactor") { dev in
            if dev.isRampingVideoZoom {
                dev.cancelVideoZoomRamp()
            }
            dev.videoZoomFactor = clamped
        } {
            onZoomCached?(clamped)
        }
    }

    func rampOrApplyZoomFactor(_ zoom: CGFloat, to device: AVCaptureDevice, smooth: Bool) {
        let clamped = min(max(zoom, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        if withLockedDevice(device, context: "rampOrApplyZoomFactor") { dev in
            if dev.isRampingVideoZoom {
                dev.cancelVideoZoomRamp()
            }
            if smooth && abs(dev.videoZoomFactor - clamped) >= 0.05 {
                dev.ramp(toVideoZoomFactor: clamped, withRate: 10.0)
            } else {
                dev.videoZoomFactor = clamped
            }
        } {
            onZoomCached?(clamped)
        }
    }

    func setPinchZoom(factor: CGFloat, on device: AVCaptureDevice) {
        guard device.position == .back else { return }
        let upper = min(device.maxAvailableVideoZoomFactor, 12.0)
        let clamped = min(max(factor, device.minAvailableVideoZoomFactor), upper)
        if withLockedDevice(device, context: "setPinchZoom") { dev in
            dev.videoZoomFactor = clamped
        } {
            onZoomCached?(clamped)
        }
    }

    // MARK: - Focus & AE/AF Lock
    func focusAndExpose(
        at devicePoint: CGPoint,
        on device: AVCaptureDevice,
        snapshot: CameraSettingsSnapshot,
        isRecording: Bool,
        currentDeviceProvider: @escaping () -> AVCaptureDevice?,
        currentSnapshotProvider: @escaping () -> CameraSettingsSnapshot,
        isSessionRunningProvider: @escaping () -> Bool
    ) {
        cancelPendingFocusRestore()
        let wasLocked = isUserAEAFLockedOnSessionQueue
        var shouldScheduleContinuousRestore = false

        let locked = withLockedDevice(device, context: "focusAndExpose") { dev in
            if dev.isFocusPointOfInterestSupported {
                dev.focusPointOfInterest = devicePoint
                if dev.isFocusModeSupported(.continuousAutoFocus) {
                    dev.focusMode = .continuousAutoFocus
                } else if dev.isFocusModeSupported(.autoFocus) {
                    dev.focusMode = .autoFocus
                    shouldScheduleContinuousRestore = true
                }
            } else if dev.isFocusModeSupported(.continuousAutoFocus) {
                dev.focusMode = .continuousAutoFocus
            }

            if dev.isExposurePointOfInterestSupported && !isRecording {
                dev.exposurePointOfInterest = devicePoint
                if !snapshot.antiFlicker50Hz {
                    if dev.isExposureModeSupported(.continuousAutoExposure) {
                        dev.exposureMode = .continuousAutoExposure
                    }
                } else if !snapshot.lockISO {
                    if self.autoISOTimer == nil {
                        self.startAutoISOLoop(
                            shutterDenominator: snapshot.frameRate.antiFlickerShutterDenominator,
                            deviceProvider: currentDeviceProvider,
                            snapshotProvider: currentSnapshotProvider,
                            isSessionRunningProvider: isSessionRunningProvider
                        )
                    }
                    self.autoISOController.activate()
                }
            }
        }

        guard locked else { return }

        isUserAEAFLockedOnSessionQueue = false
        if wasLocked {
            onAEAFLockChanged?(false)
        }

        if wasLocked && !isRecording && snapshot.antiFlicker50Hz && !snapshot.lockISO {
            startAutoISOLoop(
                shutterDenominator: snapshot.frameRate.antiFlickerShutterDenominator,
                deviceProvider: currentDeviceProvider,
                snapshotProvider: currentSnapshotProvider,
                isSessionRunningProvider: isSessionRunningProvider
            )
            autoISOController.activate()
        }

        if shouldScheduleContinuousRestore {
            let workItem = DispatchWorkItem { [weak self] in
                guard let self, !self.isUserAEAFLockedOnSessionQueue,
                      let currentDevice = currentDeviceProvider(), currentDevice === device else { return }
                guard currentDevice.isFocusModeSupported(.continuousAutoFocus) else { return }
                self.withLockedDevice(currentDevice, context: "focusAndExpose.restoreContinuousAF") { dev in
                    dev.focusMode = .continuousAutoFocus
                }
            }
            pendingFocusRestoreWorkItem = workItem
            sessionQueue.asyncAfter(deadline: .now() + 3.0, execute: workItem)
        }
    }

    func lockFocusAndExposure(
        at devicePoint: CGPoint,
        on device: AVCaptureDevice,
        snapshot: CameraSettingsSnapshot
    ) {
        cancelPendingFocusRestore()

        let locked = withLockedDevice(device, context: "lockFocusAndExposure") { dev in
            if dev.isFocusPointOfInterestSupported {
                dev.focusPointOfInterest = devicePoint
            }
            if dev.isFocusModeSupported(.autoFocus) {
                dev.focusMode = .autoFocus
            } else if dev.isFocusModeSupported(.locked) {
                dev.focusMode = .locked
            }

            if dev.isExposurePointOfInterestSupported {
                dev.exposurePointOfInterest = devicePoint
            }
            if !snapshot.antiFlicker50Hz {
                if dev.isExposureModeSupported(.autoExpose) {
                    dev.exposureMode = .autoExpose
                } else if dev.isExposureModeSupported(.locked) {
                    dev.exposureMode = .locked
                }
            }
        }

        guard locked else { return }

        isUserAEAFLockedOnSessionQueue = true
        stopAutoISOLoop()
        onAEAFLockChanged?(true)

        if snapshot.antiFlicker50Hz {
            onISOLabelChanged?("ISO \(Int(device.iso)) 锁")
            // CODE-04: Sample exposureTargetOffset at the new exposurePointOfInterest after brief metering settle
            // so 50Hz anti-flicker mode genuinely spot-meters the long-pressed point before locking custom ISO.
            if !snapshot.lockISO && device.isExposureModeSupported(.custom) {
                let denom = snapshot.frameRate.antiFlickerShutterDenominator
                let bias = snapshot.exposureBias
                let settleWork = DispatchWorkItem { [weak self, weak device] in
                    guard let self,
                          self.isUserAEAFLockedOnSessionQueue,
                          let dev = device else { return }
                    let errorEV = dev.exposureTargetOffset - bias
                    let clampedEV = min(max(errorEV, -2.5), 2.5)
                    let targetISO: Float
                    if abs(clampedEV) >= 0.12 {
                        let rawTarget = dev.iso * powf(2.0, -clampedEV * 0.72)
                        targetISO = min(max(rawTarget, dev.activeFormat.minISO), dev.activeFormat.maxISO)
                    } else {
                        targetISO = min(max(dev.iso, dev.activeFormat.minISO), dev.activeFormat.maxISO)
                    }
                    let targetDuration = self.clampedDuration(CMTime(value: 1, timescale: denom), device: dev)
                    if self.withLockedDevice(dev, context: "lockFocusAndExposure.50HzSpotLock") { d in
                        d.setExposureModeCustom(duration: targetDuration, iso: targetISO, completionHandler: nil)
                    } {
                        self.onISOLabelChanged?("ISO \(Int(targetISO)) 锁")
                    }
                }
                pendingAEAFLockMeterWorkItem = settleWork
                sessionQueue.asyncAfter(deadline: .now() + 0.16, execute: settleWork)
            }
        }
    }

    func unlockFocusAndExposure(
        on device: AVCaptureDevice,
        snapshot: CameraSettingsSnapshot,
        isRecording: Bool,
        isSessionRunning: Bool,
        deviceProvider: @escaping () -> AVCaptureDevice?,
        snapshotProvider: @escaping () -> CameraSettingsSnapshot,
        isSessionRunningProvider: @escaping () -> Bool
    ) {
        cancelPendingFocusRestore()
        let unlocked = withLockedDevice(device, context: "unlockFocusAndExposure") { dev in
            if dev.isFocusModeSupported(.continuousAutoFocus) {
                dev.focusMode = .continuousAutoFocus
            }
        }
        guard unlocked else { return }

        isUserAEAFLockedOnSessionQueue = false
        if !isRecording && isSessionRunning {
            applyExposure(
                on: device,
                snapshot: snapshot,
                deviceProvider: deviceProvider,
                snapshotProvider: snapshotProvider,
                isSessionRunningProvider: isSessionRunningProvider
            )
        }
        onAEAFLockChanged?(false)
    }

    // MARK: - White Balance (Iron Rule #5)
    func lockCurrentWhiteBalance(
        on device: AVCaptureDevice,
        onCommitted: @escaping (_ roundedKelvin: Float, _ roundedTint: Float) -> Void
    ) {
        let gains = clampedGains(device.deviceWhiteBalanceGains, maxGain: device.maxWhiteBalanceGain)
        let tempTint = device.temperatureAndTintValues(for: gains)
        let roundedK = min(max((tempTint.temperature / 50).rounded() * 50, 3000), 7500)
        let roundedTint = min(max(tempTint.tint.rounded(), -50), 50)

        let locked = withLockedDevice(device, context: "lockCurrentWhiteBalance") { dev in
            if dev.isWhiteBalanceModeSupported(.locked) {
                dev.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
            }
        }
        guard locked else { return }

        hardwareLockedWBSnapshot = (kelvin: roundedK, tint: roundedTint)
        onCommitted(roundedK, roundedTint)
    }

    func applyWhiteBalanceLive(on device: AVCaptureDevice, snapshot: CameraSettingsSnapshot) {
        if snapshot.wbMode == .lockedCurrent,
           let lockedSnap = hardwareLockedWBSnapshot,
           abs(lockedSnap.kelvin - snapshot.wbKelvin) < 0.01,
           abs(lockedSnap.tint - snapshot.wbTint) < 0.01 {
            return
        }
        hardwareLockedWBSnapshot = nil
        applyWhiteBalance(on: device, snapshot: snapshot)
    }

    func applyWhiteBalance(on device: AVCaptureDevice, snapshot: CameraSettingsSnapshot) {
        var nextLabel: String?
        let locked = withLockedDevice(device, context: "applyWhiteBalance") { dev in
            switch snapshot.wbMode {
            case .auto:
                if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                    dev.whiteBalanceMode = .continuousAutoWhiteBalance
                }
                nextLabel = "自动"

            case .lockedCurrent, .manualKelvin:
                if dev.isWhiteBalanceModeSupported(.locked) {
                    let tempTint = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(
                        temperature: snapshot.wbKelvin,
                        tint: snapshot.wbTint
                    )
                    let raw = dev.deviceWhiteBalanceGains(for: tempTint)
                    let safe = self.clampedGains(raw, maxGain: dev.maxWhiteBalanceGain)
                    dev.setWhiteBalanceModeLocked(with: safe, completionHandler: nil)
                }
                let k = Int(snapshot.wbKelvin)
                let suffix = snapshot.wbMode == .lockedCurrent ? " 锁" : ""
                nextLabel = "\(k)K\(suffix)"
            }
        }
        if locked, let nextLabel {
            onKelvinLabelChanged?(nextLabel)
        }
    }

    // MARK: - Recording Auto-Lock & Restore
    func lockColorAndExposureForRecordingIfNeeded(on device: AVCaptureDevice, snapshot: CameraSettingsSnapshot) {
        didAutoLockWBForRecording = false
        didAutoLockExposureForRecording = false

        guard snapshot.lockExposureAndWBDuringRecording else { return }

        if snapshot.wbMode == .auto && device.isWhiteBalanceModeSupported(.locked) {
            let gains = clampedGains(device.deviceWhiteBalanceGains, maxGain: device.maxWhiteBalanceGain)
            let tempTint = device.temperatureAndTintValues(for: gains)
            let approxK = Int(min(max((tempTint.temperature / 50).rounded() * 50, 3000), 7500))
            if withLockedDevice(device, context: "lockColorForRecording") { dev in
                dev.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
            } {
                didAutoLockWBForRecording = true
                onKelvinLabelChanged?("\(approxK)K 录锁")
            }
        }

        if isUserAEAFLockedOnSessionQueue {
            return
        }

        if snapshot.antiFlicker50Hz {
            if !snapshot.lockISO {
                stopAutoISOLoop()
                didAutoLockExposureForRecording = true
                onISOLabelChanged?("ISO \(Int(device.iso)) 录锁")
            }
        } else if device.isExposureModeSupported(.locked) {
            if withLockedDevice(device, context: "lockExposureForRecording") { dev in
                dev.exposureMode = .locked
            } {
                didAutoLockExposureForRecording = true
                onISOLabelChanged?("曝光录锁")
            }
        }
    }

    func restoreColorAndExposureAfterRecording(
        on device: AVCaptureDevice,
        snapshot: CameraSettingsSnapshot,
        deviceProvider: @escaping () -> AVCaptureDevice?,
        snapshotProvider: @escaping () -> CameraSettingsSnapshot,
        isSessionRunningProvider: @escaping () -> Bool
    ) {
        if didAutoLockWBForRecording {
            didAutoLockWBForRecording = false
            applyWhiteBalance(on: device, snapshot: snapshot)
        }
        if didAutoLockExposureForRecording {
            didAutoLockExposureForRecording = false
            if !isUserAEAFLockedOnSessionQueue {
                applyExposure(
                    on: device,
                    snapshot: snapshot,
                    deviceProvider: deviceProvider,
                    snapshotProvider: snapshotProvider,
                    isSessionRunningProvider: isSessionRunningProvider
                )
            }
        }
    }

    // MARK: - Exposure & 50Hz Anti-Flicker Auto-ISO
    func applyExposureBias(
        _ ev: Float,
        on device: AVCaptureDevice,
        snapshot: CameraSettingsSnapshot,
        deviceProvider: @escaping () -> AVCaptureDevice?,
        snapshotProvider: @escaping () -> CameraSettingsSnapshot,
        isSessionRunningProvider: @escaping () -> Bool
    ) {
        if snapshot.antiFlicker50Hz {
            guard !snapshot.lockISO && !isUserAEAFLockedOnSessionQueue else { return }
            if autoISOTimer == nil {
                startAutoISOLoop(
                    shutterDenominator: snapshot.frameRate.antiFlickerShutterDenominator,
                    deviceProvider: deviceProvider,
                    snapshotProvider: snapshotProvider,
                    isSessionRunningProvider: isSessionRunningProvider
                )
            }
            autoISOController.activate()
        } else {
            withLockedDevice(device, context: "applyExposureBias") { dev in
                let safeBias = min(max(ev, dev.minExposureTargetBias), dev.maxExposureTargetBias)
                dev.setExposureTargetBias(safeBias, completionHandler: nil)
            }
        }
    }

    func applyExposure(
        on device: AVCaptureDevice,
        snapshot: CameraSettingsSnapshot,
        preferredInitialISO: Float? = nil,
        autoISOStartDelay: TimeInterval = 0.12,
        deviceProvider: @escaping () -> AVCaptureDevice?,
        snapshotProvider: @escaping () -> CameraSettingsSnapshot,
        isSessionRunningProvider: @escaping () -> Bool
    ) {
        autoISOController.reset()

        if snapshot.antiFlicker50Hz && device.isExposureModeSupported(.custom) {
            let denom = snapshot.frameRate.antiFlickerShutterDenominator
            let targetDuration = clampedDuration(CMTime(value: 1, timescale: denom), device: device)
            let initial = AutoISOController.computeProportionalInitialISO(
                currentISO: device.iso,
                oldDurationSec: device.exposureDuration.seconds,
                newDurationSec: targetDuration.seconds,
                minISO: device.activeFormat.minISO,
                maxISO: device.activeFormat.maxISO,
                preferredInitialISO: preferredInitialISO
            )

            let locked = withLockedDevice(device, context: "applyExposure.antiFlicker50Hz") { dev in
                dev.setExposureModeCustom(duration: targetDuration, iso: initial.safeISO, completionHandler: nil)
            }
            guard locked else { return }

            let isoText = snapshot.lockISO ? "ISO \(Int(initial.safeISO)) 锁" : "ISO \(Int(initial.safeISO))"
            onExposureLabelsChanged?("1/\(denom)s", false, isoText, initial.hitMinFloor)

            if snapshot.lockISO {
                stopAutoISOLoop()
            } else {
                startAutoISOLoop(
                    shutterDenominator: denom,
                    initialDelay: autoISOStartDelay,
                    deviceProvider: deviceProvider,
                    snapshotProvider: snapshotProvider,
                    isSessionRunningProvider: isSessionRunningProvider
                )
            }
        } else {
            stopAutoISOLoop()
            let locked = withLockedDevice(device, context: "applyExposure.auto") { dev in
                if dev.isExposureModeSupported(.continuousAutoExposure) {
                    dev.exposureMode = .continuousAutoExposure
                }
                let clampedBias = min(max(snapshot.exposureBias, dev.minExposureTargetBias), dev.maxExposureTargetBias)
                dev.setExposureTargetBias(clampedBias, completionHandler: nil)
            }
            guard locked else { return }

            onExposureLabelsChanged?("自动快门", true, "AUTO", false)
        }
    }

    func restoreLockedAEAFAfterPlayback(
        on device: AVCaptureDevice,
        savedExposureDuration: CMTime,
        restoredISO: Float,
        snapshot: CameraSettingsSnapshot
    ) {
        stopAutoISOLoop()
        let lockSucceeded = withLockedDevice(device, context: "restorePrePlaybackOpticalState.aeafLock") { dev in
            if dev.isFocusModeSupported(.autoFocus) {
                dev.focusMode = .autoFocus
            } else if dev.isFocusModeSupported(.locked) {
                dev.focusMode = .locked
            }
            if dev.isExposureModeSupported(.custom) {
                let targetDuration: CMTime
                if snapshot.antiFlicker50Hz {
                    targetDuration = self.clampedDuration(CMTime(value: 1, timescale: snapshot.frameRate.antiFlickerShutterDenominator), device: dev)
                } else {
                    targetDuration = self.clampedDuration(savedExposureDuration, device: dev)
                }
                dev.setExposureModeCustom(duration: targetDuration, iso: restoredISO, completionHandler: nil)
            } else if dev.isExposureModeSupported(.locked) {
                dev.exposureMode = .locked
            }
        }

        if lockSucceeded {
            onAEAFLockChanged?(true)
            if snapshot.antiFlicker50Hz {
                onExposureLabelsChanged?("1/\(snapshot.frameRate.antiFlickerShutterDenominator)s", false, "ISO \(Int(restoredISO)) 锁", nil)
            } else {
                onISOLabelChanged?("AE/AF锁")
            }
        }
    }

    func startAutoISOLoop(
        shutterDenominator: Int32,
        initialDelay: TimeInterval = 0.12,
        deviceProvider: @escaping () -> AVCaptureDevice?,
        snapshotProvider: @escaping () -> CameraSettingsSnapshot,
        isSessionRunningProvider: @escaping () -> Bool
    ) {
        stopAutoISOLoop()
        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        timer.schedule(deadline: .now() + max(0.05, initialDelay), repeating: 0.12)
        timer.setEventHandler { [weak self] in
            guard let self, let device = deviceProvider() else { return }
            let snap = snapshotProvider()
            guard isSessionRunningProvider(), snap.antiFlicker50Hz, !snap.lockISO, !self.isUserAEAFLockedOnSessionQueue else { return }
            guard !device.isAdjustingExposure else { return }

            let result = self.autoISOController.step(
                exposureTargetOffset: device.exposureTargetOffset,
                exposureBias: snap.exposureBias,
                currentISO: device.iso,
                minISO: device.activeFormat.minISO,
                maxISO: device.activeFormat.maxISO
            )

            if let flag = result.overexposureWarningChange {
                self.onOverexposureWarningChanged?(flag)
            }

            guard let nextISO = result.nextISO else { return }
            let targetDuration = self.clampedDuration(CMTime(value: 1, timescale: shutterDenominator), device: device)
            if self.withLockedDevice(device, context: "autoISOLoop") { dev in
                dev.setExposureModeCustom(duration: targetDuration, iso: nextISO, completionHandler: nil)
            } {
                self.onISOLabelChanged?("ISO \(Int(nextISO))")
            }
        }
        autoISOTimer = timer
        timer.resume()
    }

    func stopAutoISOLoop() {
        autoISOTimer?.cancel()
        autoISOTimer = nil
    }
}
