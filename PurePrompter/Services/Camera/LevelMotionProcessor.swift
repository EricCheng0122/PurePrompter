import Foundation

struct LevelMotionOutput: Equatable {
    let state: LevelHUDState
    let shouldPublish: Bool
    let didTriggerNewLock: Bool
}

/// Pure, hardware-independent 3D gravity vector -> dual-axis spirit level processor.
/// Implements gimbal-lock-free Pitch/Roll math, EMA low-pass filtering, mode/lock hysteresis,
/// magnetic 0.0° snap, and deadband deduplication (including skipping locked `filteredRollDeg` micro-jitter).
struct LevelMotionProcessor {
    // Filter & threshold constants
    let emaAlpha: Double
    let horizonLockEnterDeg: Double
    let horizonLockExitDeg: Double
    let flatLockEnterDeg: Double
    let flatLockExitDeg: Double
    let modeEnterFlatPitchDeg: Double
    let modeExitFlatPitchDeg: Double
    let anglePublishThresholdDeg: Double
    let flatPublishThreshold: Double

    // Internal filter & state machine
    private(set) var hasInitializedFilter: Bool = false
    private(set) var emaRollDeg: Double = 0.0
    private(set) var emaPitchDeg: Double = 0.0
    private(set) var emaFlatX: Double = 0.0
    private(set) var emaFlatY: Double = 0.0
    private(set) var currentMode: CameraLevelMode = .horizon
    private(set) var rollLocked: Bool = false
    private(set) var pitchLocked: Bool = false
    private(set) var flatLocked: Bool = false
    private(set) var lockPulseCounter: Int = 0
    private(set) var lastDispatchedState: LevelHUDState = LevelHUDState()

    init(
        emaAlpha: Double = 0.22,
        horizonLockEnterDeg: Double = 0.8,
        horizonLockExitDeg: Double = 1.8,
        flatLockEnterDeg: Double = 0.8,
        flatLockExitDeg: Double = 1.8,
        modeEnterFlatPitchDeg: Double = 75.0,
        modeExitFlatPitchDeg: Double = 70.0,
        anglePublishThresholdDeg: Double = 0.15,
        flatPublishThreshold: Double = 0.0025
    ) {
        self.emaAlpha = emaAlpha
        self.horizonLockEnterDeg = horizonLockEnterDeg
        self.horizonLockExitDeg = horizonLockExitDeg
        self.flatLockEnterDeg = flatLockEnterDeg
        self.flatLockExitDeg = flatLockExitDeg
        self.modeEnterFlatPitchDeg = modeEnterFlatPitchDeg
        self.modeExitFlatPitchDeg = modeExitFlatPitchDeg
        self.anglePublishThresholdDeg = anglePublishThresholdDeg
        self.flatPublishThreshold = flatPublishThreshold
    }

    mutating func resetFilter(isActive: Bool) {
        hasInitializedFilter = false
        var next = lastDispatchedState
        next.isActive = isActive
        lastDispatchedState = next
    }

    /// Processes a normalized 3D gravity vector `(gx, gy, gz)` in Portrait device coordinates
    /// (upright portrait: `g = (0, -1, 0)`).
    mutating func processGravity(gx: Double, gy: Double, gz: Double) -> LevelMotionOutput {
        let wasInitialized = hasInitializedFilter
        if !wasInitialized {
            hasInitializedFilter = true
        }

        let horizMag = sqrt(gx * gx + gy * gy)
        let rawPitchDeg = atan2(gz, horizMag) * 180.0 / .pi
        let rawRollDeg = atan2(gx, -gy) * 180.0 / .pi

        let rawFlatX = gx
        let rawFlatY = (gz < 0) ? -gy : gy

        if !wasInitialized {
            emaRollDeg = rawRollDeg
            emaPitchDeg = rawPitchDeg
            emaFlatX = rawFlatX
            emaFlatY = rawFlatY
            currentMode = abs(rawPitchDeg) > modeEnterFlatPitchDeg ? .flatSurface : .horizon
            rollLocked = false
            pitchLocked = false
            flatLocked = false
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

        let absPitch = abs(emaPitchDeg)
        if currentMode == .horizon && absPitch > modeEnterFlatPitchDeg {
            currentMode = .flatSurface
            rollLocked = false
            pitchLocked = false
        } else if currentMode == .flatSurface && absPitch < modeExitFlatPitchDeg {
            currentMode = .horizon
            flatLocked = false
        }

        var didTriggerNewLock = false
        let nextMode = currentMode

        if nextMode == .horizon {
            let absRoll = abs(emaRollDeg)
            if !rollLocked {
                if absRoll <= horizonLockEnterDeg {
                    rollLocked = true
                    didTriggerNewLock = true
                }
            } else if absRoll > horizonLockExitDeg {
                rollLocked = false
            }

            if !pitchLocked {
                if absPitch <= horizonLockEnterDeg {
                    pitchLocked = true
                    didTriggerNewLock = true
                }
            } else if absPitch > horizonLockExitDeg {
                pitchLocked = false
            }
        } else {
            let flatSin = min(1.0, hypot(emaFlatX, emaFlatY))
            let flatTiltDeg = asin(flatSin) * 180.0 / .pi
            if !flatLocked {
                if flatTiltDeg <= flatLockEnterDeg {
                    flatLocked = true
                    didTriggerNewLock = true
                }
            } else if flatTiltDeg > flatLockExitDeg {
                flatLocked = false
            }
        }

        if didTriggerNewLock {
            lockPulseCounter &+= 1
        }

        let snappedRoll = rollLocked ? 0.0 : emaRollDeg
        let snappedPitch = pitchLocked ? 0.0 : emaPitchDeg
        let snappedFlatX = flatLocked ? 0.0 : emaFlatX
        let snappedFlatY = flatLocked ? 0.0 : emaFlatY
        let isDualLevel = (nextMode == .horizon) ? (rollLocked && pitchLocked) : flatLocked

        let candidate = LevelHUDState(
            rollDegrees: snappedRoll,
            pitchDegrees: snappedPitch,
            isRollLevel: rollLocked,
            isPitchLevel: pitchLocked,
            isDualAxisLevel: isDualLevel,
            isActive: true,
            mode: nextMode,
            filteredRollDeg: emaRollDeg,
            flatOffsetX: snappedFlatX,
            flatOffsetY: snappedFlatY,
            isFlatLocked: flatLocked,
            lockPulseToken: lockPulseCounter
        )

        let prev = lastDispatchedState
        let shouldPublish: Bool
        if !wasInitialized
            || candidate.isActive != prev.isActive
            || candidate.mode != prev.mode
            || candidate.isRollLevel != prev.isRollLevel
            || candidate.isPitchLevel != prev.isPitchLevel
            || candidate.isFlatLocked != prev.isFlatLocked
            || candidate.isDualAxisLevel != prev.isDualAxisLevel
            || candidate.lockPulseToken != prev.lockPulseToken {
            shouldPublish = true
        } else if nextMode == .horizon {
            // Skip `filteredRollDeg` micro-jitter comparison when roll is locked (CameraLevelHUDView only uses it > 14°)
            let filteredRollChanged = !rollLocked && abs(candidate.filteredRollDeg - prev.filteredRollDeg) >= anglePublishThresholdDeg
            shouldPublish = abs(candidate.rollDegrees - prev.rollDegrees) >= anglePublishThresholdDeg
                || abs(candidate.pitchDegrees - prev.pitchDegrees) >= anglePublishThresholdDeg
                || filteredRollChanged
        } else {
            shouldPublish = abs(candidate.flatOffsetX - prev.flatOffsetX) >= flatPublishThreshold
                || abs(candidate.flatOffsetY - prev.flatOffsetY) >= flatPublishThreshold
        }

        if shouldPublish {
            lastDispatchedState = candidate
        }

        return LevelMotionOutput(
            state: candidate,
            shouldPublish: shouldPublish,
            didTriggerNewLock: didTriggerNewLock
        )
    }
}
