import Foundation
import CoreMotion
import UIKit

enum CameraLevelMode: Equatable {
    /// Upright shooting (|pitch| <= 75°): dual-axis Roll + Pitch HUD
    case horizon
    /// Flat-lay downward (pitch < -75°) or upward (pitch > 75°): dual crosshair HUD
    case flatSurface
}

/// Consolidated value-type HUD state so CameraLevelHUDView only redraws on meaningful motion changes (>= 0.15° or lock transition).
struct LevelHUDState: Equatable {
    var rollDegrees: Double = 0.0
    var pitchDegrees: Double = 0.0
    var isRollLevel: Bool = false
    var isPitchLevel: Bool = false
    var isDualAxisLevel: Bool = false
    var isActive: Bool = false

    // Extended fields for full dual-axis + flat-lay HUD rendering
    var mode: CameraLevelMode = .horizon
    var filteredRollDeg: Double = 0.0
    var flatOffsetX: Double = 0.0
    var flatOffsetY: Double = 0.0
    var isFlatLocked: Bool = false
    var lockPulseToken: Int = 0
}

/// Isolated observable model for CameraLevelHUDView so MainCameraView (holding CameraLevelMotionManager via @StateObject)
/// NEVER receives 20-60Hz objectWillChange redraws during handheld shooting (Iron Rule #7).
final class LevelHUDModel: ObservableObject {
    @Published var hudState: LevelHUDState = LevelHUDState()
}

/// Isolated CoreMotion manager for the dual-axis electronic spirit level.
/// Holds zero @Published properties itself; CameraLevelHUDView subscribes strictly to `hudModel` (Iron Rule #7).
/// Uses NSLock for cross-thread safety, 60Hz standby / 20Hz recording cadence, and >= 0.15° deadband deduplication.
final class CameraLevelMotionManager: ObservableObject {
    // MARK: - Isolated Sub-Model (Zero MainCameraView Redraws!)
    let hudModel = LevelHUDModel()

    // MARK: - Read-only Compatibility Accessors (zero @Published on manager)
    var hudState: LevelHUDState { hudModel.hudState }
    var mode: CameraLevelMode { hudModel.hudState.mode }
    var displayRollDeg: Double { hudModel.hudState.rollDegrees }
    var displayPitchDeg: Double { hudModel.hudState.pitchDegrees }
    var filteredRollDeg: Double { hudModel.hudState.filteredRollDeg }
    var flatOffsetX: Double { hudModel.hudState.flatOffsetX }
    var flatOffsetY: Double { hudModel.hudState.flatOffsetY }
    var isRollLocked: Bool { hudModel.hudState.isRollLevel }
    var isPitchLocked: Bool { hudModel.hudState.isPitchLevel }
    var isFlatLocked: Bool { hudModel.hudState.isFlatLocked }
    var lockPulseToken: Int { hudModel.hudState.lockPulseToken }
    var isActive: Bool { hudModel.hudState.isActive }

    // MARK: - Private CoreMotion & Thread-Safe State
    private let motionManager = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.pureprompter.level.motion"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        return q
    }()

    private let stateLock = NSLock()
    private var isRecordingFlag: Bool = false
    private var isEnabledFlag: Bool = true
    private var isRunningFlag: Bool = false
    private var hasInitializedFilter: Bool = false
    private var lastDispatchedState: LevelHUDState = LevelHUDState()

    // EMA low-pass filter state (accessed strictly on motionQueue, reset under stateLock)
    private let emaAlpha: Double = 0.22
    private var emaRollDeg: Double = 0.0
    private var emaPitchDeg: Double = 0.0
    private var emaFlatX: Double = 0.0
    private var emaFlatY: Double = 0.0

    // Hysteresis thresholds (snappy ±0.8° lock-in, ±1.8° release prevents rapid re-triggering)
    private let horizonLockEnterDeg: Double = 0.8
    private let horizonLockExitDeg: Double = 1.8
    private let flatLockEnterDeg: Double = 0.8
    private let flatLockExitDeg: Double = 1.8
    private let modeEnterFlatPitchDeg: Double = 75.0
    private let modeExitFlatPitchDeg: Double = 70.0

    // Deadband thresholds to silence tripod micro-noise (0 main-thread dispatches when stationary)
    private let anglePublishThresholdDeg: Double = 0.15
    private let flatPublishThreshold: Double = 0.0025

    private var currentModeInternal: CameraLevelMode = .horizon
    private var rollLockedInternal: Bool = false
    private var pitchLockedInternal: Bool = false
    private var flatLockedInternal: Bool = false
    private var lockPulseCounter: Int = 0

    // Main-thread only
    private var hapticGenerator: UIImpactFeedbackGenerator?

    deinit {
        stop()
    }

    // MARK: - Lifecycle Control
    func start(isRecording: Bool, enabled: Bool) {
        stateLock.lock()
        isRecordingFlag = isRecording
        isEnabledFlag = enabled
        let alreadyRunning = isRunningFlag
        stateLock.unlock()

        guard enabled, motionManager.isDeviceMotionAvailable else {
            stop()
            return
        }

        if !isRecording {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.hapticGenerator == nil {
                    self.hapticGenerator = UIImpactFeedbackGenerator(style: .rigid)
                }
                self.hapticGenerator?.prepare()
            }
        }

        // 60Hz in standby for smooth alignment; 20Hz in recording ghost mode to minimize CPU/battery
        let targetInterval: TimeInterval = isRecording ? (1.0 / 20.0) : (1.0 / 60.0)
        if abs(motionManager.deviceMotionUpdateInterval - targetInterval) > 0.001 {
            motionManager.deviceMotionUpdateInterval = targetInterval
        }

        guard !alreadyRunning else { return }

        stateLock.lock()
        isRunningFlag = true
        hasInitializedFilter = false
        var activeState = lastDispatchedState
        activeState.isActive = true
        lastDispatchedState = activeState
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if !self.hudModel.hudState.isActive {
                var next = self.hudModel.hudState
                next.isActive = true
                self.hudModel.hudState = next
            }
        }

        motionManager.startDeviceMotionUpdates(to: motionQueue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            self.processMotionOnMotionQueue(motion)
        }
    }

    func updateState(isRecording: Bool, enabled: Bool) {
        stateLock.lock()
        isRecordingFlag = isRecording
        isEnabledFlag = enabled
        let running = isRunningFlag
        stateLock.unlock()

        if !enabled {
            stop()
            return
        }

        if !running {
            start(isRecording: isRecording, enabled: enabled)
        } else {
            let targetInterval: TimeInterval = isRecording ? (1.0 / 20.0) : (1.0 / 60.0)
            if abs(motionManager.deviceMotionUpdateInterval - targetInterval) > 0.001 {
                motionManager.deviceMotionUpdateInterval = targetInterval
            }
            if !isRecording {
                DispatchQueue.main.async { [weak self] in
                    self?.hapticGenerator?.prepare()
                }
            }
        }
    }

    func stop() {
        stateLock.lock()
        let wasRunning = isRunningFlag
        isRunningFlag = false
        hasInitializedFilter = false
        var inactiveState = lastDispatchedState
        inactiveState.isActive = false
        lastDispatchedState = inactiveState
        stateLock.unlock()

        if wasRunning {
            motionManager.stopDeviceMotionUpdates()
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.hudModel.hudState.isActive {
                var next = self.hudModel.hudState
                next.isActive = false
                self.hudModel.hudState = next
            }
        }
    }

    // MARK: - Gimbal-Lock-Free Gravity Processing & Hysteresis State Machine
    private func processMotionOnMotionQueue(_ motion: CMDeviceMotion) {
        stateLock.lock()
        let running = isRunningFlag
        let enabled = isEnabledFlag
        let recording = isRecordingFlag
        let initialized = hasInitializedFilter
        if !initialized {
            hasInitializedFilter = true
        }
        stateLock.unlock()

        guard running && enabled else { return }

        let g = motion.gravity
        // Gimbal-lock-free Pitch & Roll directly from 3D gravity vector (Portrait orientation: g = (0, -1, 0) when upright)
        let horizMag = sqrt(g.x * g.x + g.y * g.y)
        let rawPitchDeg = atan2(g.z, horizMag) * 180.0 / .pi
        let rawRollDeg = atan2(g.x, -g.y) * 180.0 / .pi

        // Flat-surface 2D offset (gx, gy) when phone is facing down (g.z < 0) or up (g.z > 0)
        let rawFlatX = g.x
        let rawFlatY = (g.z < 0) ? -g.y : g.y

        if !initialized {
            emaRollDeg = rawRollDeg
            emaPitchDeg = rawPitchDeg
            emaFlatX = rawFlatX
            emaFlatY = rawFlatY
            currentModeInternal = abs(rawPitchDeg) > modeEnterFlatPitchDeg ? .flatSurface : .horizon
            rollLockedInternal = false
            pitchLockedInternal = false
            flatLockedInternal = false
        } else {
            var rollDelta = rawRollDeg - emaRollDeg
            if rollDelta > 180.0 { rollDelta -= 360.0 }
            if rollDelta < -180.0 { rollDelta += 360.0 }
            emaRollDeg += emaAlpha * rollDelta
            if emaRollDeg > 180.0 { emaRollDeg -= 360.0 }
            if emaRollDeg < -180.0 { emaRollDeg += 360.0 }

            emaPitchDeg = emaPitchDeg + emaAlpha * (rawPitchDeg - emaPitchDeg)
            emaFlatX = emaFlatX + emaAlpha * (rawFlatX - emaFlatX)
            emaFlatY = emaFlatY + emaAlpha * (rawFlatY - emaFlatY)
        }

        // Mode switching with 5° hysteresis (enter flat mode > 75°, exit < 70°)
        let absPitch = abs(emaPitchDeg)
        if currentModeInternal == .horizon && absPitch > modeEnterFlatPitchDeg {
            currentModeInternal = .flatSurface
            rollLockedInternal = false
            pitchLockedInternal = false
        } else if currentModeInternal == .flatSurface && absPitch < modeExitFlatPitchDeg {
            currentModeInternal = .horizon
            flatLockedInternal = false
        }

        var didTriggerNewLock = false
        let nextMode = currentModeInternal

        if nextMode == .horizon {
            let absRoll = abs(emaRollDeg)
            if !rollLockedInternal {
                if absRoll <= horizonLockEnterDeg {
                    rollLockedInternal = true
                    didTriggerNewLock = true
                }
            } else if absRoll > horizonLockExitDeg {
                rollLockedInternal = false
            }

            if !pitchLockedInternal {
                if absPitch <= horizonLockEnterDeg {
                    pitchLockedInternal = true
                    didTriggerNewLock = true
                }
            } else if absPitch > horizonLockExitDeg {
                pitchLockedInternal = false
            }
        } else {
            let flatSin = min(1.0, hypot(emaFlatX, emaFlatY))
            let flatTiltDeg = asin(flatSin) * 180.0 / .pi
            if !flatLockedInternal {
                if flatTiltDeg <= flatLockEnterDeg {
                    flatLockedInternal = true
                    didTriggerNewLock = true
                }
            } else if flatTiltDeg > flatLockExitDeg {
                flatLockedInternal = false
            }
        }

        if didTriggerNewLock {
            lockPulseCounter &+= 1
        }

        // Magnetic snap to 0.0° when locked
        let snappedRoll = rollLockedInternal ? 0.0 : emaRollDeg
        let snappedPitch = pitchLockedInternal ? 0.0 : emaPitchDeg
        let snappedFlatX = flatLockedInternal ? 0.0 : emaFlatX
        let snappedFlatY = flatLockedInternal ? 0.0 : emaFlatY
        let isDualLevel = (nextMode == .horizon) ? (rollLockedInternal && pitchLockedInternal) : flatLockedInternal

        let candidate = LevelHUDState(
            rollDegrees: snappedRoll,
            pitchDegrees: snappedPitch,
            isRollLevel: rollLockedInternal,
            isPitchLevel: pitchLockedInternal,
            isDualAxisLevel: isDualLevel,
            isActive: true,
            mode: nextMode,
            filteredRollDeg: emaRollDeg,
            flatOffsetX: snappedFlatX,
            flatOffsetY: snappedFlatY,
            isFlatLocked: flatLockedInternal,
            lockPulseToken: lockPulseCounter
        )

        // Deadband deduplication: skip main-thread dispatch completely when stationary (e.g. on tripod)
        stateLock.lock()
        let prev = lastDispatchedState
        let shouldPublish: Bool
        if !initialized
            || candidate.isActive != prev.isActive
            || candidate.mode != prev.mode
            || candidate.isRollLevel != prev.isRollLevel
            || candidate.isPitchLevel != prev.isPitchLevel
            || candidate.isFlatLocked != prev.isFlatLocked
            || candidate.isDualAxisLevel != prev.isDualAxisLevel
            || candidate.lockPulseToken != prev.lockPulseToken {
            shouldPublish = true
        } else if nextMode == .horizon {
            shouldPublish = abs(candidate.rollDegrees - prev.rollDegrees) >= anglePublishThresholdDeg
                || abs(candidate.pitchDegrees - prev.pitchDegrees) >= anglePublishThresholdDeg
                || abs(candidate.filteredRollDeg - prev.filteredRollDeg) >= anglePublishThresholdDeg
        } else {
            shouldPublish = abs(candidate.flatOffsetX - prev.flatOffsetX) >= flatPublishThreshold
                || abs(candidate.flatOffsetY - prev.flatOffsetY) >= flatPublishThreshold
        }

        if shouldPublish {
            lastDispatchedState = candidate
        }
        stateLock.unlock()

        guard shouldPublish else { return }

        // Strictly mute all haptics while recording (Iron Rule #8: protects OIS & microphone audio!)
        let shouldFireHaptic = didTriggerNewLock && !recording

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.hudModel.hudState != candidate {
                self.hudModel.hudState = candidate
            }

            if shouldFireHaptic {
                // Re-verify recording state right before firing Taptic Engine
                self.stateLock.lock()
                let currentlyRecording = self.isRecordingFlag
                self.stateLock.unlock()
                guard !currentlyRecording else { return }

                if self.hapticGenerator == nil {
                    self.hapticGenerator = UIImpactFeedbackGenerator(style: .rigid)
                }
                self.hapticGenerator?.impactOccurred(intensity: 0.78)
                self.hapticGenerator?.prepare()
            }
        }
    }
}
