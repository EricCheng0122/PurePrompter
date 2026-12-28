import Foundation
import MetricKit
import os

struct MetricKitDiagnosticSnapshot: Codable, Equatable {
    let receivedAtISO8601: String
    let payloadType: String
    let crashDiagnosticCount: Int
    let hangDiagnosticCount: Int
    let cpuExceptionCount: Int
    let diskWriteExceptionCount: Int
}

/// Privacy-safe technical summary of the most recent recording & save lifecycle (PP-009).
/// Contains STRICTLY technical telemetry — never script text, speech transcripts, audio, or photos.
struct LastRecordingDiagnosticSummary: Codable, Equatable {
    var recordingID: UInt64?
    var recordedAtISO8601: String
    var lens: String
    var resolutionLabel: String
    var requestedFPS: Int
    var actualFPS: Int
    var targetBitrateBps: Int
    var colorRange: String
    var writerTier: String?
    var firstFrameWaitMs: Int?
    var mediaDurationSeconds: Double?
    var droppedVideoFrames: Int
    var droppedAudioBuffers: Int
    var audioSampleRate: Double
    var audioChannels: Int
    var hasAudioTrack: Bool
    var audioRouteHistory: [String]
    var stopReason: String
    var writerError: String?
    var photoSaveDurationMs: Int?
    var photoSaveErrorCategory: String?
    var peakThermalState: String
    var lowStorageTriggered: Bool
    var latestMetricKitSummary: MetricKitDiagnosticSnapshot?
}

/// Local-only technical diagnostics & MetricKit subscriber (PP-009).
/// Uses `os.Logger` + `OSSignposter` for zero-overhead timeline tracing and never uploads data over the network.
final class RecordingDiagnosticsService: NSObject, MXMetricManagerSubscriber {
    private let logger = Logger(subsystem: "com.pureprompter.camera", category: "Diagnostics")
    private let signposter = OSSignposter(subsystem: "com.pureprompter.camera", category: "Diagnostics")
    private let lock = NSLock()
    private let fileManager: FileManager
    private let clock: Clock

    private var currentSummary: LastRecordingDiagnosticSummary?
    private var nextInternalTraceID: UInt64 = 0
    private var recentAudioRouteEvents: [String] = []
    private var latestMetricKit: MetricKitDiagnosticSnapshot?
    private var activeWriterSignpost: OSSignpostIntervalState?
    private var isSubscribedToMetricKit: Bool = false

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    init(
        fileManager: FileManager = .default,
        clock: Clock = SystemClock(),
        subscribeToMetricKit: Bool = true
    ) {
        self.fileManager = fileManager
        self.clock = clock
        super.init()
        if subscribeToMetricKit {
            startMetricKitSubscription()
        }
    }

    deinit {
        stopMetricKitSubscription()
    }

    var lastSummary: LastRecordingDiagnosticSummary? {
        lock.lock()
        defer { lock.unlock() }
        return currentSummary
    }

    func startMetricKitSubscription() {
        lock.lock()
        guard !isSubscribedToMetricKit else {
            lock.unlock()
            return
        }
        isSubscribedToMetricKit = true
        lock.unlock()
        MXMetricManager.shared.add(self)
    }

    func stopMetricKitSubscription() {
        lock.lock()
        guard isSubscribedToMetricKit else {
            lock.unlock()
            return
        }
        isSubscribedToMetricKit = false
        lock.unlock()
        MXMetricManager.shared.remove(self)
    }

    func recordAudioRouteEvent(_ event: String) {
        let timestamp = Self.isoFormatter.string(from: clock.now())
        let entry = "\(timestamp) \(event)"
        lock.lock()
        recentAudioRouteEvents.append(entry)
        if recentAudioRouteEvents.count > 10 {
            recentAudioRouteEvents.removeFirst(recentAudioRouteEvents.count - 10)
        }
        currentSummary?.audioRouteHistory = recentAudioRouteEvents
        lock.unlock()
    }

    func recordLowStorageTriggered(forRecordingID recordingID: UInt64? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard var summary = currentSummary, summary.stopReason == "in_progress" else {
            return
        }
        if let recordingID, summary.recordingID != recordingID {
            return
        }
        summary.lowStorageTriggered = true
        currentSummary = summary
    }

    @discardableResult
    func beginRecordingTrace(
        recordingID: UInt64? = nil,
        lens: String,
        resolutionLabel: String,
        requestedFPS: Int,
        actualFPS: Int,
        targetBitrateBps: Int,
        thermalState: ProcessInfo.ThermalState,
        lowStorageTriggered: Bool = false
    ) -> UInt64 {
        let signpostID = signposter.makeSignpostID()
        let interval = signposter.beginInterval("AssetWriterRecording", id: signpostID)
        let nowISO = Self.isoFormatter.string(from: clock.now())
        let thermalStr = Self.thermalLabel(thermalState)

        lock.lock()
        let resolvedID: UInt64
        if let recordingID {
            resolvedID = recordingID
            if recordingID > nextInternalTraceID {
                nextInternalTraceID = recordingID
            }
        } else {
            nextInternalTraceID += 1
            resolvedID = nextInternalTraceID
        }
        activeWriterSignpost = interval
        currentSummary = LastRecordingDiagnosticSummary(
            recordingID: resolvedID,
            recordedAtISO8601: nowISO,
            lens: lens,
            resolutionLabel: resolutionLabel,
            requestedFPS: requestedFPS,
            actualFPS: actualFPS,
            targetBitrateBps: targetBitrateBps,
            colorRange: "420v Rec.709 SDR",
            writerTier: nil,
            firstFrameWaitMs: nil,
            mediaDurationSeconds: nil,
            droppedVideoFrames: 0,
            droppedAudioBuffers: 0,
            audioSampleRate: 0,
            audioChannels: 0,
            hasAudioTrack: false,
            audioRouteHistory: recentAudioRouteEvents,
            stopReason: "in_progress",
            writerError: nil,
            photoSaveDurationMs: nil,
            photoSaveErrorCategory: nil,
            peakThermalState: thermalStr,
            lowStorageTriggered: lowStorageTriggered,
            latestMetricKitSummary: latestMetricKit
        )
        lock.unlock()
        return resolvedID
    }

    func finishRecordingTrace(
        recordingID: UInt64? = nil,
        result: WriterFinishResult,
        stopReason: String,
        thermalState: ProcessInfo.ThermalState
    ) {
        let thermalStr = Self.thermalLabel(thermalState)

        lock.lock()
        if let recordingID,
           let activeID = currentSummary?.recordingID,
           activeID != recordingID {
            lock.unlock()
            logger.info("Ignoring stale finishRecordingTrace for recordingID=\(recordingID) (active=\(activeID))")
            return
        }

        if let interval = activeWriterSignpost {
            signposter.endInterval("AssetWriterRecording", interval)
            activeWriterSignpost = nil
        }

        if currentSummary == nil {
            let fallbackID: UInt64
            if let recordingID {
                fallbackID = recordingID
            } else {
                nextInternalTraceID += 1
                fallbackID = nextInternalTraceID
            }
            currentSummary = LastRecordingDiagnosticSummary(
                recordingID: fallbackID,
                recordedAtISO8601: Self.isoFormatter.string(from: clock.now()),
                lens: "unknown",
                resolutionLabel: "unknown",
                requestedFPS: 0,
                actualFPS: 0,
                targetBitrateBps: 0,
                colorRange: "420v Rec.709 SDR",
                writerTier: nil,
                firstFrameWaitMs: nil,
                mediaDurationSeconds: nil,
                droppedVideoFrames: 0,
                droppedAudioBuffers: 0,
                audioSampleRate: 0,
                audioChannels: 0,
                hasAudioTrack: false,
                audioRouteHistory: recentAudioRouteEvents,
                stopReason: stopReason,
                writerError: nil,
                photoSaveDurationMs: nil,
                photoSaveErrorCategory: nil,
                peakThermalState: thermalStr,
                lowStorageTriggered: false,
                latestMetricKitSummary: latestMetricKit
            )
        }

        currentSummary?.writerTier = result.writerTier?.rawValue
        currentSummary?.firstFrameWaitMs = result.firstFrameWaitSeconds.map { Int(($0 * 1000.0).rounded()) }
        currentSummary?.mediaDurationSeconds = result.mediaDuration
        currentSummary?.droppedVideoFrames = result.droppedVideoFrames
        currentSummary?.droppedAudioBuffers = result.droppedAudioBuffers
        currentSummary?.audioSampleRate = result.audioSampleRate
        currentSummary?.audioChannels = result.audioChannels
        currentSummary?.hasAudioTrack = result.hasAudioTrack
        currentSummary?.stopReason = stopReason
        currentSummary?.writerError = result.errorDescription
        currentSummary?.audioRouteHistory = recentAudioRouteEvents
        currentSummary?.latestMetricKitSummary = latestMetricKit
        if let existingThermal = currentSummary?.peakThermalState,
           Self.thermalSeverity(thermalState) > Self.thermalSeverity(label: existingThermal) {
            currentSummary?.peakThermalState = thermalStr
        }
        let snapshot = currentSummary
        lock.unlock()

        if let snapshot {
            logger.info(
                "Recording finished: tier=\(snapshot.writerTier ?? "none", privacy: .public) firstFrameMs=\(snapshot.firstFrameWaitMs ?? -1) duration=\(snapshot.mediaDurationSeconds ?? 0, format: .fixed(precision: 2))s droppedV=\(snapshot.droppedVideoFrames) droppedA=\(snapshot.droppedAudioBuffers) reason=\(stopReason, privacy: .public)"
            )
        }
    }

    func recordPhotoSaveResult(
        recordingID: UInt64? = nil,
        durationSeconds: TimeInterval,
        errorCategory: String?
    ) {
        let durationMs = max(0, Int((durationSeconds * 1000.0).rounded()))
        lock.lock()
        if let recordingID,
           let activeID = currentSummary?.recordingID,
           activeID != recordingID {
            lock.unlock()
            logger.info("Ignoring stale PhotoLibrary save metrics for recordingID=\(recordingID) (active=\(activeID))")
            return
        }
        currentSummary?.photoSaveDurationMs = durationMs
        currentSummary?.photoSaveErrorCategory = errorCategory ?? "none"
        lock.unlock()
        logger.info("PhotoLibrary save finished: durationMs=\(durationMs) errorCategory=\(errorCategory ?? "none", privacy: .public)")
    }

    func exportSummaryText() -> String {
        lock.lock()
        let summary = currentSummary
        let metricKit = latestMetricKit
        lock.unlock()

        guard let summary else {
            var lines = ["PurePrompter 本地技术诊断摘要（暂无录制记录）"]
            if let mk = metricKit {
                lines.append("MetricKit: \(mk.payloadType) crashes=\(mk.crashDiagnosticCount) hangs=\(mk.hangDiagnosticCount) cpu=\(mk.cpuExceptionCount) disk=\(mk.diskWriteExceptionCount)")
            }
            return lines.joined(separator: "\n")
        }

        var lines: [String] = [
            "PurePrompter 本地技术诊断摘要（仅含设备与管线技术指标）",
            "时间: \(summary.recordedAtISO8601)",
            "镜头/画质: \(summary.lens) | \(summary.resolutionLabel) | req=\(summary.requestedFPS)fps actual=\(summary.actualFPS)fps | bitrate=\(summary.targetBitrateBps / 1_000_000)Mbps | \(summary.colorRange)",
            "Writer 档位: \(summary.writerTier ?? "none") | 首帧等待: \(summary.firstFrameWaitMs.map { "\($0)ms" } ?? "N/A") | 媒体时长: \(summary.mediaDurationSeconds.map { String(format: "%.2fs", $0) } ?? "N/A")",
            "丢包统计: video=\(summary.droppedVideoFrames) audio=\(summary.droppedAudioBuffers)",
            "音频轨: hasAudio=\(summary.hasAudioTrack) | \(Int(summary.audioSampleRate))Hz \(summary.audioChannels)ch",
            "停止原因: \(summary.stopReason) | 错误: \(summary.writerError ?? "无")",
            "相册保存: \(summary.photoSaveDurationMs.map { "\($0)ms" } ?? "N/A") | 失败分类: \(summary.photoSaveErrorCategory ?? "N/A")",
            "温控峰值: \(summary.peakThermalState) | 低存储触发: \(summary.lowStorageTriggered)"
        ]
        if !summary.audioRouteHistory.isEmpty {
            lines.append("最近音频路由: \(summary.audioRouteHistory.joined(separator: " ; "))")
        }
        if let mk = summary.latestMetricKitSummary ?? metricKit {
            lines.append("MetricKit(\(mk.receivedAtISO8601)): crashes=\(mk.crashDiagnosticCount) hangs=\(mk.hangDiagnosticCount) cpu=\(mk.cpuExceptionCount) disk=\(mk.diskWriteExceptionCount)")
        }
        return lines.joined(separator: "\n")
    }

    func exportSummaryJSONFileURL() throws -> URL {
        lock.lock()
        let summary = currentSummary ?? LastRecordingDiagnosticSummary(
            recordingID: nil,
            recordedAtISO8601: Self.isoFormatter.string(from: clock.now()),
            lens: "none",
            resolutionLabel: "none",
            requestedFPS: 0,
            actualFPS: 0,
            targetBitrateBps: 0,
            colorRange: "420v Rec.709 SDR",
            writerTier: nil,
            firstFrameWaitMs: nil,
            mediaDurationSeconds: nil,
            droppedVideoFrames: 0,
            droppedAudioBuffers: 0,
            audioSampleRate: 0,
            audioChannels: 0,
            hasAudioTrack: false,
            audioRouteHistory: recentAudioRouteEvents,
            stopReason: "none",
            writerError: nil,
            photoSaveDurationMs: nil,
            photoSaveErrorCategory: nil,
            peakThermalState: "nominal",
            lowStorageTriggered: false,
            latestMetricKitSummary: latestMetricKit
        )
        lock.unlock()

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(summary)
        let url = fileManager.temporaryDirectory.appendingPathComponent("PurePrompter_Diagnostics.json")
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: - MXMetricManagerSubscriber (Local-Only, Zero Network Upload)
    func didReceive(_ payloads: [MXMetricPayload]) {
        guard !payloads.isEmpty else { return }
        let snapshot = MetricKitDiagnosticSnapshot(
            receivedAtISO8601: Self.isoFormatter.string(from: clock.now()),
            payloadType: "metric",
            crashDiagnosticCount: 0,
            hangDiagnosticCount: 0,
            cpuExceptionCount: 0,
            diskWriteExceptionCount: 0
        )
        lock.lock()
        if latestMetricKit == nil {
            latestMetricKit = snapshot
            currentSummary?.latestMetricKitSummary = snapshot
        }
        lock.unlock()
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        guard !payloads.isEmpty else { return }
        let crashes = payloads.reduce(0) { $0 + ($1.crashDiagnostics?.count ?? 0) }
        let hangs = payloads.reduce(0) { $0 + ($1.hangDiagnostics?.count ?? 0) }
        let cpu = payloads.reduce(0) { $0 + ($1.cpuExceptionDiagnostics?.count ?? 0) }
        let disk = payloads.reduce(0) { $0 + ($1.diskWriteExceptionDiagnostics?.count ?? 0) }

        let snapshot = MetricKitDiagnosticSnapshot(
            receivedAtISO8601: Self.isoFormatter.string(from: clock.now()),
            payloadType: "diagnostic",
            crashDiagnosticCount: crashes,
            hangDiagnosticCount: hangs,
            cpuExceptionCount: cpu,
            diskWriteExceptionCount: disk
        )
        lock.lock()
        latestMetricKit = snapshot
        currentSummary?.latestMetricKitSummary = snapshot
        lock.unlock()
        logger.info("MetricKit diagnostic payload recorded locally: crashes=\(crashes) hangs=\(hangs) cpu=\(cpu) disk=\(disk)")
    }

    private static func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private static func thermalSeverity(_ state: ProcessInfo.ThermalState) -> Int {
        switch state {
        case .nominal: return 0
        case .fair: return 1
        case .serious: return 2
        case .critical: return 3
        @unknown default: return 0
        }
    }

    private static func thermalSeverity(label: String) -> Int {
        switch label {
        case "nominal": return 0
        case "fair": return 1
        case "serious": return 2
        case "critical": return 3
        default: return 0
        }
    }
}
