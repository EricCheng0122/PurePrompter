import Foundation

enum ExternalMicSilenceTransition: Equatable {
    case unchanged
    case becameNoSignal
    case recovered
    case disabledCleared
}

/// Pure, hardware-independent sliding-window detector for silent/unpowered external microphones (e.g. DJI Mic RX only).
/// Owned strictly by `sessionQueue` inside `CameraManager` and directly unit-testable.
struct ExternalMicSilenceDetector {
    private(set) var isExternalMic: Bool = false
    private(set) var micName: String = ""
    private(set) var connectedAt: Date?
    private(set) var lastSignalTime: Date?
    private(set) var hasDetectedSignalSinceConnect: Bool = false
    private(set) var recentAvgDB: [Float] = []
    private(set) var isNoSignal: Bool = false

    let windowSize: Int

    init(windowSize: Int = 16) {
        self.windowSize = max(4, windowSize)
    }

    /// Updates active mic route. Returns `true` if the external route state or name changed.
    @discardableResult
    mutating func updateRoute(isExternal: Bool, micName: String, now: Date = Date()) -> Bool {
        let normalizedName = isExternal ? micName : ""
        let routeChanged = (isExternalMic != isExternal) || (isExternal && self.micName != normalizedName)

        isExternalMic = isExternal
        self.micName = normalizedName

        if routeChanged {
            connectedAt = isExternal ? now : nil
            lastSignalTime = nil
            hasDetectedSignalSinceConnect = false
            recentAvgDB.removeAll(keepingCapacity: true)
            isNoSignal = false
        }
        return routeChanged
    }

    mutating func resetWindow(clearHistory: Bool, now: Date = Date()) {
        isNoSignal = false
        if clearHistory {
            recentAvgDB.removeAll(keepingCapacity: true)
        }
        if isExternalMic {
            connectedAt = now
            lastSignalTime = hasDetectedSignalSinceConnect ? now : nil
        }
    }

    mutating func disableAlert() {
        isNoSignal = false
        recentAvgDB.removeAll(keepingCapacity: true)
    }

    /// Evaluates one audio meter sample and returns any state transition.
    mutating func evaluate(
        avgDB: Float,
        peakDB: Float,
        segments: Int,
        alertEnabled: Bool,
        isRecording: Bool,
        now: Date = Date()
    ) -> ExternalMicSilenceTransition {
        guard alertEnabled && isExternalMic else {
            if isNoSignal {
                isNoSignal = false
                return .disabledCleared
            }
            return .unchanged
        }

        recentAvgDB.append(avgDB)
        if recentAvgDB.count > windowSize {
            recentAvgDB.removeFirst(recentAvgDB.count - windowSize)
        }

        let fluctuationDB: Float
        if recentAvgDB.count >= 4,
           let minDB = recentAvgDB.min(),
           let maxDB = recentAvgDB.max() {
            fluctuationDB = maxDB - minDB
        } else {
            fluctuationDB = 0.0
        }

        let hasClearVoice = (segments >= 2) || (peakDB > -42.0)
        let hasSubtleFluctuation = (segments >= 1 || peakDB > -48.0) && (fluctuationDB >= 1.2)
        let hasActiveSignal = hasClearVoice || hasSubtleFluctuation

        if hasActiveSignal {
            lastSignalTime = now
            hasDetectedSignalSinceConnect = true
            if isNoSignal {
                isNoSignal = false
                return .recovered
            }
            return .unchanged
        }

        let referenceTime = lastSignalTime ?? connectedAt ?? now
        let silentSeconds = now.timeIntervalSince(referenceTime)
        let threshold: TimeInterval
        if !hasDetectedSignalSinceConnect {
            threshold = 2.5
        } else if isRecording {
            threshold = 4.0
        } else {
            threshold = 5.0
        }

        if silentSeconds >= threshold && !isNoSignal {
            isNoSignal = true
            return .becameNoSignal
        }

        return .unchanged
    }

    /// Returns the display mic name if recording start should warn the user about no signal, or `nil` if ready.
    func noSignalWarningMicName(alertEnabled: Bool, now: Date = Date()) -> String? {
        guard alertEnabled && isExternalMic else { return nil }
        let connectedElapsed = connectedAt.map { now.timeIntervalSince($0) } ?? 0
        let neverHadSignalAfterGrace = !hasDetectedSignalSinceConnect && connectedElapsed >= 1.0
        guard isNoSignal || neverHadSignalAfterGrace else { return nil }
        return micName.isEmpty ? "外接麦克风" : micName
    }
}
