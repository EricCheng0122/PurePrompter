import XCTest
@testable import PurePrompter

final class RecordingDiagnosticsTests: XCTestCase {
    private struct FixedClock: Clock {
        func now() -> Date { Date(timeIntervalSince1970: 1_700_000_000) }
        func monotonicNow() -> CFAbsoluteTime { 123.45 }
    }

    func testDiagnosticsRecordsTechnicalSummaryAndExportsPrivacySafeJSONAndText() throws {
        let service = RecordingDiagnosticsService(clock: FixedClock(), subscribeToMetricKit: false)

        service.recordAudioRouteEvent("USB-C DJI Mic connected")
        service.beginRecordingTrace(
            lens: "前置",
            resolutionLabel: "4K 60",
            requestedFPS: 60,
            actualFPS: 60,
            targetBitrateBps: 65_000_000,
            thermalState: .nominal
        )

        let writerResult = WriterFinishResult(
            outputURL: URL(fileURLWithPath: "/tmp/test.mov"),
            isPlayable: true,
            wasInterrupted: false,
            errorDescription: nil,
            mediaDuration: 12.34,
            writerTier: .customHEVC,
            firstFrameWaitSeconds: 0.045,
            sessionStartPTSSeconds: 100.0,
            lastVideoEndPTSSeconds: 112.34,
            lastAudioEndPTSSeconds: 112.34,
            hasAudioTrack: true,
            droppedVideoFrames: 1,
            droppedAudioBuffers: 0,
            audioSampleRate: 48_000,
            audioChannels: 2
        )
        service.finishRecordingTrace(result: writerResult, stopReason: "user_stop", thermalState: .fair)
        service.recordPhotoSaveResult(durationSeconds: 0.32, errorCategory: nil)

        let summary = try XCTUnwrap(service.lastSummary)
        XCTAssertEqual(summary.lens, "前置")
        XCTAssertEqual(summary.writerTier, "customHEVC")
        XCTAssertEqual(summary.firstFrameWaitMs, 45)
        XCTAssertEqual(summary.mediaDurationSeconds ?? 0, 12.34, accuracy: 0.001)
        XCTAssertEqual(summary.droppedVideoFrames, 1)
        XCTAssertEqual(summary.photoSaveDurationMs, 320)
        XCTAssertEqual(summary.photoSaveErrorCategory, "none")
        XCTAssertEqual(summary.peakThermalState, "fair")

        let text = service.exportSummaryText()
        XCTAssertTrue(text.contains("customHEVC"))
        XCTAssertTrue(text.contains("48000Hz 2ch"))
        XCTAssertTrue(text.contains("320ms"))

        let jsonURL = try service.exportSummaryJSONFileURL()
        defer { try? FileManager.default.removeItem(at: jsonURL) }
        let jsonData = try Data(contentsOf: jsonURL)
        let decoded = try JSONDecoder().decode(LastRecordingDiagnosticSummary.self, from: jsonData)
        XCTAssertEqual(decoded, summary)

        // Verify JSON contains strictly technical keys (no script/transcript/photo payload keys)
        let jsonObj = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        XCTAssertNil(jsonObj["script"])
        XCTAssertNil(jsonObj["transcript"])
        XCTAssertNil(jsonObj["photo"])
    }

    func testExportSummaryWorksEvenWithoutPriorRecording() throws {
        let service = RecordingDiagnosticsService(clock: FixedClock(), subscribeToMetricKit: false)
        XCTAssertNil(service.lastSummary)

        let text = service.exportSummaryText()
        XCTAssertTrue(text.contains("暂无录制记录"))

        let url = try service.exportSummaryJSONFileURL()
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testLowStorageFlagPassedIntoBeginTraceIsPreservedAndDoesNotMutateCompletedTrace() throws {
        let service = RecordingDiagnosticsService(clock: FixedClock(), subscribeToMetricKit: false)

        // Take 1 finishes cleanly with lowStorageTriggered = false
        let rec1 = service.beginRecordingTrace(
            recordingID: 1,
            lens: "front",
            resolutionLabel: "4K 60P SDR",
            requestedFPS: 60,
            actualFPS: 60,
            targetBitrateBps: 65_000_000,
            thermalState: .nominal,
            lowStorageTriggered: false
        )
        let res1 = WriterFinishResult(
            outputURL: URL(fileURLWithPath: "/tmp/rec1.mov"),
            isPlayable: true,
            wasInterrupted: false,
            errorDescription: nil,
            mediaDuration: 8.0,
            writerTier: .customHEVC
        )
        service.finishRecordingTrace(recordingID: rec1, result: res1, stopReason: "userStopped", thermalState: .nominal)

        // Simulated pre-record hard block (<500MB) after rec1 ended must NOT mutate rec1's completed summary
        service.recordLowStorageTriggered(forRecordingID: nil)
        XCTAssertEqual(service.lastSummary?.recordingID, 1)
        XCTAssertEqual(service.lastSummary?.lowStorageTriggered, false)

        // Take 2 starts under <1GB warning: flag passed into beginRecordingTrace must persist
        let rec2 = service.beginRecordingTrace(
            recordingID: 2,
            lens: "rear_1x",
            resolutionLabel: "4K 30P SDR",
            requestedFPS: 30,
            actualFPS: 30,
            targetBitrateBps: 32_500_000,
            thermalState: .nominal,
            lowStorageTriggered: true
        )
        XCTAssertEqual(rec2, 2)
        XCTAssertEqual(service.lastSummary?.lowStorageTriggered, true)
    }

    func testStalePhotoSaveAndStaleFinishFromTakeADoNotOverwriteTakeBSummary() throws {
        let service = RecordingDiagnosticsService(clock: FixedClock(), subscribeToMetricKit: false)

        // Take A starts & finishes
        service.beginRecordingTrace(
            recordingID: 10,
            lens: "front",
            resolutionLabel: "4K 60P SDR",
            requestedFPS: 60,
            actualFPS: 60,
            targetBitrateBps: 65_000_000,
            thermalState: .nominal
        )
        let resultA = WriterFinishResult(
            outputURL: URL(fileURLWithPath: "/tmp/a.mov"),
            isPlayable: true,
            wasInterrupted: false,
            errorDescription: nil,
            mediaDuration: 45.0,
            writerTier: .customHEVC
        )
        service.finishRecordingTrace(recordingID: 10, result: resultA, stopReason: "userStopped", thermalState: .nominal)

        // Take B starts & finishes before Take A's Photos save completes
        service.beginRecordingTrace(
            recordingID: 11,
            lens: "rear_1x",
            resolutionLabel: "4K 30P SDR",
            requestedFPS: 30,
            actualFPS: 30,
            targetBitrateBps: 32_500_000,
            thermalState: .fair
        )
        let resultB = WriterFinishResult(
            outputURL: URL(fileURLWithPath: "/tmp/b.mov"),
            isPlayable: true,
            wasInterrupted: false,
            errorDescription: nil,
            mediaDuration: 6.0,
            writerTier: .customHEVC
        )
        service.finishRecordingTrace(recordingID: 11, result: resultB, stopReason: "userStopped", thermalState: .fair)
        service.recordPhotoSaveResult(recordingID: 11, durationSeconds: 0.20, errorCategory: nil)

        // Stale Take A save callback & stale finish arrive late -> MUST be ignored!
        service.recordPhotoSaveResult(recordingID: 10, durationSeconds: 3.50, errorCategory: "photosPerformChangesError")
        service.finishRecordingTrace(recordingID: 10, result: resultA, stopReason: "stale", thermalState: .critical)

        let summary = try XCTUnwrap(service.lastSummary)
        XCTAssertEqual(summary.recordingID, 11)
        XCTAssertEqual(summary.lens, "rear_1x")
        XCTAssertEqual(summary.mediaDurationSeconds ?? 0, 6.0, accuracy: 0.001)
        XCTAssertEqual(summary.photoSaveDurationMs, 200)
        XCTAssertEqual(summary.photoSaveErrorCategory, "none")
        XCTAssertEqual(summary.peakThermalState, "fair")
    }
}
