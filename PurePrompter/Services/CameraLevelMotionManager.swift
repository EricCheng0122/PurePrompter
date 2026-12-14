import Foundation
import CoreMotion
import UIKit

enum CameraLevelMode: Equatable {
    /// Upright shooting (|pitch| <= 75°): dual-axis Roll + Pitch HUD
    case horizon
    /// Flat-lay downward (pitch < -75°) or upward (pitch > 75°): dual crosshair HUD
    case flatSurface
}

/// Isolated CoreMotion manager for the dual-axis electronic spirit level.
/// Only CameraLevelHUDView observes this object — MainCameraView NEVER subscribes (Iron Rule #7).
final class CameraLevelMotionManager: ObservableObject {
    // MARK: - Published Render State (consumed only by CameraLevelHUDView)
    @Published var mode: CameraLevelMode = .horizon
    /// Filtered & magnetically-snapped Roll angle in degrees (0.0 when locked within ±0.4°)
    @Published var displayRollDeg: Double = 0.0
    /// Filtered & magnetically-snapped Pitch angle in degrees (0.0 when locked within ±0.4°)
    @Published var displayPitchDeg: Double = 0.0
    /// Raw filtered Roll angle (used for smart ±18° fade-out)
    @Published var filteredRollDeg: Double = 0.0
    /// Overhead / upward 2D normalized tilt offset (-1.0 ... 1.0) for the drifting crosshair
    @Published var flatOffsetX: Double = 0.0
    @Published var flatOffsetY: Double = 0.0
    @Published var isRollLocked: Bool = false
    @Published var isPitchLocked: Bool = false
    @Published var isFlatLocked: Bool = false
    /// Increments each time a fresh lock occurs so the HUD can run a crisp 1.0 -> 1.04 -> 1.0 pulse
    @Published var lockPulseToken: Int = 0
    @Published var isActive: Bool = false

    // MARK: - Private CoreMotion & Hysteresis State
    private let motionManager = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.pureprompter.level.motion"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        return q
    }()

    private var isRecordingFlag: Bool = false
    private var isEnabledFlag: Bool = true
    private var isRunning: Bool = false

    // EMA low-pass filter state (alpha = 0.20 eliminates hand micro-jitter while staying responsive)
    private let emaAlpha: Double = 0.20
    private var hasInitializedFilter: Bool = false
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

    private var currentModeInternal: CameraLevelMode = .horizon
    private var rollLockedInternal: Bool = false
    private var pitchLockedInternal: Bool = false
    private var flatLockedInternal: Bool = false

    private var hapticGenerator: UIImpactFeedbackGenerator?

    deinit {
        stop()
    }

    // MARK: - Lifecycle Control
    func start(isRecording: Bool, enabled: Bool) {
        self.isRecordingFlag = isRecording
        self.isEnabledFlag = enabled

        guard enabled, motionManager.isDeviceMotionAvailable else {
            stop()
            return
        }

        if hapticGenerator == nil {
            let gen = UIImpactFeedbackGenerator(style: .rigid)
            gen.prepare()
            hapticGenerator = gen
        }

        // 120Hz in standby for ultra-smooth alignment; 30Hz in recording ghost mode to save battery/CPU
        let targetInterval: TimeInterval = isRecording ? (1.0 / 30.0) : (1.0 / 120.0)
        if abs(motionManager.deviceMotionUpdateInterval - targetInterval) > 0.001 {
            motionManager.deviceMotionUpdateInterval = targetInterval
        }

        guard !isRunning else { return }
        isRunning = true
        hasInitializedFilter = false

        DispatchQueue.main.async {
            self.isActive = true
        }

        motionManager.startDeviceMotionUpdates(to: motionQueue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            self.processMotionOnMotionQueue(motion)
        }
    }

    func updateState(isRecording: Bool, enabled: Bool) {
        self.isRecordingFlag = isRecording
        self.isEnabledFlag = enabled

        if !enabled {
            stop()
            return
        }

        if !isRunning {
            start(isRecording: isRecording, enabled: enabled)
        } else {
            let targetInterval: TimeInterval = isRecording ? (1.0 / 30.0) : (1.0 / 120.0)
            if abs(motionManager.deviceMotionUpdateInterval - targetInterval) > 0.001 {
                motionManager.deviceMotionUpdateInterval = targetInterval
            }
            if !isRecording {
                DispatchQueue.main.async {
                    self.hapticGenerator?.prepare()
                }
            }
        }
    }

    func stop() {
        if isRunning {
            motionManager.stopDeviceMotionUpdates()
            isRunning = false
        }
        hasInitializedFilter = false
        DispatchQueue.main.async {
            if self.isActive {
                self.isActive = false
            }
        }
    }

    // MARK: - Gimbal-Lock-Free Gravity Processing & Hysteresis State Machine
    private func processMotionOnMotionQueue(_ motion: CMDeviceMotion) {
        let g = motion.gravity
        // Gimbal-lock-free Pitch & Roll directly from 3D gravity vector (Portrait orientation: g = (0, -1, 0) when upright)
        let horizMag = sqrt(g.x * g.x + g.y * g.y)
        let rawPitchDeg = atan2(g.z, horizMag) * 180.0 / .pi
        let rawRollDeg = atan2(g.x, -g.y) * 180.0 / .pi

        // Flat-surface 2D offset (gx, gy) when phone is facing down (g.z < 0) or up (g.z > 0)
        let rawFlatX = g.x
        let rawFlatY = (g.z < 0) ? -g.y : g.y

        if !hasInitializedFilter {
            emaRollDeg = rawRollDeg
            emaPitchDeg = rawPitchDeg
            emaFlatX = rawFlatX
            emaFlatY = rawFlatY
            hasInitializedFilter = true
        } else {
            // Handle wrap-around smoothly for roll near ±180°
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

        // Magnetic snap to 0.0° when locked
        let snappedRoll = rollLockedInternal ? 0.0 : emaRollDeg
        let snappedPitch = pitchLockedInternal ? 0.0 : emaPitchDeg
        let snappedFlatX = flatLockedInternal ? 0.0 : emaFlatX
        let snappedFlatY = flatLockedInternal ? 0.0 : emaFlatY

        let finalRollLocked = rollLockedInternal
        let finalPitchLocked = pitchLockedInternal
        let finalFlatLocked = flatLockedInternal
        let rawFilteredRoll = emaRollDeg
        let shouldFireHaptic = didTriggerNewLock && !isRecordingFlag

        DispatchQueue.main.async {
            self.mode = nextMode
            self.displayRollDeg = snappedRoll
            self.displayPitchDeg = snappedPitch
            self.filteredRollDeg = rawFilteredRoll
            self.flatOffsetX = snappedFlatX
            self.flatOffsetY = snappedFlatY
            self.isRollLocked = finalRollLocked
            self.isPitchLocked = finalPitchLocked
            self.isFlatLocked = finalFlatLocked

            if didTriggerNewLock {
                self.lockPulseToken += 1
            }

            // Strictly mute all haptics while recording (protects OIS & microphone audio!)
            if shouldFireHaptic {
                if self.hapticGenerator == nil {
                    self.hapticGenerator = UIImpactFeedbackGenerator(style: .rigid)
                }
                self.hapticGenerator?.impactOccurred(intensity: 0.78)
                self.hapticGenerator?.prepare()
            }
        }
    }
}
