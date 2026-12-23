import Foundation
import AVFoundation
import os

enum WriterAttemptTier: String, Codable, Equatable {
    case customHEVC
    case safeAppleHEVC
    case appleDefault
    case rescueH264
}

struct WriterArmConfig {
    let outputURL: URL
    let fps: Int
    let targetBitrateBps: Int
    let expectAudio: Bool
    let recommendedHEVCSettings: [String: Any]?
    let recommendedH264Settings: [String: Any]?
    let recommendedDefaultVideoSettings: [String: Any]?
    let recommendedAudioSettings: [String: Any]?
    let audioSampleRate: Double
    let audioChannels: Int
}

struct WriterFinishResult {
    let outputURL: URL?
    let isPlayable: Bool
    let wasInterrupted: Bool
    let errorDescription: String?
    /// Real media duration computed strictly from accepted video PTS (`endPTS - sessionStartPTS`).
    /// `nil` when PTS is invalid/negative/NaN or no valid video frames were written (PP-002).
    let mediaDuration: TimeInterval?
    let writerTier: WriterAttemptTier?
    let firstFrameWaitSeconds: TimeInterval?
    let sessionStartPTSSeconds: Double?
    let lastVideoEndPTSSeconds: Double?
    let lastAudioEndPTSSeconds: Double?
    let hasAudioTrack: Bool
    let droppedVideoFrames: Int
    let droppedAudioBuffers: Int
    let audioSampleRate: Double
    let audioChannels: Int

    init(
        outputURL: URL?,
        isPlayable: Bool,
        wasInterrupted: Bool,
        errorDescription: String?,
        mediaDuration: TimeInterval? = nil,
        writerTier: WriterAttemptTier? = nil,
        firstFrameWaitSeconds: TimeInterval? = nil,
        sessionStartPTSSeconds: Double? = nil,
        lastVideoEndPTSSeconds: Double? = nil,
        lastAudioEndPTSSeconds: Double? = nil,
        hasAudioTrack: Bool = false,
        droppedVideoFrames: Int = 0,
        droppedAudioBuffers: Int = 0,
        audioSampleRate: Double = 0,
        audioChannels: Int = 0
    ) {
        self.outputURL = outputURL
        self.isPlayable = isPlayable
        self.wasInterrupted = wasInterrupted
        self.errorDescription = errorDescription
        self.mediaDuration = mediaDuration
        self.writerTier = writerTier
        self.firstFrameWaitSeconds = firstFrameWaitSeconds
        self.sessionStartPTSSeconds = sessionStartPTSSeconds
        self.lastVideoEndPTSSeconds = lastVideoEndPTSSeconds
        self.lastAudioEndPTSSeconds = lastAudioEndPTSSeconds
        self.hasAudioTrack = hasAudioTrack
        self.droppedVideoFrames = droppedVideoFrames
        self.droppedAudioBuffers = droppedAudioBuffers
        self.audioSampleRate = audioSampleRate
        self.audioChannels = audioChannels
    }
}

/// Owns all `AVAssetWriter` recording state exclusively on `writerQueue` (Iron Rules #1, #9, #10, #11).
/// Implements 4-tier verified first-frame fallback, 10s fragmented `.mov` headers, zero-video-retain A/V sync,
/// PTS-derived media duration (PP-002), diagnostic stats (PP-009), and injectable `AssetWriterFactory`/`Clock` (PP-007).
final class CaptureAssetWriterPipeline {
    private let logger = Logger(subsystem: "com.pureprompter.camera", category: "WriterPipeline")
    let writerQueue: DispatchQueue
    private let writerFactory: AssetWriterFactory
    private let clock: Clock
    private let firstFrameTimeoutSeconds: TimeInterval
    private let audioSyncWaitSeconds: TimeInterval
    private let fileInspector: (URL) -> (exists: Bool, size: Int)

    // Strictly accessed on writerQueue
    private var assetWriter: AssetWriterHandle?
    private var videoWriterInput: AssetWriterInputHandle?
    private var audioWriterInput: AssetWriterInputHandle?
    private var isWriterActive: Bool = false
    private var hasStartedWriterSession: Bool = false
    private var currentOutputURL: URL?
    private var pendingWriterFPS: Int = 60
    private var pendingTargetBitrateBps: Int = 65_000_000
    private var pendingRecommendedHEVCSettings: [String: Any]?
    private var pendingRecommendedH264Settings: [String: Any]?
    private var pendingRecommendedDefaultVideoSettings: [String: Any]?
    private var pendingRecommendedAudioSettings: [String: Any]?
    private var pendingAudioSampleRate: Double = 48_000
    private var pendingAudioChannels: Int = 1
    private var isFinishingWriter: Bool = false
    private var expectAudioTrackForSync: Bool = true
    private var writerArmedAt: CFAbsoluteTime = 0
    private var pendingSyncAudioBuffers: [CMSampleBuffer] = []
    private var sessionStartPTS: CMTime = .invalid
    private var lastVideoEndPTS: CMTime = .invalid
    private var lastAudioEndPTS: CMTime = .invalid
    private var lastWriterFailureReason: String?
    private var writerFirstFrameTimeoutWorkItem: DispatchWorkItem?

    // Diagnostics stats (strictly accessed on writerQueue)
    private var activeWriterTier: WriterAttemptTier?
    private var firstFrameWaitSeconds: TimeInterval?
    private var droppedVideoFramesCount: Int = 0
    private var droppedAudioBuffersCount: Int = 0

    var onActiveURLChanged: ((URL?) -> Void)?
    var onFirstFrameStarted: (() -> Void)?
    var onFallbackWarning: ((String) -> Void)?
    var onFinished: ((WriterFinishResult) -> Void)?

    init(
        writerQueue: DispatchQueue,
        writerFactory: AssetWriterFactory = SystemAssetWriterFactory(),
        clock: Clock = SystemClock(),
        firstFrameTimeoutSeconds: TimeInterval = 3.0,
        audioSyncWaitSeconds: TimeInterval = 0.25,
        fileInspector: ((URL) -> (exists: Bool, size: Int))? = nil
    ) {
        self.writerQueue = writerQueue
        self.writerFactory = writerFactory
        self.clock = clock
        self.firstFrameTimeoutSeconds = firstFrameTimeoutSeconds
        self.audioSyncWaitSeconds = audioSyncWaitSeconds
        self.fileInspector = fileInspector ?? { url in
            let exists = FileManager.default.fileExists(atPath: url.path)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            return (exists, size)
        }
    }

    static func describeWriterError(_ error: Error?) -> String {
        guard let err = error as NSError? else { return "unknown" }
        if let underlying = err.userInfo[NSUnderlyingErrorKey] as? NSError {
            return "\(err.localizedDescription) (code \(err.code)/\(underlying.code))"
        }
        return "\(err.localizedDescription) (code \(err.code))"
    }

    static func adaptiveAudioBitrate(sampleRate: Double, channels: Int) -> Int {
        if sampleRate <= 16_000 { return 64_000 }
        if sampleRate <= 24_000 { return 96_000 }
        return channels >= 2 ? 192_000 : 128_000
    }

    /// Computes valid media duration from start/end `CMTime`, filtering NaN, infinite, invalid, and non-positive deltas.
    static func computeValidMediaDuration(startPTS: CMTime, endPTS: CMTime) -> TimeInterval? {
        guard startPTS.isValid, !startPTS.isIndefinite,
              endPTS.isValid, !endPTS.isIndefinite else { return nil }
        let delta = CMTimeSubtract(endPTS, startPTS).seconds
        guard delta.isFinite, delta > 0 else { return nil }
        return delta
    }

    /// Arms the pipeline on `writerQueue` in FIFO order so arming always precedes any subsequent `finish`.
    func arm(_ config: WriterArmConfig) {
        writerQueue.async { [weak self] in
            guard let self else { return }
            self.pendingRecommendedHEVCSettings = config.recommendedHEVCSettings
            self.pendingRecommendedH264Settings = config.recommendedH264Settings
            self.pendingRecommendedDefaultVideoSettings = config.recommendedDefaultVideoSettings
            self.pendingRecommendedAudioSettings = config.recommendedAudioSettings
            self.pendingAudioSampleRate = config.audioSampleRate
            self.pendingAudioChannels = config.audioChannels
            self.currentOutputURL = config.outputURL
            self.pendingWriterFPS = config.fps
            self.pendingTargetBitrateBps = config.targetBitrateBps
            self.expectAudioTrackForSync = config.expectAudio
            self.writerArmedAt = self.clock.monotonicNow()
            self.pendingSyncAudioBuffers.removeAll(keepingCapacity: true)
            self.sessionStartPTS = .invalid
            self.lastVideoEndPTS = .invalid
            self.lastAudioEndPTS = .invalid
            self.lastWriterFailureReason = nil
            self.assetWriter = nil
            self.videoWriterInput = nil
            self.audioWriterInput = nil
            self.hasStartedWriterSession = false
            self.isFinishingWriter = false
            self.isWriterActive = true
            self.activeWriterTier = nil
            self.firstFrameWaitSeconds = nil
            self.droppedVideoFramesCount = 0
            self.droppedAudioBuffersCount = 0

            // First-frame safety timeout (default 3.0s) so isStartingRecording can never hang forever
            self.writerFirstFrameTimeoutWorkItem?.cancel()
            let timeoutItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                guard self.isWriterActive && !self.hasStartedWriterSession && !self.isFinishingWriter else { return }
                self.logger.error("Timed out waiting for first video frame on writerQueue")
                self.isWriterActive = false
                let urlToClean = self.currentOutputURL
                let sr = self.pendingAudioSampleRate
                let ch = self.pendingAudioChannels
                self.cleanupOnWriterQueue()
                if let urlToClean { try? FileManager.default.removeItem(at: urlToClean) }
                self.onFinished?(WriterFinishResult(
                    outputURL: nil,
                    isPlayable: false,
                    wasInterrupted: false,
                    errorDescription: "相机首帧响应超时，请重试",
                    mediaDuration: nil,
                    audioSampleRate: sr,
                    audioChannels: ch
                ))
            }
            self.writerFirstFrameTimeoutWorkItem = timeoutItem
            self.writerQueue.asyncAfter(deadline: .now() + self.firstFrameTimeoutSeconds, execute: timeoutItem)
        }
    }

    /// Dispatches finish to `writerQueue`. If writer is already inactive and not finishing, invokes `onAlreadyInactive`.
    func finish(wasInterrupted: Bool, onAlreadyInactive: (() -> Void)? = nil) {
        writerQueue.async { [weak self] in
            guard let self else { return }
            self.finishOnWriterQueue(wasInterrupted: wasInterrupted, onAlreadyInactive: onAlreadyInactive)
        }
    }

    /// Synchronously finishes writer on `writerQueue` (used directly on `.failed` status to immediately block further appends).
    private func finishOnWriterQueue(wasInterrupted: Bool, onAlreadyInactive: (() -> Void)? = nil) {
        guard isWriterActive && !isFinishingWriter else {
            if !isWriterActive && !isFinishingWriter {
                onAlreadyInactive?()
            }
            return
        }
        isWriterActive = false
        isFinishingWriter = true
        writerFirstFrameTimeoutWorkItem?.cancel()
        writerFirstFrameTimeoutWorkItem = nil

        guard let writer = assetWriter,
              let outputURL = currentOutputURL,
              hasStartedWriterSession else {
            let urlToClean = currentOutputURL
            let sr = pendingAudioSampleRate
            let ch = pendingAudioChannels
            cleanupOnWriterQueue()
            if let urlToClean { try? FileManager.default.removeItem(at: urlToClean) }
            onFinished?(WriterFinishResult(
                outputURL: nil,
                isPlayable: false,
                wasInterrupted: wasInterrupted,
                errorDescription: "录制时间过短，未捕获到有效视频帧",
                mediaDuration: nil,
                audioSampleRate: sr,
                audioChannels: ch
            ))
            return
        }

        // Resolve final end PTS & true media duration BEFORE finishWriting runs (PP-002)
        let resolvedEndPTS: CMTime
        if lastVideoEndPTS.isValid && lastAudioEndPTS.isValid {
            let gap = CMTimeSubtract(lastVideoEndPTS, lastAudioEndPTS).seconds
            // If audio dropped out > 0.5s early, do NOT truncate valid trailing video!
            resolvedEndPTS = (gap > 0.5) ? lastVideoEndPTS : CMTimeMinimum(lastVideoEndPTS, lastAudioEndPTS)
        } else {
            resolvedEndPTS = lastVideoEndPTS
        }

        let capturedMediaDuration = Self.computeValidMediaDuration(startPTS: sessionStartPTS, endPTS: resolvedEndPTS)
        let capturedStartSec: Double? = (sessionStartPTS.isValid && !sessionStartPTS.isIndefinite) ? sessionStartPTS.seconds : nil
        let capturedVideoEndSec: Double? = (lastVideoEndPTS.isValid && !lastVideoEndPTS.isIndefinite) ? lastVideoEndPTS.seconds : nil
        let capturedAudioEndSec: Double? = (lastAudioEndPTS.isValid && !lastAudioEndPTS.isIndefinite) ? lastAudioEndPTS.seconds : nil
        let capturedTier = activeWriterTier
        let capturedFirstFrameWait = firstFrameWaitSeconds
        let capturedHasAudio = (audioWriterInput != nil)
        let capturedDroppedVideo = droppedVideoFramesCount
        let capturedDroppedAudio = droppedAudioBuffersCount
        let capturedSampleRate = pendingAudioSampleRate
        let capturedChannels = pendingAudioChannels

        if writer.status == .writing {
            if resolvedEndPTS.isValid && sessionStartPTS.isValid && CMTimeCompare(resolvedEndPTS, sessionStartPTS) > 0 {
                writer.endSession(atSourceTime: resolvedEndPTS)
            }
            videoWriterInput?.markAsFinished()
            audioWriterInput?.markAsFinished()
        }

        writer.finishWriting { [weak self] in
            guard let self else { return }
            let status = writer.status
            let errDesc: String? = writer.error.map { Self.describeWriterError($0) }
            let inspection = self.fileInspector(outputURL)
            let isPlayable = (status == .completed) && inspection.exists && inspection.size > 0

            if !isPlayable {
                // Preserve any already-flushed 10s fragmented footage (>= 64KB) for crash/failure recovery
                if inspection.exists && inspection.size >= 64 * 1024 {
                    self.logger.warning("Writer failed (\(errDesc ?? "unknown")), preserving \(inspection.size) bytes for PendingRecordings recovery")
                } else {
                    try? FileManager.default.removeItem(at: outputURL)
                }
            }

            self.writerQueue.async { [weak self] in
                self?.cleanupOnWriterQueue()
            }
            self.onFinished?(WriterFinishResult(
                outputURL: isPlayable ? outputURL : nil,
                isPlayable: isPlayable,
                wasInterrupted: wasInterrupted,
                errorDescription: isPlayable ? nil : (errDesc ?? "视频封装失败（已保留可抢救片段）"),
                mediaDuration: isPlayable ? capturedMediaDuration : nil,
                writerTier: capturedTier,
                firstFrameWaitSeconds: capturedFirstFrameWait,
                sessionStartPTSSeconds: capturedStartSec,
                lastVideoEndPTSSeconds: capturedVideoEndSec,
                lastAudioEndPTSSeconds: capturedAudioEndSec,
                hasAudioTrack: capturedHasAudio,
                droppedVideoFrames: capturedDroppedVideo,
                droppedAudioBuffers: capturedDroppedAudio,
                audioSampleRate: capturedSampleRate,
                audioChannels: capturedChannels
            ))
        }
    }

    /// Called strictly on `writerQueue` from `AVCaptureVideoDataOutputSampleBufferDelegate`.
    func handleVideoSampleBufferOnWriterQueue(_ sampleBuffer: CMSampleBuffer) {
        // Iron Rule #9: zero work in standby
        guard isWriterActive && !isFinishingWriter else { return }

        if !hasStartedWriterSession {
            startSynchronizedWriterOnFirstVideoFrame(sampleBuffer)
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard !sessionStartPTS.isValid || CMTimeCompare(pts, sessionStartPTS) >= 0 else { return }
        if let vInput = videoWriterInput {
            if vInput.isReadyForMoreMediaData {
                if vInput.append(sampleBuffer) {
                    let dur = CMSampleBufferGetDuration(sampleBuffer)
                    lastVideoEndPTS = (dur.isValid && dur.seconds > 0) ? CMTimeAdd(pts, dur) : pts
                } else if assetWriter?.status == .failed {
                    finishOnWriterQueue(wasInterrupted: true)
                }
            } else {
                droppedVideoFramesCount += 1
            }
        }
    }

    /// Enqueues an audio `CMSampleBuffer` from `audioDataQueue` onto `writerQueue`.
    func enqueueAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        writerQueue.async { [weak self] in
            guard let self, self.isWriterActive && !self.isFinishingWriter else { return }

            if !self.hasStartedWriterSession {
                self.pendingSyncAudioBuffers.append(sampleBuffer)
                if self.pendingSyncAudioBuffers.count > 8 {
                    self.pendingSyncAudioBuffers.removeFirst(self.pendingSyncAudioBuffers.count - 8)
                }
                return
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard !self.sessionStartPTS.isValid || CMTimeCompare(pts, self.sessionStartPTS) >= 0 else { return }
            if let aInput = self.audioWriterInput {
                if aInput.isReadyForMoreMediaData {
                    if aInput.append(sampleBuffer) {
                        let dur = CMSampleBufferGetDuration(sampleBuffer)
                        self.lastAudioEndPTS = (dur.isValid && dur.seconds > 0) ? CMTimeAdd(pts, dur) : pts
                    } else if self.assetWriter?.status == .failed {
                        self.finishOnWriterQueue(wasInterrupted: true)
                    }
                } else {
                    self.droppedAudioBuffersCount += 1
                }
            }
        }
    }

    private func cleanupOnWriterQueue() {
        writerFirstFrameTimeoutWorkItem?.cancel()
        writerFirstFrameTimeoutWorkItem = nil
        assetWriter = nil
        videoWriterInput = nil
        audioWriterInput = nil
        pendingRecommendedHEVCSettings = nil
        pendingRecommendedH264Settings = nil
        pendingRecommendedDefaultVideoSettings = nil
        pendingRecommendedAudioSettings = nil
        currentOutputURL = nil
        hasStartedWriterSession = false
        isWriterActive = false
        isFinishingWriter = false
        pendingSyncAudioBuffers.removeAll(keepingCapacity: true)
        sessionStartPTS = .invalid
        lastVideoEndPTS = .invalid
        lastAudioEndPTS = .invalid
        lastWriterFailureReason = nil
        activeWriterTier = nil
        firstFrameWaitSeconds = nil
        droppedVideoFramesCount = 0
        droppedAudioBuffersCount = 0
    }

    // MARK: - 4-Tier Verified First-Frame Rescue Fallback (Iron Rule #10)
    private func setupAssetWriterOnWriterQueue(firstVideoSampleBuffer: CMSampleBuffer, startPTS: CMTime) -> Bool {
        guard let baseOutputURL = currentOutputURL,
              let formatDesc = CMSampleBufferGetFormatDescription(firstVideoSampleBuffer) else {
            return false
        }
        let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
        let width = Int(dims.width)
        let height = Int(dims.height)
        guard width > 0 && height > 0 else { return false }

        lastWriterFailureReason = nil

        func attemptURL(for tier: WriterAttemptTier) -> URL {
            if tier == .customHEVC { return baseOutputURL }
            let baseName = baseOutputURL.deletingPathExtension().lastPathComponent
            let ext = baseOutputURL.pathExtension
            return baseOutputURL.deletingLastPathComponent().appendingPathComponent("\(baseName)_\(tier.rawValue).\(ext)")
        }

        // Tier 1: Pure HEVC with user bitrate preset, IPPP, 1s GOP
        if tryStartWriterOnWriterQueue(
            outputURL: attemptURL(for: .customHEVC),
            width: width,
            height: height,
            startPTS: startPTS,
            firstVideoSampleBuffer: firstVideoSampleBuffer,
            tier: .customHEVC
        ) {
            return true
        }

        // Tier 2: Unmodified Apple HEVC recommended settings + safe audio
        logger.warning("Tier 1 custom HEVC failed (\(self.lastWriterFailureReason ?? "unknown")); retrying Tier 2 safe Apple HEVC")
        try? FileManager.default.removeItem(at: baseOutputURL)
        let tier2URL = attemptURL(for: .safeAppleHEVC)
        if tryStartWriterOnWriterQueue(
            outputURL: tier2URL,
            width: width,
            height: height,
            startPTS: startPTS,
            firstVideoSampleBuffer: firstVideoSampleBuffer,
            tier: .safeAppleHEVC
        ) {
            onFallbackWarning?("⚠️ 已自动切回原生 HEVC 保底参数继续录制")
            return true
        }

        // Tier 3: Unmodified Apple default recommendedVideoSettingsForAssetWriter + raw recommended audio
        logger.warning("Tier 2 safe Apple HEVC failed (\(self.lastWriterFailureReason ?? "unknown")); retrying Tier 3 Apple default")
        try? FileManager.default.removeItem(at: tier2URL)
        let tier3URL = attemptURL(for: .appleDefault)
        if tryStartWriterOnWriterQueue(
            outputURL: tier3URL,
            width: width,
            height: height,
            startPTS: startPTS,
            firstVideoSampleBuffer: firstVideoSampleBuffer,
            tier: .appleDefault
        ) {
            onFallbackWarning?("⚠️ 已自动切回系统原生保底参数继续录制")
            return true
        }

        // Tier 4: H.264 rescue fallback (only when hardware advertised H.264 support or <= 1080p)
        logger.warning("Tier 3 Apple default failed (\(self.lastWriterFailureReason ?? "unknown")); retrying Tier 4 H.264 rescue")
        try? FileManager.default.removeItem(at: tier3URL)
        let tier4URL = attemptURL(for: .rescueH264)
        if tryStartWriterOnWriterQueue(
            outputURL: tier4URL,
            width: width,
            height: height,
            startPTS: startPTS,
            firstVideoSampleBuffer: firstVideoSampleBuffer,
            tier: .rescueH264
        ) {
            onFallbackWarning?("⚠️ 已自动切回 H.264 终极保底编码继续录制")
            return true
        }

        try? FileManager.default.removeItem(at: tier4URL)
        return false
    }

    private func buildCustomAudioOutputSettings() -> [String: Any]? {
        guard var recAudio = pendingRecommendedAudioSettings else { return nil }
        let safeSampleRate = pendingAudioSampleRate > 8000 ? pendingAudioSampleRate : 48_000
        let safeChannels = min(max(pendingAudioChannels, 1), 2)
        let sr = (recAudio[AVSampleRateKey] as? NSNumber)?.doubleValue ?? safeSampleRate
        let ch = (recAudio[AVNumberOfChannelsKey] as? NSNumber)?.intValue ?? safeChannels

        // Strictly remove mutually exclusive keys before setting AVEncoderBitRateKey (Iron Rule #10)
        recAudio.removeValue(forKey: AVEncoderBitRatePerChannelKey)
        recAudio.removeValue(forKey: AVEncoderBitRateStrategyKey)
        recAudio.removeValue(forKey: AVEncoderAudioQualityForVBRKey)
        recAudio[AVEncoderBitRateKey] = Self.adaptiveAudioBitrate(sampleRate: sr, channels: ch)
        return recAudio
    }

    private func buildSafeGenericAudioOutputSettings() -> [String: Any] {
        let safeSampleRate = pendingAudioSampleRate > 8000 ? pendingAudioSampleRate : 48_000
        let safeChannels = min(max(pendingAudioChannels, 1), 2)

        var channelLayout = AudioChannelLayout()
        channelLayout.mChannelLayoutTag = (safeChannels >= 2)
            ? kAudioChannelLayoutTag_Stereo
            : kAudioChannelLayoutTag_Mono
        let channelLayoutData = withUnsafeBytes(of: &channelLayout) { Data($0) }

        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: safeSampleRate,
            AVNumberOfChannelsKey: safeChannels,
            AVChannelLayoutKey: channelLayoutData,
            AVEncoderBitRateKey: Self.adaptiveAudioBitrate(sampleRate: safeSampleRate, channels: safeChannels)
        ]
    }

    private func tryStartWriterOnWriterQueue(
        outputURL: URL,
        width: Int,
        height: Int,
        startPTS: CMTime,
        firstVideoSampleBuffer: CMSampleBuffer,
        tier: WriterAttemptTier
    ) -> Bool {
        do {
            let writer = try writerFactory.makeWriter(outputURL: outputURL, fileType: .mov)
            // 10s fragmented headers so unexpected termination preserves recorded footage (Iron Rule #11)
            writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)

            var videoSettings: [String: Any]
            switch tier {
            case .customHEVC, .safeAppleHEVC:
                videoSettings = pendingRecommendedHEVCSettings ?? [:]
                videoSettings[AVVideoCodecKey] = AVVideoCodecType.hevc
                videoSettings[AVVideoWidthKey] = width
                videoSettings[AVVideoHeightKey] = height

                var compression = (videoSettings[AVVideoCompressionPropertiesKey] as? [String: Any]) ?? [:]
                // Strictly strip H.264-only keys that trigger VideoToolbox -17691 SessionMalfunction on HEVC (Iron Rule #10)
                compression.removeValue(forKey: AVVideoH264EntropyModeKey)
                compression.removeValue(forKey: AVVideoProfileLevelKey)

                if tier == .customHEVC {
                    compression[AVVideoAverageBitRateKey] = pendingTargetBitrateBps
                    compression[AVVideoExpectedSourceFrameRateKey] = pendingWriterFPS
                    compression[AVVideoMaxKeyFrameIntervalKey] = max(1, pendingWriterFPS)
                    compression[AVVideoAllowFrameReorderingKey] = false
                }
                if !compression.isEmpty {
                    videoSettings[AVVideoCompressionPropertiesKey] = compression
                }

            case .appleDefault:
                guard var defaultSettings = pendingRecommendedDefaultVideoSettings else {
                    return false
                }
                defaultSettings[AVVideoWidthKey] = width
                defaultSettings[AVVideoHeightKey] = height
                videoSettings = defaultSettings

            case .rescueH264:
                if var h264Settings = pendingRecommendedH264Settings {
                    h264Settings[AVVideoCodecKey] = AVVideoCodecType.h264
                    h264Settings[AVVideoWidthKey] = width
                    h264Settings[AVVideoHeightKey] = height
                    videoSettings = h264Settings
                } else if max(width, height) <= 1920 {
                    videoSettings = [
                        AVVideoCodecKey: AVVideoCodecType.h264,
                        AVVideoWidthKey: width,
                        AVVideoHeightKey: height
                    ]
                } else {
                    return false
                }
            }

            guard writer.canApply(outputSettings: videoSettings, forMediaType: .video) else {
                lastWriterFailureReason = "video outputSettings rejected by AVAssetWriter (tier=\(tier.rawValue))"
                logger.error("\(self.lastWriterFailureReason ?? "")")
                return false
            }

            let vInput = writerFactory.makeInput(mediaType: .video, outputSettings: videoSettings)
            vInput.expectsMediaDataInRealTime = true
            guard writer.canAdd(vInput) else {
                lastWriterFailureReason = "AVAssetWriter cannot add video input (tier=\(tier.rawValue))"
                logger.error("\(self.lastWriterFailureReason ?? "")")
                return false
            }
            writer.add(vInput)

            var createdAudioInput: AssetWriterInputHandle?
            if expectAudioTrackForSync {
                var audioCandidates: [[String: Any]] = []
                if tier == .customHEVC, let customAudio = buildCustomAudioOutputSettings() {
                    audioCandidates.append(customAudio)
                }
                if let rawRecAudio = pendingRecommendedAudioSettings {
                    audioCandidates.append(rawRecAudio)
                }
                audioCandidates.append(buildSafeGenericAudioOutputSettings())

                for candidate in audioCandidates {
                    guard writer.canApply(outputSettings: candidate, forMediaType: .audio) else {
                        continue
                    }
                    let aInput = writerFactory.makeInput(mediaType: .audio, outputSettings: candidate)
                    aInput.expectsMediaDataInRealTime = true
                    if writer.canAdd(aInput) {
                        writer.add(aInput)
                        createdAudioInput = aInput
                        break
                    }
                }
            }

            guard writer.startWriting() else {
                let errInfo = Self.describeWriterError(writer.error)
                lastWriterFailureReason = errInfo
                logger.error("AVAssetWriter failed startWriting (tier=\(tier.rawValue)): \(errInfo)")
                return false
            }

            writer.startSession(atSourceTime: startPTS)

            guard vInput.isReadyForMoreMediaData,
                  vInput.append(firstVideoSampleBuffer),
                  writer.status == .writing else {
                let errInfo = Self.describeWriterError(writer.error)
                lastWriterFailureReason = errInfo
                logger.error("AVAssetWriter failed first-frame append (tier=\(tier.rawValue)): \(errInfo)")
                writer.cancelWriting()
                return false
            }

            let videoPTS = CMSampleBufferGetPresentationTimeStamp(firstVideoSampleBuffer)
            let dur = CMSampleBufferGetDuration(firstVideoSampleBuffer)
            self.lastVideoEndPTS = (dur.isValid && dur.seconds > 0) ? CMTimeAdd(videoPTS, dur) : videoPTS

            self.assetWriter = writer
            self.videoWriterInput = vInput
            self.audioWriterInput = createdAudioInput
            self.currentOutputURL = outputURL
            self.activeWriterTier = tier
            self.firstFrameWaitSeconds = max(0, clock.monotonicNow() - writerArmedAt)
            self.onActiveURLChanged?(outputURL)
            self.sessionStartPTS = startPTS
            self.hasStartedWriterSession = true
            self.writerFirstFrameTimeoutWorkItem?.cancel()
            self.writerFirstFrameTimeoutWorkItem = nil
            return true
        } catch {
            let errInfo = Self.describeWriterError(error)
            lastWriterFailureReason = errInfo
            logger.error("Failed creating AVAssetWriter (tier=\(tier.rawValue)): \(errInfo)")
            return false
        }
    }

    /// Zero-video-buffer-retain A/V sync startup (Iron Rule #9).
    private func startSynchronizedWriterOnFirstVideoFrame(_ videoSampleBuffer: CMSampleBuffer) {
        guard isWriterActive && !hasStartedWriterSession && !isFinishingWriter else { return }

        let waitedEnough = (clock.monotonicNow() - writerArmedAt) >= audioSyncWaitSeconds
        if expectAudioTrackForSync && pendingSyncAudioBuffers.isEmpty && !waitedEnough {
            return
        }

        let videoPTS = CMSampleBufferGetPresentationTimeStamp(videoSampleBuffer)
        if let firstAudio = pendingSyncAudioBuffers.first {
            let firstAudioPTS = CMSampleBufferGetPresentationTimeStamp(firstAudio)
            if CMTimeCompare(videoPTS, firstAudioPTS) < 0 && !waitedEnough {
                return
            }
        }
        let startPTS = videoPTS

        guard setupAssetWriterOnWriterQueue(firstVideoSampleBuffer: videoSampleBuffer, startPTS: startPTS) else {
            let reason = lastWriterFailureReason
            let sr = pendingAudioSampleRate
            let ch = pendingAudioChannels
            isWriterActive = false
            let urlToClean = currentOutputURL
            cleanupOnWriterQueue()
            if let urlToClean { try? FileManager.default.removeItem(at: urlToClean) }
            let detail = reason.map { "无法初始化高清视频写入器（\($0)）" } ?? "无法初始化高清视频写入器"
            onFinished?(WriterFinishResult(
                outputURL: nil,
                isPlayable: false,
                wasInterrupted: false,
                errorDescription: detail,
                mediaDuration: nil,
                audioSampleRate: sr,
                audioChannels: ch
            ))
            return
        }

        onFirstFrameStarted?()

        let bufferedAudios = pendingSyncAudioBuffers
        pendingSyncAudioBuffers.removeAll(keepingCapacity: true)
        for aBuf in bufferedAudios {
            let pts = CMSampleBufferGetPresentationTimeStamp(aBuf)
            guard CMTimeCompare(pts, startPTS) >= 0 else { continue }
            if let aInput = audioWriterInput {
                if aInput.isReadyForMoreMediaData {
                    if aInput.append(aBuf) {
                        let dur = CMSampleBufferGetDuration(aBuf)
                        lastAudioEndPTS = dur.isValid && dur.seconds > 0 ? CMTimeAdd(pts, dur) : pts
                    } else if assetWriter?.status == .failed {
                        finishOnWriterQueue(wasInterrupted: true)
                        return
                    }
                } else {
                    droppedAudioBuffersCount += 1
                }
            }
        }
    }
}
