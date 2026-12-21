import XCTest
@testable import PurePrompter

final class CameraLayoutHelpersTests: XCTestCase {
    // MARK: - LevelHUDLayoutCalculator

    func testLevelHUDOffsetWhenPrompterHiddenIsZero() {
        let input = LevelHUDLayoutCalculator.Input(
            screenHeight: 956,
            safeTop: 59,
            safeBottom: 34,
            isPrompterVisible: false,
            prompterOffsetY: 0,
            prompterTotalHeight: 300,
            isRecording: false,
            hasLastClip: false
        )
        XCTAssertEqual(LevelHUDLayoutCalculator.computeOffsetY(input), 0, accuracy: 0.001)
    }

    func testLevelHUDOffsetAvoidsTopAndLowerPrompterPositions() {
        // Prompter at default top position -> HUD shifts downward within [40, screenH * 0.28]
        let topInput = LevelHUDLayoutCalculator.Input(
            screenHeight: 956,
            safeTop: 59,
            safeBottom: 34,
            isPrompterVisible: true,
            prompterOffsetY: 0,
            prompterTotalHeight: 300,
            isRecording: false,
            hasLastClip: false
        )
        let downOffset = LevelHUDLayoutCalculator.computeOffsetY(topInput)
        XCTAssertGreaterThanOrEqual(downOffset, LevelHUDLayoutCalculator.Constants.lowerMinOffsetY)
        XCTAssertLessThanOrEqual(downOffset, 956 * LevelHUDLayoutCalculator.Constants.maxVerticalOffsetRatio)

        // Prompter dragged below threshold (> 140pt) -> HUD shifts upward within [-screenH * 0.28, -36]
        let draggedInput = LevelHUDLayoutCalculator.Input(
            screenHeight: 956,
            safeTop: 59,
            safeBottom: 34,
            isPrompterVisible: true,
            prompterOffsetY: 220,
            prompterTotalHeight: 300,
            isRecording: false,
            hasLastClip: false
        )
        let upOffset = LevelHUDLayoutCalculator.computeOffsetY(draggedInput)
        XCTAssertLessThanOrEqual(upOffset, LevelHUDLayoutCalculator.Constants.upperMaxOffsetY)
        XCTAssertGreaterThanOrEqual(upOffset, -956 * LevelHUDLayoutCalculator.Constants.maxVerticalOffsetRatio)
    }

    func testComputeMaxPrompterOffsetY() {
        let maxOffset = LevelHUDLayoutCalculator.computeMaxPrompterOffsetY(
            screenHeight: 956,
            safeTop: 59,
            safeBottom: 34,
            prompterHeight: 240
        )
        XCTAssertEqual(maxOffset, 407, accuracy: 0.001)

        // Tiny screen clamps cleanly to 0
        let tiny = LevelHUDLayoutCalculator.computeMaxPrompterOffsetY(
            screenHeight: 300,
            safeTop: 59,
            safeBottom: 34,
            prompterHeight: 240
        )
        XCTAssertEqual(tiny, 0, accuracy: 0.001)
    }

    // MARK: - TimecodeFormatter

    func testTimecodeFormatterClipDuration() {
        XCTAssertEqual(TimecodeFormatter.formatClipDuration(-5), "00:00")
        XCTAssertEqual(TimecodeFormatter.formatClipDuration(.nan), "00:00")
        XCTAssertEqual(TimecodeFormatter.formatClipDuration(.infinity), "00:00")
        XCTAssertEqual(TimecodeFormatter.formatClipDuration(0), "00:00")
        XCTAssertEqual(TimecodeFormatter.formatClipDuration(65.9), "01:05")
        XCTAssertEqual(TimecodeFormatter.formatClipDuration(3600), "60:00")
    }

    func testTimecodeFormatterRemainingMinutes() {
        XCTAssertEqual(TimecodeFormatter.formatRemainingMinutes(-10), "剩 0m")
        XCTAssertEqual(TimecodeFormatter.formatRemainingMinutes(45), "剩 45m")
        XCTAssertEqual(TimecodeFormatter.formatRemainingMinutes(60), "剩 1h")
        XCTAssertEqual(TimecodeFormatter.formatRemainingMinutes(135), "剩 2h15m")
    }

    func testTimecodeFormatterPreciseTime() {
        XCTAssertEqual(TimecodeFormatter.formatPreciseTime(-1.0), "00:00.0")
        XCTAssertEqual(TimecodeFormatter.formatPreciseTime(.nan), "00:00.0")
        XCTAssertEqual(TimecodeFormatter.formatPreciseTime(0.0), "00:00.0")
        XCTAssertEqual(TimecodeFormatter.formatPreciseTime(72.49), "01:12.4")
    }

    // MARK: - CameraPreviewLayout (Iron Rule #11)

    func testCameraPreviewBottomExclusionHonorsIronRule11Guardrails() {
        // Recording mode >= 136pt
        let recording = CameraPreviewLayout.computeBottomExclusion(
            isRecording: true,
            hasLastClip: true,
            showSettingsPanel: false
        )
        XCTAssertGreaterThanOrEqual(recording, 136.0)
        XCTAssertEqual(recording, CameraPreviewLayout.minRecordingBottomExclusion, accuracy: 0.001)

        // Standby modes >= 184pt
        let standbyNoClip = CameraPreviewLayout.computeBottomExclusion(
            isRecording: false,
            hasLastClip: false,
            showSettingsPanel: false
        )
        XCTAssertGreaterThanOrEqual(standbyNoClip, 184.0)

        let standbyWithClip = CameraPreviewLayout.computeBottomExclusion(
            isRecording: false,
            hasLastClip: true,
            showSettingsPanel: false
        )
        XCTAssertGreaterThanOrEqual(standbyWithClip, 184.0)
        XCTAssertGreaterThan(standbyWithClip, standbyNoClip)

        let standbySettings = CameraPreviewLayout.computeBottomExclusion(
            isRecording: false,
            hasLastClip: false,
            showSettingsPanel: true
        )
        XCTAssertGreaterThanOrEqual(standbySettings, 184.0)
        XCTAssertGreaterThan(standbySettings, standbyWithClip)
    }

    // MARK: - CameraLevelHUDView.smartVisibilityOpacity

    func testLevelHUDSmartVisibilityOpacityBoundaries() {
        var state = LevelHUDState()
        state.isActive = true
        state.mode = .horizon
        state.filteredRollDeg = 5.0

        // Disabled or inactive -> 0.0
        XCTAssertEqual(CameraLevelHUDView.smartVisibilityOpacity(for: state, isEnabled: false, isRecording: false), 0.0, accuracy: 0.0001)
        var inactive = state
        inactive.isActive = false
        XCTAssertEqual(CameraLevelHUDView.smartVisibilityOpacity(for: inactive, isEnabled: true, isRecording: false), 0.0, accuracy: 0.0001)

        // Normal standby vs recording ghost opacity
        XCTAssertEqual(CameraLevelHUDView.smartVisibilityOpacity(for: state, isEnabled: true, isRecording: false), 1.0, accuracy: 0.0001)
        XCTAssertEqual(CameraLevelHUDView.smartVisibilityOpacity(for: state, isEnabled: true, isRecording: true), 0.28, accuracy: 0.0001)

        // Fade zone (16 deg is midpoint between 14 and 18 -> 0.5x base opacity)
        state.filteredRollDeg = 16.0
        XCTAssertEqual(CameraLevelHUDView.smartVisibilityOpacity(for: state, isEnabled: true, isRecording: false), 0.5, accuracy: 0.0001)
        XCTAssertEqual(CameraLevelHUDView.smartVisibilityOpacity(for: state, isEnabled: true, isRecording: true), 0.14, accuracy: 0.0001)

        // Beyond +/- 18 deg -> completely hidden
        state.filteredRollDeg = -20.0
        XCTAssertEqual(CameraLevelHUDView.smartVisibilityOpacity(for: state, isEnabled: true, isRecording: false), 0.0, accuracy: 0.0001)

        // Flat surface mode ignores filteredRollDeg > 18 deg
        state.mode = .flatSurface
        XCTAssertEqual(CameraLevelHUDView.smartVisibilityOpacity(for: state, isEnabled: true, isRecording: false), 1.0, accuracy: 0.0001)
        XCTAssertEqual(CameraLevelHUDView.smartVisibilityOpacity(for: state, isEnabled: true, isRecording: true), 0.28, accuracy: 0.0001)
    }
}
