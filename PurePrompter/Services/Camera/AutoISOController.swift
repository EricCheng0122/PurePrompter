import Foundation

struct AutoISOStepResult: Equatable {
    /// Non-nil when hardware ISO should be updated to this value.
    let nextISO: Float?
    /// Non-nil when `antiFlickerOverexposureWarning` should transition to this value.
    let overexposureWarningChange: Bool?
}

/// Pure, hardware-independent 50Hz shutter-priority anti-breathing Auto-ISO controller.
/// Implements EMA error filtering, dual hysteresis deadbands, proportional initial ISO scaling,
/// and the 1% relative ISO floor (Iron Rule #11: fixes permanent deadlock when minISO < 47 on iPhone 17 Pro Max).
struct AutoISOController {
    private(set) var filteredErrorEV: Float = 0.0
    private(set) var isActivelyAdjustingISO: Bool = false

    mutating func reset() {
        filteredErrorEV = 0.0
        isActivelyAdjustingISO = false
    }

    mutating func activate() {
        isActivelyAdjustingISO = true
    }

    /// Computes initial ISO when entering 50Hz shutter priority, scaling proportionally by (oldDuration / newDuration)
    /// to prevent a bright flash when switching from e.g. 1/500s to 1/100s.
    static func computeProportionalInitialISO(
        currentISO: Float,
        oldDurationSec: Double,
        newDurationSec: Double,
        minISO: Float,
        maxISO: Float,
        preferredInitialISO: Float? = nil
    ) -> (safeISO: Float, hitMinFloor: Bool) {
        let scaledISO: Float
        if let preferred = preferredInitialISO, preferred.isFinite && preferred > 0 {
            scaledISO = preferred
        } else {
            let baseISO = currentISO > 0 ? currentISO : min(max(200, minISO), maxISO)
            if oldDurationSec.isFinite && oldDurationSec > 0 && newDurationSec.isFinite && newDurationSec > 0 {
                scaledISO = baseISO * Float(oldDurationSec / newDurationSec)
            } else {
                scaledISO = baseISO
            }
        }
        let safeISO = min(max(scaledISO, minISO), maxISO)
        let hitMinFloor = (scaledISO < minISO * 0.85)
        return (safeISO, hitMinFloor)
    }

    mutating func step(
        exposureTargetOffset: Float,
        exposureBias: Float,
        currentISO: Float,
        minISO: Float,
        maxISO: Float
    ) -> AutoISOStepResult {
        let rawErrorEV = exposureTargetOffset - exposureBias
        filteredErrorEV = filteredErrorEV * 0.65 + rawErrorEV * 0.35

        let safeCurrentISO = max(currentISO, minISO)

        // Bright-light overexposure detection when ISO hits hardware minimum under 1/100s or 1/50s shutter
        let isOverexposed = (safeCurrentISO <= minISO + 2.0) && (filteredErrorEV > 0.35)
        let isCleared = (safeCurrentISO > minISO + 5.0) || (filteredErrorEV < 0.20)
        let warningChange: Bool? = (isOverexposed || isCleared) ? isOverexposed : nil

        if !isActivelyAdjustingISO {
            if abs(filteredErrorEV) < 0.18 {
                return AutoISOStepResult(nextISO: nil, overexposureWarningChange: warningChange)
            }
            isActivelyAdjustingISO = true
        } else if abs(filteredErrorEV) < 0.08 {
            isActivelyAdjustingISO = false
            return AutoISOStepResult(nextISO: nil, overexposureWarningChange: warningChange)
        }

        let absError = abs(filteredErrorEV)
        let maxStepEV: Float = absError > 0.6 ? 0.18 : 0.07
        let gainScale: Float = absError > 0.6 ? 0.30 : 0.20
        let stepEV = min(max(-filteredErrorEV * gainScale, -maxStepEV), maxStepEV)
        let factor = pow(2.0, stepEV)
        let nextISO = min(max(safeCurrentISO * factor, minISO), maxISO)

        // Relative threshold (1% or >= 0.5 ISO) prevents deadlock when currentISO < 47 (iPhone 17 Pro Max minISO ~23-45)
        let minDeltaISO = max(0.5, safeCurrentISO * 0.01)
        guard abs(nextISO - safeCurrentISO) >= minDeltaISO else {
            return AutoISOStepResult(nextISO: nil, overexposureWarningChange: warningChange)
        }

        return AutoISOStepResult(nextISO: nextISO, overexposureWarningChange: warningChange)
    }
}
