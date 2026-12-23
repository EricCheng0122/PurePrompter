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
}
