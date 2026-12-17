import Foundation
import AVFoundation
import Speech
import os

/// Isolated observable state for Voice-Follow teleprompter so high-frequency partial speech updates
/// ONLY re-render the teleprompter overlay & tiny status pill (never MainCameraView!).
final class VoiceFollowState: ObservableObject {
    @Published var isEnabled: Bool = false
    @Published var isListening: Bool = false
    @Published var isPaused: Bool = false
    @Published var statusText: String = "语音跟随"
    @Published var statusMessage: String? = nil
    @Published var heardSnippet: String = ""
    @Published var matchedUTF16Offset: Int = 0
    /// Exclusive UTF-16 end offset of the latest matched spoken word (drives real-time read-text dimming).
    @Published var currentReadUTF16Offset: Int = 0
    @Published var matchTokenVersion: Int = 0
    @Published var authError: String? = nil
}

private struct IndexedSpeechToken {
    let char: Character
    let pinyin: String
    let fuzzyPinyin: String
    let altPinyin: String?
    let utf16Offset: Int
    let utf16EndOffset: Int
}

/// Offline-first Mandarin voice-follow teleprompter engine (v2.0).
/// Conforms to `ObservableObject` (with zero high-frequency `@Published` properties) so `MainCameraView`
/// can safely own it via `@StateObject` without incurring redraws (Iron Rule #7).
final class VoiceFollowEngine: ObservableObject {
    private let logger = Logger(subsystem: "com.pureprompter.camera", category: "VoiceFollow")
    let state = VoiceFollowState()

    private let speechQueue = DispatchQueue(label: "com.pureprompter.voicefollow.queue", qos: .userInitiated)
    private let recognizer: SFSpeechRecognizer? = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))

    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var watchdogTimer: DispatchSourceTimer?

    private var isEnabledOnQueue: Bool = false
    private var isPausedOnQueue: Bool = false
    private var scriptIDOnQueue: UUID?
    private var parsedScriptOnQueue: ParsedScript = .empty
    private var scriptTokens: [IndexedSpeechToken] = []
    private var contextualHints: [String] = []
    private var currentTokenIndex: Int = 0
    private var lastMatchedHeardCount: Int = 0
    private var sessionGeneration: Int = 0

    // Breath-pause session rotation & error backoff state (strictly on speechQueue)
    private var sessionStartedAt: CFAbsoluteTime = 0
    private var lastTranscriptChangeAt: CFAbsoluteTime = 0
    private var lastRawTranscriptLength: Int = 0
    private var lastMatchTime: CFAbsoluteTime = 0
    private var consecutiveMissCount: Int = 0
    private var pendingBacktrackCandidate: Int? = nil
    private var consecutiveErrorCount: Int = 0

    private static let backoffDelays: [TimeInterval] = [0.5, 1.0, 2.0, 4.0]
    private static let maxConsecutiveErrors = 4
    private static let softRotateSeconds: TimeInterval = 38.0
    private static let hardRotateSeconds: TimeInterval = 52.0
    private static let breathPauseThreshold: TimeInterval = 0.25

    deinit {
        stopInternalSync()
    }

    // MARK: - Public API

    /// Primary v2 script loading API. Keeps UTF-16 offsets 100% synchronized with `ScriptTextParser`.
    func loadScript(_ script: ScriptItem?) {
        let newID = script?.id
        let content = script?.content ?? ""
        speechQueue.async { [weak self] in
            guard let self else { return }
            let scriptChanged = (self.scriptIDOnQueue != newID)
            self.scriptIDOnQueue = newID

            let parsed = ScriptTextParser.parse(content)
            self.parsedScriptOnQueue = parsed
            self.scriptTokens = Self.buildTokens(from: parsed)
            let newHints = Self.extractContextualHints(from: parsed)
            let hintsChanged = (newHints != self.contextualHints)
            self.contextualHints = newHints

            if scriptChanged {
                self.currentTokenIndex = 0
                self.lastMatchedHeardCount = 0
                self.consecutiveMissCount = 0
                self.pendingBacktrackCandidate = nil
                self.lastMatchTime = CFAbsoluteTimeGetCurrent()
                DispatchQueue.main.async {
                    self.state.matchedUTF16Offset = 0
                    self.state.currentReadUTF16Offset = 0
                    self.state.matchTokenVersion += 1
                }
            } else {
                // Safe clamp when editing/shortening the active script in place
                if self.scriptTokens.isEmpty {
                    self.currentTokenIndex = 0
                } else {
                    self.currentTokenIndex = min(max(0, self.currentTokenIndex), self.scriptTokens.count - 1)
                }
                let clampedOffset = self.scriptTokens.isEmpty ? 0 : self.scriptTokens[self.currentTokenIndex].utf16Offset
                let clampedReadEnd = self.scriptTokens.isEmpty ? 0 : self.scriptTokens[self.currentTokenIndex].utf16EndOffset
                DispatchQueue.main.async {
                    let maxUTF16 = parsed.displayText.utf16.count
                    if self.state.matchedUTF16Offset > maxUTF16 {
                        self.state.matchedUTF16Offset = clampedOffset
                        self.state.matchTokenVersion += 1
                    }
                    if self.state.currentReadUTF16Offset > maxUTF16 {
                        self.state.currentReadUTF16Offset = clampedReadEnd
                    }
                }
            }

            if self.isEnabledOnQueue && !self.isPausedOnQueue && (scriptChanged || hintsChanged) {
                self.restartRecognitionSessionOnQueue()
            }
        }
    }

    /// Backward-compatible alias for `loadScript(_:)`.
    func updateScript(_ script: ScriptItem?) {
        loadScript(script)
    }

    func resetToTop() {
        speechQueue.async { [weak self] in
            guard let self else { return }
            self.currentTokenIndex = 0
            self.lastMatchedHeardCount = 0
            self.consecutiveMissCount = 0
            self.pendingBacktrackCandidate = nil
            self.lastMatchTime = CFAbsoluteTimeGetCurrent()
            DispatchQueue.main.async {
                self.state.matchedUTF16Offset = 0
                self.state.currentReadUTF16Offset = 0
                self.state.matchTokenVersion += 1
            }
            if self.isEnabledOnQueue && !self.isPausedOnQueue {
                self.restartRecognitionSessionOnQueue()
            }
        }
    }

    /// Unified pause/resume hook called by the recording bottom bar so voice follow and auto-scroll never fight.
    func setPaused(_ paused: Bool) {
        speechQueue.async { [weak self] in
            guard let self else { return }
            guard self.isPausedOnQueue != paused else { return }
            self.isPausedOnQueue = paused
            let enabledNow = self.isEnabledOnQueue
            let isOffline = (self.recognizer?.supportsOnDeviceRecognition == true)

            DispatchQueue.main.async {
                self.state.isPaused = paused
                if enabledNow {
                    if paused {
                        self.state.isListening = false
                        self.state.statusText = "跟读已暂停"
                    } else {
                        self.state.isListening = true
                        self.state.statusText = isOffline ? "离线跟读中" : "在线跟读中"
                    }
                }
            }

            guard enabledNow else { return }
            if paused {
                self.teardownRecognitionOnQueue()
            } else {
                self.consecutiveMissCount = 0
                self.pendingBacktrackCandidate = nil
                self.lastMatchTime = CFAbsoluteTimeGetCurrent()
                self.restartRecognitionSessionOnQueue()
            }
        }
    }

    /// Seamlessly restarts the speech recognition task when a USB-C mic (e.g. DJI Mic) hot-plugs or unplugs
    /// so SFSpeechAudioBufferRecognitionRequest adapts immediately to the new audio stream format.
    func handleAudioRouteChanged() {
        speechQueue.async { [weak self] in
            guard let self, self.isEnabledOnQueue, !self.isPausedOnQueue else { return }
            self.restartRecognitionSessionOnQueue()
        }
    }

    /// Called when the user manually scrubs the teleprompter so voice follow resumes from the new visible position.
    func syncCursorToUTF16Offset(_ utf16Offset: Int) {
        speechQueue.async { [weak self] in
            guard let self, !self.scriptTokens.isEmpty else { return }
            let newIdx: Int
            if let idx = self.scriptTokens.firstIndex(where: { $0.utf16Offset >= utf16Offset }) {
                newIdx = idx
            } else {
                newIdx = max(0, self.scriptTokens.count - 1)
            }
            self.currentTokenIndex = newIdx
            self.lastMatchedHeardCount = 0
            self.consecutiveMissCount = 0
            self.pendingBacktrackCandidate = nil
            self.lastMatchTime = CFAbsoluteTimeGetCurrent()

            let readOffset = newIdx > 0 ? self.scriptTokens[newIdx - 1].utf16EndOffset : 0
            DispatchQueue.main.async {
                self.state.currentReadUTF16Offset = readOffset
            }
        }
    }

    /// Toggles voice follow on/off. Requests Speech Recognition permission ONLY on user tap (Iron Rule #2).
    func setEnabled(_ enabled: Bool, script: ScriptItem?) {
        loadScript(script)

        guard enabled else {
            speechQueue.async { [weak self] in
                guard let self else { return }
                self.isEnabledOnQueue = false
                self.isPausedOnQueue = false
                self.consecutiveErrorCount = 0
                self.teardownRecognitionOnQueue()
                DispatchQueue.main.async {
                    self.state.isEnabled = false
                    self.state.isListening = false
                    self.state.isPaused = false
                    self.state.statusText = "语音跟随"
                    self.state.statusMessage = nil
                    self.state.heardSnippet = ""
                }
            }
            return
        }

        let authStatus = SFSpeechRecognizer.authorizationStatus()
        switch authStatus {
        case .authorized:
            startListeningAuthorized()
        case .notDetermined:
            DispatchQueue.main.async {
                self.state.statusText = "请求语音权限..."
                self.state.statusMessage = nil
            }
            SFSpeechRecognizer.requestAuthorization { [weak self] newStatus in
                guard let self else { return }
                if newStatus == .authorized {
                    self.startListeningAuthorized()
                } else {
                    let msg = "未开启「语音识别」权限，请前往「设置 → 原感提词 → 语音识别」开启"
                    DispatchQueue.main.async {
                        self.state.isEnabled = false
                        self.state.isListening = false
                        self.state.isPaused = false
                        self.state.statusText = "语音跟随"
                        self.state.authError = msg
                        self.state.statusMessage = msg
                    }
                }
            }
        case .denied, .restricted:
            let msg = "「语音识别」权限已关闭，请前往「设置 → 原感提词 → 语音识别」开启"
            DispatchQueue.main.async {
                self.state.isEnabled = false
                self.state.isListening = false
                self.state.isPaused = false
                self.state.statusText = "语音跟随"
                self.state.authError = msg
                self.state.statusMessage = msg
            }
        @unknown default:
            break
        }
    }

    /// Thread-safe audio sample buffer hook called directly from CameraManager's audioDataQueue (zero AVAudioEngine conflict!).
    func appendAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        speechQueue.async { [weak self] in
            guard let self, self.isEnabledOnQueue, !self.isPausedOnQueue, let request = self.recognitionRequest else { return }
            request.appendAudioSampleBuffer(sampleBuffer)
        }
    }

    // MARK: - Internal Speech Session Management (strictly on speechQueue)

    private func startListeningAuthorized() {
        speechQueue.async { [weak self] in
            guard let self else { return }
            guard let recognizer = self.recognizer, recognizer.isAvailable else {
                let msg = "中文语音识别当前不可用，请检查系统语言/听写设置"
                DispatchQueue.main.async {
                    self.state.isEnabled = false
                    self.state.isListening = false
                    self.state.isPaused = false
                    self.state.statusText = "语音跟随"
                    self.state.authError = msg
                    self.state.statusMessage = msg
                }
                return
            }

            self.isEnabledOnQueue = true
            self.isPausedOnQueue = false
            self.consecutiveErrorCount = 0
            self.consecutiveMissCount = 0
            self.pendingBacktrackCandidate = nil
            self.lastMatchTime = CFAbsoluteTimeGetCurrent()

            let isOffline = recognizer.supportsOnDeviceRecognition
            DispatchQueue.main.async {
                self.state.authError = nil
                self.state.isEnabled = true
                self.state.isListening = true
                self.state.isPaused = false
                self.state.statusText = isOffline ? "离线跟读中" : "在线跟读中"
                self.state.statusMessage = isOffline ? nil : "未检测到中文离线语音包，已临时使用在线识别"
            }
            self.restartRecognitionSessionOnQueue()
        }
    }

    private func restartRecognitionSessionOnQueue() {
        teardownRecognitionOnQueue()
        guard isEnabledOnQueue, !isPausedOnQueue, let recognizer = recognizer, recognizer.isAvailable else { return }

        sessionGeneration += 1
        let activeGen = sessionGeneration
        let now = CFAbsoluteTimeGetCurrent()
        sessionStartedAt = now
        lastTranscriptChangeAt = now
        lastRawTranscriptLength = 0
        lastMatchedHeardCount = 0

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        if !contextualHints.isEmpty {
            request.contextualStrings = contextualHints
        }
        self.recognitionRequest = request

        self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            self.speechQueue.async { [weak self] in
                guard let self, self.isEnabledOnQueue, !self.isPausedOnQueue, activeGen == self.sessionGeneration else { return }

                if let result {
                    self.consecutiveErrorCount = 0
                    let transcript = result.bestTranscription.formattedString
                    self.handleTranscriptOnQueue(transcript)
                    if result.isFinal {
                        self.restartRecognitionSessionOnQueue()
                        return
                    }
                }

                if let error {
                    self.handleRecognitionErrorOnQueue(error, activeGen: activeGen)
                }
            }
        }

        // Breath-pause rotation watchdog (checks every 0.25s; rotates at first >=250ms breath pause after 38s, hard cap 52s)
        let timer = DispatchSource.makeTimerSource(queue: speechQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            guard let self, self.isEnabledOnQueue, !self.isPausedOnQueue, activeGen == self.sessionGeneration else { return }
            let current = CFAbsoluteTimeGetCurrent()
            let elapsed = current - self.sessionStartedAt
            let silenceElapsed = current - self.lastTranscriptChangeAt
            if elapsed >= Self.hardRotateSeconds || (elapsed >= Self.softRotateSeconds && silenceElapsed >= Self.breathPauseThreshold) {
                self.logger.debug("Rotating speech session cleanly (elapsed=\(elapsed, format: .fixed(precision: 1))s, silence=\(silenceElapsed, format: .fixed(precision: 2))s)")
                self.restartRecognitionSessionOnQueue()
            }
        }
        watchdogTimer = timer
        timer.resume()
    }

    private func handleRecognitionErrorOnQueue(_ error: Error, activeGen: Int) {
        logger.debug("Speech task error (attempt \(self.consecutiveErrorCount + 1)): \(error.localizedDescription)")
        consecutiveErrorCount += 1

        if consecutiveErrorCount > Self.maxConsecutiveErrors {
            // Circuit breaker: stop spinning and report honestly to the actor
            isEnabledOnQueue = false
            isPausedOnQueue = false
            teardownRecognitionOnQueue()
            DispatchQueue.main.async {
                self.state.isEnabled = false
                self.state.isListening = false
                self.state.isPaused = false
                self.state.statusText = "语音跟随"
                self.state.statusMessage = "语音识别多次中断已自动暂停，请检查网络或中文离线语音包后重试"
            }
            return
        }

        let delay = Self.backoffDelays[min(consecutiveErrorCount - 1, Self.backoffDelays.count - 1)]
        if consecutiveErrorCount >= 2 {
            DispatchQueue.main.async {
                self.state.statusMessage = "语音识别波动，正在重连（\(self.consecutiveErrorCount)/\(Self.maxConsecutiveErrors)）..."
            }
        }
        speechQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isEnabledOnQueue, !self.isPausedOnQueue, activeGen == self.sessionGeneration else { return }
            self.restartRecognitionSessionOnQueue()
        }
    }

    private func teardownRecognitionOnQueue() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func stopInternalSync() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    // MARK: - v2 Incremental Fuzzy Matcher (Forward + NG Backtrack + Wide Anti-Stall)

    private func handleTranscriptOnQueue(_ transcript: String) {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let now = CFAbsoluteTimeGetCurrent()
        let rawLen = trimmed.count
        if rawLen != lastRawTranscriptLength {
            lastRawTranscriptLength = rawLen
            lastTranscriptChangeAt = now
        }

        let snippet = String(trimmed.suffix(16))
        DispatchQueue.main.async {
            if self.state.heardSnippet != snippet {
                self.state.heardSnippet = snippet
            }
            if self.state.statusMessage != nil && self.recognizer?.supportsOnDeviceRecognition == true {
                self.state.statusMessage = nil
            }
        }

        guard !scriptTokens.isEmpty else { return }

        // Incremental tail window: only tokenize the trailing ~24 characters (drops CPU by >90%!)
        let tailText = String(trimmed.suffix(24))
        let heardTokens = Self.tokenizeRawTail(tailText)
        guard heardTokens.count >= 2 else { return }

        let tailLen = min(heardTokens.count, 10)
        let tail = Array(heardTokens.suffix(tailLen))
        let totalCount = scriptTokens.count
        currentTokenIndex = min(max(0, currentTokenIndex), totalCount - 1)

        // Tier 1: Tight forward sliding window for smooth, jitter-free continuous reading
        let fwdStart = max(0, currentTokenIndex - 3)
        let fwdEnd = min(totalCount - 1, currentTokenIndex + 20)
        if let fwdMatch = searchWindow(
            tail: tail,
            range: fwdStart...fwdEnd,
            anchorReference: currentTokenIndex,
            isWideJump: false
        ) {
            if fwdMatch.index >= currentTokenIndex || (currentTokenIndex - fwdMatch.index <= 2 && rawLen > lastMatchedHeardCount) {
                commitMatchOnQueue(matchedIdx: fwdMatch.index, heardCount: rawLen, now: now)
                return
            }
        }

        consecutiveMissCount += 1
        let stallDuration = now - lastMatchTime

        // Tier 2: NG In-Place Re-Read Backtrack Recovery ([max(0, cur - 45) ... cur - 2])
        if currentTokenIndex >= 3 {
            let backStart = max(0, currentTokenIndex - 45)
            let backEnd = max(backStart, currentTokenIndex - 2)
            if backStart <= backEnd,
               let backMatch = searchWindow(
                   tail: tail,
                   range: backStart...backEnd,
                   anchorReference: currentTokenIndex,
                   isWideJump: true
               ) {
                let minStrongCount = tail.count >= 4 ? 4 : 3
                let isVeryStrong = backMatch.matchedCount >= minStrongCount && backMatch.ratio >= 0.78 && backMatch.endMatched
                let isConsistentWithPrevious = pendingBacktrackCandidate.map { abs($0 - backMatch.index) <= 4 } ?? false
                if isVeryStrong || (isConsistentWithPrevious && backMatch.matchedCount >= 3 && backMatch.ratio >= 0.70 && backMatch.endMatched) {
                    commitMatchOnQueue(matchedIdx: backMatch.index, heardCount: rawLen, now: now)
                    return
                } else if backMatch.matchedCount >= 3 && backMatch.ratio >= 0.68 {
                    pendingBacktrackCandidate = backMatch.index
                }
            }
        }

        // Tier 3: Forward Skip / Anti-Stall Wide Re-Anchor
        if consecutiveMissCount >= 2 || stallDuration >= 1.5 {
            let wideStart = min(totalCount - 1, currentTokenIndex + 21)
            let wideEnd = min(totalCount - 1, currentTokenIndex + 95)
            if wideStart <= wideEnd,
               let skipMatch = searchWindow(
                   tail: tail,
                   range: wideStart...wideEnd,
                   anchorReference: currentTokenIndex,
                   isWideJump: true
               ),
               skipMatch.matchedCount >= 4,
               skipMatch.ratio >= 0.74,
               skipMatch.endMatched {
                commitMatchOnQueue(matchedIdx: skipMatch.index, heardCount: rawLen, now: now)
                return
            }
        }

        // Ultimate full-script re-anchor if completely lost for >= 3.2s
        if stallDuration >= 3.2 && tail.count >= 4 {
            if let globalMatch = searchWindow(
                tail: tail,
                range: 0...(totalCount - 1),
                anchorReference: currentTokenIndex,
                isWideJump: true
            ),
            globalMatch.matchedCount >= 4,
            globalMatch.ratio >= 0.80,
            globalMatch.endMatched {
                commitMatchOnQueue(matchedIdx: globalMatch.index, heardCount: rawLen, now: now)
                return
            }
        }
    }

    private struct WindowMatch {
        let index: Int
        let score: Double
        let matchedCount: Int
        let ratio: Double
        let endMatched: Bool
    }

    private func searchWindow(
        tail: [IndexedSpeechToken],
        range: ClosedRange<Int>,
        anchorReference: Int,
        isWideJump: Bool
    ) -> WindowMatch? {
        var best: WindowMatch?
        let minScriptIdx = max(0, range.lowerBound - tail.count - 3)

        for candidateEnd in range {
            let aligned = Self.scoreAlignment(
                tail: tail,
                script: scriptTokens,
                candidateEnd: candidateEnd,
                minScriptIndex: minScriptIdx
            )
            guard aligned.matchedCount >= 2 else { continue }

            let delta = candidateEnd - anchorReference
            let ratio = aligned.weightedHits / Double(tail.count)

            if !isWideJump {
                if delta > 6 && aligned.matchedCount < 4 { continue }
                let minReq = delta > 6 ? 0.66 : (tail.count <= 3 ? 0.60 : 0.48)
                guard ratio >= minReq || (delta <= 6 && aligned.matchedCount >= 4) else { continue }
            } else {
                guard aligned.matchedCount >= 3 && ratio >= 0.66 else { continue }
            }

            let distancePenalty: Double
            if isWideJump {
                distancePenalty = Double(abs(delta)) * 0.008
            } else if delta < 0 {
                distancePenalty = Double(-delta) * 0.14
            } else {
                distancePenalty = Double(delta) * 0.032
            }

            let totalScore = aligned.weightedHits - distancePenalty
            if best == nil || totalScore > best!.score {
                best = WindowMatch(
                    index: candidateEnd,
                    score: totalScore,
                    matchedCount: aligned.matchedCount,
                    ratio: ratio,
                    endMatched: aligned.endMatched
                )
            }
        }
        return best
    }

    private func commitMatchOnQueue(matchedIdx: Int, heardCount: Int, now: CFAbsoluteTime) {
        currentTokenIndex = matchedIdx
        lastMatchedHeardCount = heardCount
        lastMatchTime = now
        consecutiveMissCount = 0
        pendingBacktrackCandidate = nil

        // Scroll anchor trails 2 tokens behind latest spoken word for steady reading comfort
        let anchorIdx = max(0, matchedIdx - 2)
        let targetOffset = scriptTokens[anchorIdx].utf16Offset
        let readEndOffset = scriptTokens[matchedIdx].utf16EndOffset

        DispatchQueue.main.async {
            var bumped = false
            if self.state.matchedUTF16Offset != targetOffset {
                self.state.matchedUTF16Offset = targetOffset
                bumped = true
            }
            if self.state.currentReadUTF16Offset != readEndOffset {
                self.state.currentReadUTF16Offset = readEndOffset
                bumped = true
            }
            if bumped {
                self.state.matchTokenVersion += 1
            }
        }
    }

    /// Order-preserving fuzzy subsequence alignment ending at `candidateEnd`, tolerant of homophones,
    /// skipped words, and ad-libbed filler words.
    private static func scoreAlignment(
        tail: [IndexedSpeechToken],
        script: [IndexedSpeechToken],
        candidateEnd: Int,
        minScriptIndex: Int
    ) -> (weightedHits: Double, matchedCount: Int, endMatched: Bool) {
        let spanStart = max(minScriptIndex, candidateEnd - tail.count - 5)
        let windowLen = candidateEnd - spanStart + 1
        guard windowLen >= 2 else { return (0, 0, false) }

        let rows = tail.count
        let cols = windowLen
        var dp = Array(repeating: Array(repeating: 0.0, count: cols + 1), count: rows + 1)
        var cnt = Array(repeating: Array(repeating: 0, count: cols + 1), count: rows + 1)

        for i in 1...rows {
            let h = tail[i - 1]
            for j in 1...cols {
                let s = script[spanStart + j - 1]
                let sim = tokenSimilarity(h, s)
                var best = dp[i - 1][j]
                var bestC = cnt[i - 1][j]

                if dp[i][j - 1] > best {
                    best = dp[i][j - 1]
                    bestC = cnt[i][j - 1]
                }
                if sim > 0 {
                    let diag = dp[i - 1][j - 1] + sim
                    if diag > best {
                        best = diag
                        bestC = cnt[i - 1][j - 1] + 1
                    }
                }
                dp[i][j] = best
                cnt[i][j] = bestC
            }
        }

        let lastSpoken = tail[rows - 1]
        let endSim = tokenSimilarity(lastSpoken, script[candidateEnd])
        let endMatched = endSim > 0
        let endBonus = endMatched ? 0.45 : 0.0

        return (dp[rows][cols] + endBonus, cnt[rows][cols], endMatched)
    }

    private static func tokenSimilarity(_ a: IndexedSpeechToken, _ b: IndexedSpeechToken) -> Double {
        if a.char == b.char { return 1.0 }
        if !a.pinyin.isEmpty && a.pinyin == b.pinyin { return 0.88 }
        if let altA = a.altPinyin, !altA.isEmpty, altA == b.pinyin { return 0.78 }
        if let altB = b.altPinyin, !altB.isEmpty, altB == a.pinyin { return 0.78 }
        if !a.fuzzyPinyin.isEmpty && a.fuzzyPinyin == b.fuzzyPinyin { return 0.70 }
        return 0.0
    }

    // MARK: - Phrase-Level Polyphone + Number + English Normalization

    /// Targeted polyphone overrides for common health/feed-ad vocabulary where iOS CFStringTransform may pick default reading.
    private static let polyphonePhraseOverrides: [String: [String]] = [
        "红参": ["hong", "shen"],
        "人参": ["ren", "shen"],
        "西洋参": ["xi", "yang", "shen"],
        "党参": ["dang", "shen"],
        "海参": ["hai", "shen"],
        "丹参": ["dan", "shen"],
        "阿胶": ["e", "jiao"],
        "薄荷": ["bo", "he"],
        "便秘": ["bian", "mi"],
        "咀嚼": ["ju", "jue"],
        "血脂": ["xue", "zhi"],
        "调理": ["tiao", "li"],
        "重磅": ["zhong", "bang"],
        "重要": ["zhong", "yao"],
        "成长": ["cheng", "zhang"],
        "长大": ["zhang", "da"],
        "银行": ["yin", "hang"],
        "行业": ["hang", "ye"],
        "划算": ["hua", "suan"],
        "便宜": ["pian", "yi"]
    ]

    private static let letterAltPinyin: [Character: String] = [
        "a": "ei", "b": "bi", "c": "xi", "d": "di", "e": "yi",
        "g": "ji", "k": "kei", "p": "pi", "t": "ti", "v": "wei"
    ]

    private static let chineseDigitMap: [(char: Character, py: String)] = [
        ("零", "ling"), ("一", "yi"), ("二", "er"), ("三", "san"), ("四", "si"),
        ("五", "wu"), ("六", "liu"), ("七", "qi"), ("八", "ba"), ("九", "jiu")
    ]

    /// Builds speech tokens directly from `ParsedScript.spokenCharacterMap` (100% shared UTF-16 coordinates).
    private static func buildTokens(from parsed: ParsedScript) -> [IndexedSpeechToken] {
        let map = parsed.spokenCharacterMap
        guard !map.isEmpty else { return [] }
        let nsDisplay = parsed.displayText as NSString
        let displayLen = nsDisplay.length

        var tokens: [IndexedSpeechToken] = []
        tokens.reserveCapacity(map.count + 16)

        var i = 0
        while i < map.count {
            let pt = map[i]

            // 1. Contiguous CJK phrase run -> phrase-level CFStringTransform preserves polyphones!
            if isCJK(pt.char) {
                var j = i + 1
                while j < map.count && isCJK(map[j].char) && map[j].utf16Offset == map[j - 1].utf16Offset + map[j - 1].utf16Length {
                    j += 1
                }
                let slice = Array(map[i..<j])
                appendCJKPhraseTokens(slice, into: &tokens)
                i = j
                continue
            }

            // 2. Contiguous ASCII digit run (including optional decimal `.` and trailing `%` in displayText)
            if isASCIIDigit(pt.char) {
                var j = i + 1
                var numberStr = String(pt.char)
                var hasDecimal = false
                var endUTF16 = pt.utf16Offset + pt.utf16Length

                while j < map.count && isASCIIDigit(map[j].char) {
                    let prevEnd = map[j - 1].utf16Offset + map[j - 1].utf16Length
                    let gap = map[j].utf16Offset - prevEnd
                    if gap == 0 {
                        numberStr.append(map[j].char)
                        endUTF16 = map[j].utf16Offset + map[j].utf16Length
                        j += 1
                    } else if gap == 1 && !hasDecimal && prevEnd < displayLen && nsDisplay.character(at: prevEnd) == 0x2E { // '.'
                        hasDecimal = true
                        numberStr.append(".")
                        numberStr.append(map[j].char)
                        endUTF16 = map[j].utf16Offset + map[j].utf16Length
                        j += 1
                    } else {
                        break
                    }
                }

                // Check for immediate `%` or `％` after number in displayText
                var isPercent = false
                if endUTF16 < displayLen {
                    let nextUnit = nsDisplay.character(at: endUTF16)
                    if nextUnit == 0x25 || nextUnit == 0xFF05 { // '%' or '％'
                        isPercent = true
                        endUTF16 += 1
                    }
                }

                appendExpandedNumberTokens(
                    numberString: numberStr,
                    isPercent: isPercent,
                    utf16Start: pt.utf16Offset,
                    utf16End: endUTF16,
                    into: &tokens
                )
                i = j
                continue
            }

            // 3. Contiguous ASCII Latin letters (e.g. ml, VC, DHA, pH)
            if isASCIILetter(pt.char) {
                var j = i + 1
                var word = String(pt.char).lowercased()
                var endUTF16 = pt.utf16Offset + pt.utf16Length
                while j < map.count && isASCIILetter(map[j].char) && map[j].utf16Offset == map[j - 1].utf16Offset + map[j - 1].utf16Length {
                    word.append(String(map[j].char).lowercased())
                    endUTF16 = map[j].utf16Offset + map[j].utf16Length
                    j += 1
                }

                // Expand common ad unit abbreviations so spoken "毫升" / "克" / "毫克" aligns with "ml" / "g" / "mg"
                if word == "ml" {
                    appendWordAlias([("毫", "hao"), ("升", "sheng")], utf16Start: pt.utf16Offset, utf16End: endUTF16, into: &tokens)
                } else if word == "mg" {
                    appendWordAlias([("毫", "hao"), ("克", "ke")], utf16Start: pt.utf16Offset, utf16End: endUTF16, into: &tokens)
                } else {
                    for k in i..<j {
                        let p = map[k]
                        let lower = String(p.char).lowercased()
                        let ch = Character(lower)
                        tokens.append(IndexedSpeechToken(
                            char: ch,
                            pinyin: lower,
                            fuzzyPinyin: lower,
                            altPinyin: letterAltPinyin[ch],
                            utf16Offset: p.utf16Offset,
                            utf16EndOffset: p.utf16Offset + p.utf16Length
                        ))
                    }
                }
                i = j
                continue
            }

            // 4. Other alphanumeric (e.g. full-width digits/letters)
            let raw = String(pt.char).lowercased()
            let py = toToneStrippedPinyinSingle(raw)
            tokens.append(IndexedSpeechToken(
                char: Character(raw),
                pinyin: py,
                fuzzyPinyin: normalizeFuzzyPinyin(py),
                altPinyin: nil,
                utf16Offset: pt.utf16Offset,
                utf16EndOffset: pt.utf16Offset + pt.utf16Length
            ))
            i += 1
        }

        return tokens
    }

    /// Lightweight incremental tokenizer for the trailing snippet of Apple Speech's partial transcript.
    private static func tokenizeRawTail(_ tailText: String) -> [IndexedSpeechToken] {
        let parsed = ScriptTextParser.parse(tailText)
        return buildTokens(from: parsed)
    }

    private static func appendCJKPhraseTokens(_ points: [SpokenCharacterPoint], into tokens: inout [IndexedSpeechToken]) {
        guard !points.isEmpty else { return }
        let phrase = String(points.map(\.char))
        var syllables = phrasePinyinSyllables(phrase, expectedCount: points.count)

        // Apply targeted domain polyphone phrase overrides
        let chars = points.map(\.char)
        for (word, overridePinyins) in polyphonePhraseOverrides {
            let target = Array(word)
            guard target.count == overridePinyins.count, target.count <= chars.count else { continue }
            var start = 0
            while start + target.count <= chars.count {
                var matched = true
                for offset in 0..<target.count {
                    if chars[start + offset] != target[offset] {
                        matched = false
                        break
                    }
                }
                if matched {
                    for offset in 0..<target.count {
                        syllables[start + offset] = overridePinyins[offset]
                    }
                    start += target.count
                } else {
                    start += 1
                }
            }
        }

        for (idx, pt) in points.enumerated() {
            let py = syllables[idx]
            tokens.append(IndexedSpeechToken(
                char: pt.char,
                pinyin: py,
                fuzzyPinyin: normalizeFuzzyPinyin(py),
                altPinyin: nil,
                utf16Offset: pt.utf16Offset,
                utf16EndOffset: pt.utf16Offset + pt.utf16Length
            ))
        }
    }

    private static func phrasePinyinSyllables(_ phrase: String, expectedCount: Int) -> [String] {
        let mutable = NSMutableString(string: phrase) as CFMutableString
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        let latin = (mutable as String).lowercased()
        let parts = latin
            .components(separatedBy: .whitespacesAndNewlines)
            .map { $0.filter { $0.isLetter || $0.isNumber } }
            .filter { !$0.isEmpty }

        if parts.count == expectedCount {
            return parts
        }
        // Safe fallback per character if CFStringTransform splits unexpectedly
        return phrase.map { toToneStrippedPinyinSingle(String($0)) }
    }

    private static func appendWordAlias(
        _ pairs: [(Character, String)],
        utf16Start: Int,
        utf16End: Int,
        into tokens: inout [IndexedSpeechToken]
    ) {
        for (ch, py) in pairs {
            tokens.append(IndexedSpeechToken(
                char: ch,
                pinyin: py,
                fuzzyPinyin: normalizeFuzzyPinyin(py),
                altPinyin: nil,
                utf16Offset: utf16Start,
                utf16EndOffset: utf16End
            ))
        }
    }

    /// Expands Arabic numerals (`99`, `100`, `3.5`, `100%`) into Chinese spoken syllables so script & speech match bidirectionally.
    private static func appendExpandedNumberTokens(
        numberString: String,
        isPercent: Bool,
        utf16Start: Int,
        utf16End: Int,
        into tokens: inout [IndexedSpeechToken]
    ) {
        if isPercent {
            appendWordAlias([("百", "bai"), ("分", "fen"), ("之", "zhi")], utf16Start: utf16Start, utf16End: utf16End, into: &tokens)
        }

        let parts = numberString.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let intPart = String(parts[0])
        let fracPart = parts.count > 1 ? String(parts[1]) : nil

        let spokenInt = expandIntegerToChinese(intPart)
        appendWordAlias(spokenInt, utf16Start: utf16Start, utf16End: utf16End, into: &tokens)

        if let fracPart, !fracPart.isEmpty {
            appendWordAlias([("点", "dian")], utf16Start: utf16Start, utf16End: utf16End, into: &tokens)
            let fracPairs = fracPart.compactMap { ch -> (Character, String)? in
                guard let d = ch.wholeNumberValue, d >= 0 && d <= 9 else { return nil }
                return chineseDigitMap[d]
            }
            appendWordAlias(fracPairs, utf16Start: utf16Start, utf16End: utf16End, into: &tokens)
        }
    }

    private static func expandIntegerToChinese(_ digits: String) -> [(Character, String)] {
        guard !digits.isEmpty else { return [] }
        // Years like 2025/2026 or long serial numbers (>=5 digits) or leading zero: read digit-by-digit
        if digits.count >= 5 || (digits.count == 4 && digits.hasPrefix("20")) || (digits.count > 1 && digits.hasPrefix("0")) {
            return digits.compactMap { ch in
                guard let d = ch.wholeNumberValue, d >= 0 && d <= 9 else { return nil }
                return chineseDigitMap[d]
            }
        }
        guard let value = Int(digits) else { return [] }
        if value == 0 { return [chineseDigitMap[0]] }

        var out: [(Character, String)] = []
        let thousands = value / 1000
        let hundreds = (value % 1000) / 100
        let tens = (value % 100) / 10
        let ones = value % 10

        var needZero = false
        if thousands > 0 {
            out.append(chineseDigitMap[thousands])
            out.append(("千", "qian"))
        }
        if hundreds > 0 {
            out.append(chineseDigitMap[hundreds])
            out.append(("百", "bai"))
        } else if thousands > 0 && (tens > 0 || ones > 0) {
            needZero = true
        }
        if tens > 0 {
            if needZero {
                out.append(chineseDigitMap[0])
                needZero = false
            }
            if !(thousands == 0 && hundreds == 0 && tens == 1) {
                out.append(chineseDigitMap[tens])
            }
            out.append(("十", "shi"))
        } else if hundreds > 0 && ones > 0 {
            needZero = true
        }
        if ones > 0 {
            if needZero {
                out.append(chineseDigitMap[0])
            }
            out.append(chineseDigitMap[ones])
        }
        return out
    }

    private static func isCJK(_ ch: Character) -> Bool {
        for scalar in ch.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0x20000...0x2A6DF).contains(v) {
                return true
            }
        }
        return false
    }

    private static func isASCIIDigit(_ ch: Character) -> Bool {
        guard let ascii = ch.asciiValue else { return false }
        return ascii >= 48 && ascii <= 57
    }

    private static func isASCIILetter(_ ch: Character) -> Bool {
        guard let ascii = ch.asciiValue else { return false }
        return (ascii >= 65 && ascii <= 90) || (ascii >= 97 && ascii <= 122)
    }

    private static func toToneStrippedPinyinSingle(_ s: String) -> String {
        let mutable = NSMutableString(string: s) as CFMutableString
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        let str = (mutable as String).lowercased()
        return str.filter { $0.isLetter || $0.isNumber }
    }

    /// Normalizes common Mandarin pronunciation confusions:
    /// flat/retroflex (zh/ch/sh), initial n/l, f/h, r/l, and front/back nasals (ang/eng/ing/uang/iang).
    private static func normalizeFuzzyPinyin(_ py: String) -> String {
        var out = py
        if out.hasPrefix("zh") {
            out = "z" + out.dropFirst(2)
        } else if out.hasPrefix("ch") {
            out = "c" + out.dropFirst(2)
        } else if out.hasPrefix("sh") {
            out = "s" + out.dropFirst(2)
        } else if out.hasPrefix("n") && out.count > 1 {
            out = "l" + out.dropFirst()
        } else if out.hasPrefix("r") && out.count > 1 {
            out = "l" + out.dropFirst()
        } else if out.hasPrefix("f") && out.count > 1 {
            out = "h" + out.dropFirst()
        }

        if out.hasSuffix("uang") {
            out = String(out.dropLast())
        } else if out.hasSuffix("iang") {
            out = String(out.dropLast())
        } else if out.hasSuffix("ang") {
            out = String(out.dropLast())
        } else if out.hasSuffix("eng") {
            out = String(out.dropLast())
        } else if out.hasSuffix("ing") {
            out = String(out.dropLast())
        }
        return out
    }

    /// Extracts short spoken clauses/keywords (strictly from spoken segments, excluding stage directions!)
    /// as contextual hints to bias Apple's speech recognizer toward product names.
    private static func extractContextualHints(from parsed: ParsedScript) -> [String] {
        let spokenOnly = parsed.segments
            .filter { $0.kind.isSpokenTrack }
            .map { seg -> String in
                if seg.kind == .emphasis {
                    return seg.text
                        .replacingOccurrences(of: "【", with: "")
                        .replacingOccurrences(of: "】", with: "")
                        .replacingOccurrences(of: "[", with: "")
                        .replacingOccurrences(of: "]", with: "")
                }
                return seg.text
            }
            .joined(separator: " ")

        let separators = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
        let rawClauses = spokenOnly.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 2 }

        var seen = Set<String>()
        var hints: [String] = []
        for clause in rawClauses {
            if clause.count <= 10 {
                if seen.insert(clause).inserted {
                    hints.append(clause)
                }
            } else {
                let chars = Array(clause)
                var idx = 0
                while idx + 2 <= chars.count && hints.count < 80 {
                    let end = min(idx + 5, chars.count)
                    let chunk = String(chars[idx..<end])
                    if seen.insert(chunk).inserted {
                        hints.append(chunk)
                    }
                    idx += 3
                }
            }
            if hints.count >= 80 { break }
        }
        return hints
    }
}
