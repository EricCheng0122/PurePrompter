import XCTest
import AVFoundation
@testable import PurePrompter

final class CameraSettingsTests: XCTestCase {
    private var suiteName: String!
    private var testDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.pureprompter.cameraSettingsTests.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        super.tearDown()
    }

    func testNumericBoundaryClampingOnSetAndReload() {
        let settings = CameraSettings(defaults: testDefaults)

        settings.exposureBias = 5.0
        XCTAssertEqual(settings.exposureBias, 2.0, accuracy: 0.0001)
        settings.exposureBias = -9.0
        XCTAssertEqual(settings.exposureBias, -2.0, accuracy: 0.0001)

        settings.wbKelvin = 12000
        XCTAssertEqual(settings.wbKelvin, 7500, accuracy: 0.001)
        settings.wbKelvin = 1000
        XCTAssertEqual(settings.wbKelvin, 3000, accuracy: 0.001)

        settings.wbTint = 120
        XCTAssertEqual(settings.wbTint, 50, accuracy: 0.001)
        settings.wbTint = -120
        XCTAssertEqual(settings.wbTint, -50, accuracy: 0.001)

        settings.fontSize = 99
        XCTAssertEqual(settings.fontSize, 46, accuracy: 0.001)
        settings.fontSize = 5
        XCTAssertEqual(settings.fontSize, 18, accuracy: 0.001)

        settings.overlayOpacity = 2.5
        XCTAssertEqual(settings.overlayOpacity, 1.0, accuracy: 0.001)
        settings.overlayOpacity = -0.5
        XCTAssertEqual(settings.overlayOpacity, 0.0, accuracy: 0.001)

        settings.prompterOffsetY = -40
        XCTAssertEqual(settings.prompterOffsetY, 0.0, accuracy: 0.001)

        // Verify out-of-range raw UserDefaults values are clamped during init
        testDefaults.set(Float(9999.0), forKey: "pp_wbKelvin")
        testDefaults.set(Double(99.0), forKey: "pp_fontSize")
        let reloaded = CameraSettings(defaults: testDefaults)
        XCTAssertEqual(reloaded.wbKelvin, 7500.0, accuracy: 0.001)
        XCTAssertEqual(reloaded.fontSize, 46.0, accuracy: 0.001)
    }

    func testAntiFlickerShutterDenominatorAndBitrateCalculations() {
        XCTAssertEqual(VideoFrameRate.fps60.antiFlickerShutterDenominator, 100)
        XCTAssertEqual(VideoFrameRate.fps50.antiFlickerShutterDenominator, 100)
        XCTAssertEqual(VideoFrameRate.fhd1080p60.antiFlickerShutterDenominator, 100)
        XCTAssertEqual(VideoFrameRate.fps30.antiFlickerShutterDenominator, 50)
        XCTAssertEqual(VideoFrameRate.fps25.antiFlickerShutterDenominator, 50)

        XCTAssertEqual(VideoBitratePreset.cinema.targetBitRateBps(for: .fps60), 88_000_000)
        XCTAssertEqual(VideoBitratePreset.high.targetBitRateBps(for: .fps60), 65_000_000)
        XCTAssertEqual(VideoBitratePreset.standard.targetBitRateBps(for: .fps60), 45_000_000)
        XCTAssertEqual(VideoBitratePreset.standard.targetBitRateBps(for: .fps30), 22_500_000)
        XCTAssertEqual(VideoBitratePreset.cinema.targetBitRateBps(for: .fhd1080p60), 35_000_000)
        XCTAssertEqual(VideoBitratePreset.high.mbpsLabel(for: .fps60), "65M")
        XCTAssertGreaterThan(VideoBitratePreset.cinema.estimatedMBPerMinute(for: .fps60), 600.0)
    }

    func testSnapshotWithExposureBiasPreservesOtherFields() {
        let settings = CameraSettings(defaults: testDefaults)
        settings.selectedLens = .rearTelephoto
        settings.frameRate = .fps25
        settings.wbKelvin = 5600
        settings.exposureBias = 0.0

        let snap = settings.snapshot()
        let updated = snap.withExposureBias(1.25)

        XCTAssertEqual(updated.exposureBias, 1.25, accuracy: 0.0001)
        XCTAssertEqual(updated.selectedLens, .rearTelephoto)
        XCTAssertEqual(updated.frameRate, .fps25)
        XCTAssertEqual(updated.wbKelvin, 5600, accuracy: 0.001)
    }

    func testResolvedStabilizationModeMatchesPreviewAndRecordingPolicyMatrix() {
        // Front camera: off vs standard
        XCTAssertEqual(
            CaptureSessionConfigurator.resolvedStabilizationMode(
                isFrontCamera: true,
                frontVideoStabilization: false,
                rearStabilization: .cinematicExtended,
                supportsCinematicExtended: true,
                supportsCinematic: true
            ),
            .off
        )
        XCTAssertEqual(
            CaptureSessionConfigurator.resolvedStabilizationMode(
                isFrontCamera: true,
                frontVideoStabilization: true,
                rearStabilization: .off,
                supportsCinematicExtended: true,
                supportsCinematic: true
            ),
            .standard
        )

        // Rear camera: off / standard / cinematicExtended (with graceful hardware fallback)
        XCTAssertEqual(
            CaptureSessionConfigurator.resolvedStabilizationMode(
                isFrontCamera: false,
                frontVideoStabilization: true,
                rearStabilization: .off,
                supportsCinematicExtended: true,
                supportsCinematic: true
            ),
            .off
        )
        XCTAssertEqual(
            CaptureSessionConfigurator.resolvedStabilizationMode(
                isFrontCamera: false,
                frontVideoStabilization: false,
                rearStabilization: .standard,
                supportsCinematicExtended: true,
                supportsCinematic: true
            ),
            .standard
        )
        XCTAssertEqual(
            CaptureSessionConfigurator.resolvedStabilizationMode(
                isFrontCamera: false,
                frontVideoStabilization: false,
                rearStabilization: .cinematicExtended,
                supportsCinematicExtended: true,
                supportsCinematic: true
            ),
            .cinematicExtended
        )
        XCTAssertEqual(
            CaptureSessionConfigurator.resolvedStabilizationMode(
                isFrontCamera: false,
                frontVideoStabilization: false,
                rearStabilization: .cinematicExtended,
                supportsCinematicExtended: false,
                supportsCinematic: true
            ),
            .cinematic
        )
        XCTAssertEqual(
            CaptureSessionConfigurator.resolvedStabilizationMode(
                isFrontCamera: false,
                frontVideoStabilization: false,
                rearStabilization: .cinematicExtended,
                supportsCinematicExtended: false,
                supportsCinematic: false
            ),
            .standard
        )
    }
}
