import XCTest
import AVFoundation
import CoreMedia
import CoreVideo
@testable import PurePrompter

final class CaptureAssetWriterPipelineTests: XCTestCase {
    private final class MockClock: Clock, @unchecked Sendable {
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        var currentMonotonic: CFAbsoluteTime = 100.0
        func now() -> Date { currentNow }
        func monotonicNow() -> CFAbsoluteTime { currentMonotonic }
    }

    private final class MockWriterInput: AssetWriterInputHandle {
        let mediaType: AVMediaType
        var isReadyForMoreMediaData: Bool = true
        var expectsMediaDataInRealTime: Bool = true
        var appendResults: [Bool] = []
        var appendedCount: Int = 0
        var markedFinished: Bool = false
        weak var ownerWriter: MockWriterHandle?
        var failWriterOnFalseAppend: Bool = false

        init(mediaType: AVMediaType) {
            self.mediaType = mediaType
        }

        func append(_ sampleBuffer: CMSampleBuffer) -> Bool {
            appendedCount += 1
            let ok = appendResults.isEmpty ? true : appendResults.removeFirst()
            if !ok && failWriterOnFalseAppend {
                ownerWriter?.status = .failed
                ownerWriter?.error = NSError(domain: "MockWriter", code: -11800, userInfo: [NSLocalizedDescriptionKey: "Mock append failed"])
            }
            return ok
        }

        func markAsFinished() {
            markedFinished = true
        }
    }

    private final class MockWriterHandle: AssetWriterHandle {
        var status: AVAssetWriter.Status = .unknown
        var error: Error?
        var movieFragmentInterval: CMTime = .invalid
        var shouldFailStartWriting: Bool = false
        var finishDelaySeconds: TimeInterval = 0
        var finishWritingCallCount: Int = 0
        var startedSessionPTS: CMTime?
        var endedSessionPTS: CMTime?
        var addedInputs: [MockWriterInput] = []

        func canApply(outputSettings: [String: Any]?, forMediaType mediaType: AVMediaType) -> Bool {
            true
        }

        func canAdd(_ input: AssetWriterInputHandle) -> Bool {
            true
        }

        func add(_ input: AssetWriterInputHandle) {
            if let mockInput = input as? MockWriterInput {
                mockInput.ownerWriter = self
                addedInputs.append(mockInput)
            }
        }

        func startWriting() -> Bool {
            if shouldFailStartWriting {
                status = .failed
                error = NSError(domain: "MockWriter", code: -11822, userInfo: [NSLocalizedDescriptionKey: "Tier 1 rejected"])
                return false
            }
            status = .writing
            return true
        }

        func startSession(atSourceTime startTime: CMTime) {
            startedSessionPTS = startTime
        }

        func endSession(atSourceTime endTime: CMTime) {
            endedSessionPTS = endTime
        }

        func finishWriting(completionHandler handler: @escaping @Sendable () -> Void) {
            finishWritingCallCount += 1
            let complete = {
                if self.status == .writing {
                    self.status = .completed
                }
                handler()
            }
            if finishDelaySeconds > 0 {
                DispatchQueue.global().asyncAfter(deadline: .now() + finishDelaySeconds, execute: complete)
            } else {
                complete()
            }
        }

        func cancelWriting() {
            status = .cancelled
        }
    }

    private final class MockWriterFactory: AssetWriterFactory {
        var createdWriters: [MockWriterHandle] = []
        var failFirstStartWritingCount: Int = 0
        var finishDelaySeconds: TimeInterval = 0
        var videoAppendResultsForWriterIndex: [Int: [Bool]] = [:]
        var failWriterOnFalseAppend: Bool = false

        func makeWriter(outputURL: URL, fileType: AVFileType) throws -> AssetWriterHandle {
            let writer = MockWriterHandle()
            if createdWriters.count < failFirstStartWritingCount {
                writer.shouldFailStartWriting = true
            }
            writer.finishDelaySeconds = finishDelaySeconds
            createdWriters.append(writer)
            return writer
        }

        func makeInput(mediaType: AVMediaType, outputSettings: [String: Any]?) -> AssetWriterInputHandle {
            let input = MockWriterInput(mediaType: mediaType)
            let idx = max(0, createdWriters.count - 1)
            if mediaType == .video, let results = videoAppendResultsForWriterIndex[idx] {
                input.appendResults = results
                input.failWriterOnFalseAppend = failWriterOnFalseAppend
            }
            return input
        }
    }

    private func makeVideoSampleBuffer(ptsSeconds: Double, durationSeconds: Double = 1.0 / 30.0) throws -> CMSampleBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            64,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(pixelBuffer)

        var formatDesc: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescriptionOut: &formatDesc
        )
        XCTAssertEqual(fmtStatus, noErr)
        let desc = try XCTUnwrap(formatDesc)

        var timing = CMSampleTimingInfo(
            duration: CMTime(seconds: durationSeconds, preferredTimescale: 600),
            presentationTimeStamp: CMTime(seconds: ptsSeconds, preferredTimescale: 600),
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        XCTAssertEqual(sbStatus, noErr)
        return try XCTUnwrap(sampleBuffer)
    }

    private func makeArmConfig(outputURL: URL, expectAudio: Bool = false) -> WriterArmConfig {
        WriterArmConfig(
            outputURL: outputURL,
            fps: 30,
            targetBitrateBps: 20_000_000,
            expectAudio: expectAudio,
            recommendedHEVCSettings: [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: 64, AVVideoHeightKey: 64],
            recommendedH264Settings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64],
            recommendedDefaultVideoSettings: [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: 64, AVVideoHeightKey: 64],
            recommendedAudioSettings: nil,
            audioSampleRate: 48_000,
            audioChannels: 1
        )
    }

    // 1. Pure PTS duration helper filters invalid / negative / NaN / indefinite values
    func testComputeValidMediaDurationFiltersInvalidAndNegativePTS() {
        let t0 = CMTime(seconds: 10.0, preferredTimescale: 600)
        let t1 = CMTime(seconds: 14.25, preferredTimescale: 600)
        XCTAssertEqual(CaptureAssetWriterPipeline.computeValidMediaDuration(startPTS: t0, endPTS: t1) ?? -1, 4.25, accuracy: 0.001)
        XCTAssertNil(CaptureAssetWriterPipeline.computeValidMediaDuration(startPTS: t1, endPTS: t0))
        XCTAssertNil(CaptureAssetWriterPipeline.computeValidMediaDuration(startPTS: t0, endPTS: t0))
        XCTAssertNil(CaptureAssetWriterPipeline.computeValidMediaDuration(startPTS: .invalid, endPTS: t1))
        XCTAssertNil(CaptureAssetWriterPipeline.computeValidMediaDuration(startPTS: t0, endPTS: .indefinite))
    }

    // 2. Normal arm -> frames -> finish returns exact PTS media duration unaffected by finishWriting delay
    func testPipelineReturnsTruePTSDurationUnaffectedByFinishWritingDelay() throws {
        let queue = DispatchQueue(label: "test.writer.normal")
        let factory = MockWriterFactory()
        factory.finishDelaySeconds = 0.15 // Simulate slow finishWriting flush
        let clock = MockClock()
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("mock_\(UUID().uuidString).mov")

        let pipeline = CaptureAssetWriterPipeline(
            writerQueue: queue,
            writerFactory: factory,
            clock: clock,
            firstFrameTimeoutSeconds: 2.0,
            audioSyncWaitSeconds: 0.05,
            fileInspector: { _ in (exists: true, size: 256_000) }
        )

        let exp = expectation(description: "Writer finished")
        var captured: WriterFinishResult?
        pipeline.onFinished = { result in
            captured = result
            exp.fulfill()
        }

        pipeline.arm(makeArmConfig(outputURL: outputURL, expectAudio: false))
        let f1 = try makeVideoSampleBuffer(ptsSeconds: 100.0, durationSeconds: 0.5)
        let f2 = try makeVideoSampleBuffer(ptsSeconds: 102.0, durationSeconds: 0.5)

        queue.async {
            clock.currentMonotonic = 100.05
            pipeline.handleVideoSampleBufferOnWriterQueue(f1)
            pipeline.handleVideoSampleBufferOnWriterQueue(f2)
        }
        pipeline.finish(wasInterrupted: false)

        wait(for: [exp], timeout: 3.0)
        XCTAssertEqual(captured?.isPlayable, true)
        XCTAssertEqual(captured?.writerTier, .customHEVC)
        // Session starts at 100.0, last video end = 102.0 + 0.5 = 102.5 -> exact 2.5s (not inflated by finish delay)
        XCTAssertEqual(captured?.mediaDuration ?? -1, 2.5, accuracy: 0.02)
    }

    // 3. First-frame timeout produces non-playable result with nil duration (no fabricated duration)
    func testFirstFrameTimeoutProducesNilMediaDuration() {
        let queue = DispatchQueue(label: "test.writer.timeout")
        let factory = MockWriterFactory()
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("timeout_\(UUID().uuidString).mov")

        let pipeline = CaptureAssetWriterPipeline(
            writerQueue: queue,
            writerFactory: factory,
            clock: MockClock(),
            firstFrameTimeoutSeconds: 0.15,
            audioSyncWaitSeconds: 0.05,
            fileInspector: { _ in (exists: false, size: 0) }
        )

        let exp = expectation(description: "First frame timed out")
        var captured: WriterFinishResult?
        pipeline.onFinished = { result in
            captured = result
            exp.fulfill()
        }

        pipeline.arm(makeArmConfig(outputURL: outputURL))
        wait(for: [exp], timeout: 2.0)

        XCTAssertEqual(captured?.isPlayable, false)
        XCTAssertNil(captured?.mediaDuration)
        XCTAssertNotNil(captured?.errorDescription)
    }

    // 4. Tier 1 failure automatically falls back to Tier 2 (safeAppleHEVC)
    func testTier1FailureFallsBackToTier2SafeAppleHEVC() throws {
        let queue = DispatchQueue(label: "test.writer.fallback")
        let factory = MockWriterFactory()
        factory.failFirstStartWritingCount = 1
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("fallback_\(UUID().uuidString).mov")

        let pipeline = CaptureAssetWriterPipeline(
            writerQueue: queue,
            writerFactory: factory,
            clock: MockClock(),
            firstFrameTimeoutSeconds: 2.0,
            audioSyncWaitSeconds: 0.05,
            fileInspector: { _ in (exists: true, size: 128_000) }
        )

        let exp = expectation(description: "Fallback writer finished")
        var captured: WriterFinishResult?
        pipeline.onFinished = { result in
            captured = result
            exp.fulfill()
        }

        pipeline.arm(makeArmConfig(outputURL: outputURL))
        let f1 = try makeVideoSampleBuffer(ptsSeconds: 10.0, durationSeconds: 1.0)
        queue.async {
            pipeline.handleVideoSampleBufferOnWriterQueue(f1)
        }
        pipeline.finish(wasInterrupted: false)

        wait(for: [exp], timeout: 2.0)
        XCTAssertEqual(captured?.isPlayable, true)
        XCTAssertEqual(captured?.writerTier, .safeAppleHEVC)
        XCTAssertEqual(factory.createdWriters.count, 2)
    }

    // 5. Append failure triggers finish strictly once (no double finish storm)
    func testAppendFailureTriggersFinishStrictlyOnce() throws {
        let queue = DispatchQueue(label: "test.writer.appendFail")
        let factory = MockWriterFactory()
        // First frame succeeds, second frame fails and sets writer.status = .failed
        factory.videoAppendResultsForWriterIndex[0] = [true, false, false]
        factory.failWriterOnFalseAppend = true
        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("fail_\(UUID().uuidString).mov")

        let pipeline = CaptureAssetWriterPipeline(
            writerQueue: queue,
            writerFactory: factory,
            clock: MockClock(),
            firstFrameTimeoutSeconds: 2.0,
            audioSyncWaitSeconds: 0.05,
            fileInspector: { _ in (exists: true, size: 10_000) }
        )

        let exp = expectation(description: "Append failure finished once")
        exp.expectedFulfillmentCount = 1
        exp.assertForOverFulfill = true

        var finishCount = 0
        pipeline.onFinished = { _ in
            finishCount += 1
            exp.fulfill()
        }

        pipeline.arm(makeArmConfig(outputURL: outputURL))
        let f1 = try makeVideoSampleBuffer(ptsSeconds: 1.0)
        let f2 = try makeVideoSampleBuffer(ptsSeconds: 1.1)
        let f3 = try makeVideoSampleBuffer(ptsSeconds: 1.2)
        queue.async {
            pipeline.handleVideoSampleBufferOnWriterQueue(f1)
            pipeline.handleVideoSampleBufferOnWriterQueue(f2)
            pipeline.handleVideoSampleBufferOnWriterQueue(f3)
        }
        // Subsequent explicit finish call must be ignored cleanly
        pipeline.finish(wasInterrupted: false)

        wait(for: [exp], timeout: 2.0)
        XCTAssertEqual(finishCount, 1)
        XCTAssertEqual(factory.createdWriters.first?.finishWritingCallCount, 1)
    }
}
