import CoreGraphics
import Foundation

/// Pure layout & avoidance geometry calculator for the dual-axis spirit level HUD and teleprompter.
/// Extracted as `internal` so unit tests can verify boundary clamping without UIKit/SwiftUI hosting.
struct LevelHUDLayoutCalculator {
    struct Input: Equatable {
        let screenHeight: CGFloat
        let safeTop: CGFloat
        let safeBottom: CGFloat
        let isPrompterVisible: Bool
        let prompterOffsetY: CGFloat
        let prompterTotalHeight: CGFloat
        let isRecording: Bool
        let hasLastClip: Bool
    }

    enum Constants {
        static let topBarHeight: CGFloat = 32
        static let topBarEstimate: CGFloat = 36
        static let lowerHalfOffsetThreshold: CGFloat = 140
        static let upperClearBaseOffset: CGFloat = 38
        static let maxVerticalOffsetRatio: CGFloat = 0.28
        static let upperMaxOffsetY: CGFloat = -36
        static let lowerMinOffsetY: CGFloat = 40
        static let prompterBottomGap: CGFloat = 10
        static let minFreeSpan: CGFloat = 64
        static let recordingBottomReserved: CGFloat = 138
        static let standbyWithClipBottomReserved: CGFloat = 234
        static let standbyNoClipBottomReserved: CGFloat = 180
        static let prompterBottomDockReserve: CGFloat = 180
    }

    /// Computes vertical offset from screen center so the spirit level HUD cleanly avoids the teleprompter & bottom dock.
    static func computeOffsetY(_ input: Input) -> CGFloat {
        guard input.isPrompterVisible else { return 0 }
        let screenH = max(1, input.screenHeight)
        let userOffsetY = input.prompterOffsetY

        if userOffsetY > Constants.lowerHalfOffsetThreshold {
            let clearTopCenter = input.safeTop + Constants.upperClearBaseOffset + (userOffsetY * 0.5)
            let raw = clearTopCenter - (screenH * 0.5)
            return min(max(raw, -screenH * Constants.maxVerticalOffsetRatio), Constants.upperMaxOffsetY)
        }

        let topOccupiedEnd = input.safeTop
            + Constants.topBarEstimate
            + userOffsetY
            + input.prompterTotalHeight
            + Constants.prompterBottomGap
        let bottomExtra: CGFloat = input.isRecording
            ? Constants.recordingBottomReserved
            : (input.hasLastClip ? Constants.standbyWithClipBottomReserved : Constants.standbyNoClipBottomReserved)
        let bottomReserved = input.safeBottom + bottomExtra
        let freeBottom = max(topOccupiedEnd + Constants.minFreeSpan, screenH - bottomReserved)
        let targetCenterY = (topOccupiedEnd + freeBottom) * 0.5
        let rawOffset = targetCenterY - (screenH * 0.5)
        return min(max(rawOffset, Constants.lowerMinOffsetY), screenH * Constants.maxVerticalOffsetRatio)
    }

    /// Computes maximum vertical drag offset for the teleprompter overlay.
    static func computeMaxPrompterOffsetY(
        screenHeight: CGFloat,
        safeTop: CGFloat,
        safeBottom: CGFloat,
        prompterHeight: CGFloat
    ) -> CGFloat {
        max(
            0,
            screenHeight
                - safeTop
                - safeBottom
                - Constants.topBarEstimate
                - prompterHeight
                - Constants.prompterBottomDockReserve
        )
    }
}

/// Pure time formatting helpers shared across MainCameraView, telemetry badges, and LastClipPlayerView.
enum TimecodeFormatter {
    /// Formats a clip duration as `MM:SS` (clamped at 0).
    static func formatClipDuration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite else { return "00:00" }
        let total = max(0, Int(seconds.rounded(.down)))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    /// Formats remaining recording storage minutes as `剩 Xm`, `剩 Xh`, or `剩 XhYm`.
    static func formatRemainingMinutes(_ minutes: Int) -> String {
        let clamped = max(0, minutes)
        if clamped >= 60 {
            let h = clamped / 60
            let m = clamped % 60
            return m == 0 ? "剩 \(h)h" : "剩 \(h)h\(m)m"
        }
        return "剩 \(clamped)m"
    }

    /// Formats a playback timestamp with 0.1s precision (`MM:SS.d`).
    static func formatPreciseTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00.0" }
        let totalTenths = Int((seconds * 10.0).rounded(.down))
        let tenths = totalTenths % 10
        let totalSeconds = totalTenths / 10
        let mins = totalSeconds / 60
        let secs = totalSeconds % 60
        return String(format: "%02d:%02d.%d", mins, secs, tenths)
    }
}

/// True 9:16 viewfinder frame calculator (UI-01).
/// Positions the 9:16 recorded frame cleanly below the 28pt Liquid Glass top bar on 19.55:9 screens (e.g. iPhone 17 Pro Max)
/// so top status pills never sit across the actor's forehead and the 12pt-rounded Tally border wraps the exact recorded frame,
/// while degrading gracefully to centered/full height on shorter 16:9 screens.
struct CameraViewfinderGeometry: Equatable {
    let width: CGFloat
    let height: CGFloat
    let topOffset: CGFloat
    let cornerRadius: CGFloat

    static func compute(
        screenSize: CGSize,
        safeTop: CGFloat,
        safeBottom: CGFloat
    ) -> CameraViewfinderGeometry {
        let screenW = max(1, screenSize.width)
        let screenH = max(1, screenSize.height)

        let rawHeight = screenW * (16.0 / 9.0)
        let frameW: CGFloat
        let frameH: CGFloat
        if rawHeight <= screenH {
            frameW = screenW
            frameH = rawHeight
        } else {
            frameH = screenH
            frameW = screenH * (9.0 / 16.0)
        }

        // Sit cleanly 4pt below the top status bar (`safeTop + 4 + 30 + 4 = safeTop + 38`) when vertical letterbox space permits
        let desiredTop = safeTop + 38.0
        let maxTopWithoutClipping = max(0, screenH - frameH)
        let topY = min(desiredTop, maxTopWithoutClipping)
        let hasLetterboxMargins = (screenH - frameH) >= 24.0

        return CameraViewfinderGeometry(
            width: frameW,
            height: frameH,
            topOffset: topY,
            cornerRadius: hasLetterboxMargins ? 12.0 : 0.0
        )
    }
}

/// Focus exclusion zone policy for `CameraPreviewView`.
/// Strictly honors Iron Rule #11 guardrails: standby >= 184pt, recording >= 136pt.
enum CameraPreviewLayout {
    static let topExclusionOffset: CGFloat = 48.0
    static let minStandbyBottomExclusion: CGFloat = 184.0
    static let standbyWithReviewPillBottomExclusion: CGFloat = 234.0
    static let minRecordingBottomExclusion: CGFloat = 136.0
    static let settingsSheetBottomExclusion: CGFloat = 340.0

    static func computeBottomExclusion(
        isRecording: Bool,
        hasLastClip: Bool,
        showSettingsPanel: Bool
    ) -> CGFloat {
        if isRecording {
            return minRecordingBottomExclusion
        }
        if showSettingsPanel {
            return max(minStandbyBottomExclusion, settingsSheetBottomExclusion)
        }
        return hasLastClip
            ? max(minStandbyBottomExclusion, standbyWithReviewPillBottomExclusion)
            : minStandbyBottomExclusion
    }
}
