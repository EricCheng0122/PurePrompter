import Foundation
import AVFoundation

/// Monotonic + wall-clock abstraction for deterministic lifecycle and writer timeout tests (PP-007).
protocol Clock: Sendable {
    func now() -> Date
    func monotonicNow() -> CFAbsoluteTime
}

struct SystemClock: Clock {
    func now() -> Date { Date() }
    func monotonicNow() -> CFAbsoluteTime { CFAbsoluteTimeGetCurrent() }
}

/// Minimal session lifecycle boundary so startup/lifecycle tests need not instantiate real capture hardware.
protocol SessionRunning: AnyObject {
    var isRunning: Bool { get }
    func startRunning()
    func stopRunning()
}

extension AVCaptureSession: SessionRunning {}

/// Minimal photo-saving boundary for recording-save & retry lifecycle tests.
protocol PhotoSaving: AnyObject {
    func saveVideoToPhotos(fileURL: URL, duration: TimeInterval, recordingID: UInt64?) async throws -> RecordedClipInfo
    func saveVideoToPhotos(fileURL: URL, duration: TimeInterval) async throws -> RecordedClipInfo
    func saveVideoToPhotos(
        fileURL: URL,
        duration: TimeInterval,
        completion: @escaping (Result<RecordedClipInfo, Error>) -> Void
    )
}

extension PhotoSaving {
    func saveVideoToPhotos(fileURL: URL, duration: TimeInterval, recordingID: UInt64?) async throws -> RecordedClipInfo {
        try await saveVideoToPhotos(fileURL: fileURL, duration: duration)
    }
}

extension PhotoLibraryManager: PhotoSaving {}

/// Minimal `AVAssetWriterInput` boundary for unit testing `CaptureAssetWriterPipeline` without real encoders.
protocol AssetWriterInputHandle: AnyObject {
    var isReadyForMoreMediaData: Bool { get }
    var expectsMediaDataInRealTime: Bool { get set }
    func append(_ sampleBuffer: CMSampleBuffer) -> Bool
    func markAsFinished()
}

/// Minimal `AVAssetWriter` boundary for unit testing `CaptureAssetWriterPipeline` without real files/encoders.
protocol AssetWriterHandle: AnyObject {
    var status: AVAssetWriter.Status { get }
    var error: Error? { get }
    var movieFragmentInterval: CMTime { get set }
    func canApply(outputSettings: [String: Any]?, forMediaType mediaType: AVMediaType) -> Bool
    func canAdd(_ input: AssetWriterInputHandle) -> Bool
    func add(_ input: AssetWriterInputHandle)
    func startWriting() -> Bool
    func startSession(atSourceTime startTime: CMTime)
    func endSession(atSourceTime endTime: CMTime)
    func finishWriting(completionHandler handler: @escaping @Sendable () -> Void)
    func cancelWriting()
}

/// Factory creating `AssetWriterHandle` & `AssetWriterInputHandle` instances.
protocol AssetWriterFactory: AnyObject {
    func makeWriter(outputURL: URL, fileType: AVFileType) throws -> AssetWriterHandle
    func makeInput(mediaType: AVMediaType, outputSettings: [String: Any]?) -> AssetWriterInputHandle
}

// MARK: - Production AVFoundation Adapters

final class AVAssetWriterInputAdapter: AssetWriterInputHandle {
    let rawInput: AVAssetWriterInput

    init(rawInput: AVAssetWriterInput) {
        self.rawInput = rawInput
    }

    var isReadyForMoreMediaData: Bool { rawInput.isReadyForMoreMediaData }

    var expectsMediaDataInRealTime: Bool {
        get { rawInput.expectsMediaDataInRealTime }
        set { rawInput.expectsMediaDataInRealTime = newValue }
    }

    func append(_ sampleBuffer: CMSampleBuffer) -> Bool {
        rawInput.append(sampleBuffer)
    }

    func markAsFinished() {
        rawInput.markAsFinished()
    }
}

final class AVAssetWriterAdapter: AssetWriterHandle {
    let rawWriter: AVAssetWriter

    init(rawWriter: AVAssetWriter) {
        self.rawWriter = rawWriter
    }

    var status: AVAssetWriter.Status { rawWriter.status }
    var error: Error? { rawWriter.error }

    var movieFragmentInterval: CMTime {
        get { rawWriter.movieFragmentInterval }
        set { rawWriter.movieFragmentInterval = newValue }
    }

    func canApply(outputSettings: [String: Any]?, forMediaType mediaType: AVMediaType) -> Bool {
        rawWriter.canApply(outputSettings: outputSettings, forMediaType: mediaType)
    }

    func canAdd(_ input: AssetWriterInputHandle) -> Bool {
        guard let adapter = input as? AVAssetWriterInputAdapter else { return false }
        return rawWriter.canAdd(adapter.rawInput)
    }

    func add(_ input: AssetWriterInputHandle) {
        guard let adapter = input as? AVAssetWriterInputAdapter else { return }
        rawWriter.add(adapter.rawInput)
    }

    func startWriting() -> Bool {
        rawWriter.startWriting()
    }

    func startSession(atSourceTime startTime: CMTime) {
        rawWriter.startSession(atSourceTime: startTime)
    }

    func endSession(atSourceTime endTime: CMTime) {
        rawWriter.endSession(atSourceTime: endTime)
    }

    func finishWriting(completionHandler handler: @escaping @Sendable () -> Void) {
        rawWriter.finishWriting(completionHandler: handler)
    }

    func cancelWriting() {
        rawWriter.cancelWriting()
    }
}

final class SystemAssetWriterFactory: AssetWriterFactory {
    func makeWriter(outputURL: URL, fileType: AVFileType) throws -> AssetWriterHandle {
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: fileType)
        return AVAssetWriterAdapter(rawWriter: writer)
    }

    func makeInput(mediaType: AVMediaType, outputSettings: [String: Any]?) -> AssetWriterInputHandle {
        let input = AVAssetWriterInput(mediaType: mediaType, outputSettings: outputSettings)
        return AVAssetWriterInputAdapter(rawInput: input)
    }
}
