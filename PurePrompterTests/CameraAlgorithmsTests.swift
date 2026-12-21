import XCTest
@testable import PurePrompter

final class CameraAlgorithmsTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PurePrompterCameraTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    // MARK: - AutoISOController

    func testAutoISOProportionalInitialScalingAndOverexposureFloor() {
        // Switching from 1/500s to 1/100s (5x longer exposure) -> ISO scales down 5x (500 -> 100)
        let normal = AutoISOController.computeProportionalInitialISO(
            currentISO: 500,
            oldDurationSec: 0.002,
            newDurationSec: 0.010,
            minISO: 34,
            maxISO: 3000
        )
        XCTAssertEqual(normal.safeISO, 100, accuracy: 0.01)
        XCTAssertFalse(normal.hitMinFloor)

        // Switching from 1/1000s to 1/100s at ISO 100 -> scaled 10 < 34 * 0.85 -> hits min floor
        let bright = AutoISOController.computeProportionalInitialISO(
            currentISO: 100,
            oldDurationSec: 0.001,
            newDurationSec: 0.010,
            minISO: 34,
            maxISO: 3000
        )
        XCTAssertEqual(bright.safeISO, 34, accuracy: 0.01)
        XCTAssertTrue(bright.hitMinFloor)
    }

    func testAutoISOLowISORelativeStepPreventsDeadlockBelow47() {
        var controller = AutoISOController()

        // Small error inside deadband (< 0.18 EV) should not trigger ISO change
        let idle = controller.step(
            exposureTargetOffset: 0.10,
            exposureBias: 0.0,
            currentISO: 30,
            minISO: 23,
            maxISO: 3000
        )
        XCTAssertNil(idle.nextISO)

        // Large underexposure (-1.5 EV) at low ISO=30 (< 47) must step upward using 1% relative floor
        let step1 = controller.step(
            exposureTargetOffset: -1.5,
            exposureBias: 0.0,
            currentISO: 30,
            minISO: 23,
            maxISO: 3000
        )
        XCTAssertNotNil(step1.nextISO)
        XCTAssertGreaterThan(step1.nextISO ?? 0, 30.0)
    }

    // MARK: - AudioMeterDSP

    func testAudioMeterDSPFloatAndInt16RMSAndPeak() {
        // Interleaved stereo Float: L = 0.5, R = -0.25
        let floatBuf: [Float] = [0.5, -0.25, 0.5, -0.25, 0.5, -0.25, 0.5, -0.25]
        let left = floatBuf.withUnsafeBufferPointer { ptr in
            AudioMeterDSP.computeChannelRMSAndPeak(floatSamples: ptr.baseAddress!, totalSamples: ptr.count, stride: 2, channelOffset: 0)
        }
        let right = floatBuf.withUnsafeBufferPointer { ptr in
            AudioMeterDSP.computeChannelRMSAndPeak(floatSamples: ptr.baseAddress!, totalSamples: ptr.count, stride: 2, channelOffset: 1)
        }
        XCTAssertNotNil(left)
        XCTAssertNotNil(right)
        XCTAssertEqual(left!.rms, 0.5, accuracy: 0.001)
        XCTAssertEqual(left!.peak, 0.5, accuracy: 0.001)
        XCTAssertEqual(right!.rms, 0.25, accuracy: 0.001)
        XCTAssertEqual(right!.peak, 0.25, accuracy: 0.001)

        // Mono Int16: 16384 / 32768 == 0.5
        let int16Buf: [Int16] = [16384, -16384, 16384, -16384]
        var scratch: [Float] = []
        let mono = int16Buf.withUnsafeBufferPointer { ptr in
            AudioMeterDSP.computeChannelRMSAndPeak(int16Samples: ptr.baseAddress!, totalSamples: ptr.count, stride: 1, channelOffset: 0, scratch: &scratch)
        }
        XCTAssertNotNil(mono)
        XCTAssertEqual(mono!.rms, 0.5, accuracy: 0.001)
        XCTAssertEqual(mono!.peak, 0.5, accuracy: 0.001)
        XCTAssertEqual(scratch.count, 4)
    }

    func testAudioMeterDSPClippingAndPeakHoldDecay() {
        let dsp = AudioMeterDSP(holdDuration: 0.7, decayPerSec: 0.5, clipThresholdDB: -1.5, floorDB: -55.0)

        // Loud signal near 0 dBFS -> clipping and high peak hold
        let loud = dsp.updateLevels(leftRMS: 0.8, leftPeak: 0.95, rightRMS: 0.2, rightPeak: 0.2, isStereo: true, now: 10.0, dt: 0.05)
        XCTAssertTrue(loud.levels.leftClipping)
        XCTAssertFalse(loud.levels.rightClipping)
        XCTAssertTrue(loud.levels.isClipping)
        let peakAtT0 = loud.levels.leftPeak
        XCTAssertGreaterThan(peakAtT0, 0.8)

        // During holdDuration (t = 10.3 < 10.7), peak hold stays pinned
        let held = dsp.updateLevels(leftRMS: 0.0, leftPeak: 0.0, rightRMS: 0.0, rightPeak: 0.0, isStereo: true, now: 10.3, dt: 0.05)
        XCTAssertEqual(held.levels.leftPeak, peakAtT0, accuracy: 0.0001)

        // After holdDuration (t = 11.0 > 10.7), peak decays
        let decayed = dsp.updateLevels(leftRMS: 0.0, leftPeak: 0.0, rightRMS: 0.0, rightPeak: 0.0, isStereo: true, now: 11.0, dt: 0.2)
        XCTAssertLessThan(decayed.levels.leftPeak, peakAtT0)
    }

    // MARK: - ExternalMicSilenceDetector

    func testExternalMicSilenceDetectorStateMachine() {
        var detector = ExternalMicSilenceDetector(windowSize: 8)
        let t0 = Date(timeIntervalSince1970: 1000)

        XCTAssertTrue(detector.updateRoute(isExternal: true, micName: "DJI Mic", now: t0))

        // Silence for 2.6s (>= 2.5s initial threshold) triggers becameNoSignal
        let t1 = t0.addingTimeInterval(2.6)
        let trans1 = detector.evaluate(avgDB: -70, peakDB: -68, segments: 0, alertEnabled: true, isRecording: false, now: t1)
        XCTAssertEqual(trans1, .becameNoSignal)
        XCTAssertEqual(detector.noSignalWarningMicName(alertEnabled: true, now: t1), "DJI Mic")

        // Clear voice recovers immediately
        let t2 = t0.addingTimeInterval(3.0)
        let trans2 = detector.evaluate(avgDB: -22, peakDB: -18, segments: 6, alertEnabled: true, isRecording: false, now: t2)
        XCTAssertEqual(trans2, .recovered)
        XCTAssertNil(detector.noSignalWarningMicName(alertEnabled: true, now: t2))

        // After losing signal again (5.1s standby threshold), disabling alert clears cleanly
        let t3 = t2.addingTimeInterval(5.1)
        XCTAssertEqual(detector.evaluate(avgDB: -70, peakDB: -68, segments: 0, alertEnabled: true, isRecording: false, now: t3), .becameNoSignal)
        let t4 = t3.addingTimeInterval(0.1)
        XCTAssertEqual(detector.evaluate(avgDB: -70, peakDB: -68, segments: 0, alertEnabled: false, isRecording: false, now: t4), .disabledCleared)
    }

    // MARK: - LevelMotionProcessor

    func testLevelMotionProcessorHysteresisAndLockedJitterSuppression() {
        var proc = LevelMotionProcessor()

        // Upright portrait: g = (0, -1, 0) -> 0 deg roll & pitch, immediately locks both axes
        let initOut = proc.processGravity(gx: 0.0, gy: -1.0, gz: 0.0)
        XCTAssertEqual(initOut.state.mode, .horizon)
        XCTAssertTrue(initOut.state.isRollLevel)
        XCTAssertTrue(initOut.state.isPitchLevel)
        XCTAssertTrue(initOut.state.isDualAxisLevel)
        XCTAssertTrue(initOut.shouldPublish)
        XCTAssertTrue(initOut.didTriggerNewLock)

        // Tiny micro-jitter (0.5 deg roll, within 1.8 deg exit hysteresis) must remain locked and NOT publish
        let radSmall = 0.5 * Double.pi / 180.0
        let jitterOut = proc.processGravity(gx: sin(radSmall), gy: -cos(radSmall), gz: 0.0)
        XCTAssertTrue(jitterOut.state.isRollLevel)
        XCTAssertFalse(jitterOut.shouldPublish)
        XCTAssertFalse(jitterOut.didTriggerNewLock)

        // Large tilt (15 deg roll) repeated until EMA crosses 1.8 deg unlocks roll
        let radLarge = 15.0 * Double.pi / 180.0
        var lastOut = jitterOut
        for _ in 0..<6 {
            lastOut = proc.processGravity(gx: sin(radLarge), gy: -cos(radLarge), gz: 0.0)
        }
        XCTAssertFalse(lastOut.state.isRollLevel)
        XCTAssertGreaterThan(lastOut.state.rollDegrees, 1.8)

        // Overhead flat mode: g = (0, 0, -1)
        proc.resetFilter(isActive: true)
        let flatOut = proc.processGravity(gx: 0.0, gy: 0.0, gz: -1.0)
        XCTAssertEqual(flatOut.state.mode, .flatSurface)
        XCTAssertTrue(flatOut.state.isFlatLocked)
        XCTAssertTrue(flatOut.state.isDualAxisLevel)
    }

    // MARK: - PendingRecordingStore

    func testPendingRecordingStoreScansValidClipsExcludesActiveAndCleansStubs() throws {
        let store = PendingRecordingStore(directoryOverride: tempDir)

        let validURL = tempDir.appendingPathComponent("valid.mov")
        let activeURL = tempDir.appendingPathComponent("active.mov")
        let stubURL = tempDir.appendingPathComponent("stub.mov")
        let otherURL = tempDir.appendingPathComponent("notes.txt")

        try Data(repeating: 0x01, count: 64 * 1024).write(to: validURL)
        try Data(repeating: 0x02, count: 64 * 1024).write(to: activeURL)
        try Data(repeating: 0x03, count: 1024).write(to: stubURL) // < 32KB stub
        try Data("ignore".utf8).write(to: otherURL)

        let found = store.scanClipsSynchronously(excludingActiveURL: activeURL)

        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.url.lastPathComponent, "valid.mov")
        XCTAssertEqual(found.first?.fileSizeBytes, 64 * 1024)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stubURL.path), "Stub < 32KB should be cleaned up")
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeURL.path), "Active recording must remain untouched")
    }

    // MARK: - CaptureAssetWriterPipeline Helpers

    func testCaptureAssetWriterPipelineAdaptiveAudioBitrateAndErrorDescription() {
        XCTAssertEqual(CaptureAssetWriterPipeline.adaptiveAudioBitrate(sampleRate: 16_000, channels: 1), 64_000)
        XCTAssertEqual(CaptureAssetWriterPipeline.adaptiveAudioBitrate(sampleRate: 24_000, channels: 1), 96_000)
        XCTAssertEqual(CaptureAssetWriterPipeline.adaptiveAudioBitrate(sampleRate: 48_000, channels: 1), 128_000)
        XCTAssertEqual(CaptureAssetWriterPipeline.adaptiveAudioBitrate(sampleRate: 48_000, channels: 2), 192_000)

        XCTAssertEqual(CaptureAssetWriterPipeline.describeWriterError(nil), "unknown")

        let underlying = NSError(domain: NSOSStatusErrorDomain, code: -17691, userInfo: nil)
        let top = NSError(
            domain: "AVFoundationErrorDomain",
            code: -11800,
            userInfo: [
                NSLocalizedDescriptionKey: "Cannot Encode",
                NSUnderlyingErrorKey: underlying
            ]
        )
        let desc = CaptureAssetWriterPipeline.describeWriterError(top)
        XCTAssertTrue(desc.contains("-11800"))
        XCTAssertTrue(desc.contains("-17691"))
    }
}
