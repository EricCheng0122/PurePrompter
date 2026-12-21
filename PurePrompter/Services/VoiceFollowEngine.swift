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

/// Offline-first Mandarin voice-follow teleprompter engine (v2.1).
/// Conforms to `ObservableObject` (with zero high-frequency `@Published` properties) so `MainCameraView`
/// can safely own it via `@StateObject` without incurring redraws (Iron Rule #7).
final class VoiceFollowEngine: NSObject, ObservableObject, SFSpeechRecognizerDelegate {
    private let logger = Logger(subsystem: "com.pureprompter.camera", category: "VoiceFollow")
    let state = VoiceFollowState()

    private let speechQueue = DispatchQueue(label: "com.pureprompter.voicefollow.queue", qos: .userInitiated)
    private let recognizer: SFSpeechRecognizer? = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))

    /// O(1) lock-protected gate checked in `appendAudioSampleBuffer` before dispatching to `speechQueue`
    /// so disabled/paused states incur zero closure allocation or `CMSampleBuffer` retention at ~50Hz.
    private let isAcceptingAudioLock = OSAllocatedUnfairLock(initialState: false)
    /// Generation counter preventing stale `.notDetermined` authorization callbacks from starting listening after user cancels.
    private let authRequestGenerationLock = OSAllocatedUnfairLock(initialState: 0)

    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var watchdogTimer: DispatchSourceTimer?

    private let tokenizer = MandarinSpeechTokenizer()
    private let matcher = VoiceScriptMatcher()

    private var isEnabledOnQueue: Bool = false
    private var isPausedOnQueue: Bool = false
    private var scriptIDOnQueue: UUID?
    private var parsedScriptOnQueue: ParsedScript = .empty
    private var contextualHints: [String] = []
    private var sessionGeneration: Int = 0

    // Breath-pause session rotation & error backoff state (strictly on speechQueue)
    private var sessionStartedAt: CFAbsoluteTime = 0
    private var lastTranscriptChangeAt: CFAbsoluteTime = 0
    private var lastRawTranscriptLength: Int = 0
    private var consecutiveErrorCount: Int = 0

    private static let backoffDelays: [TimeInterval] = [0.5, 1.0, 2.0, 4.0]
    private static let maxConsecutiveErrors = 4
    private static let softRotateSeconds: TimeInterval = 38.0
    private static let hardRotateSeconds: TimeInterval = 52.0
    private static let breathPauseThreshold: TimeInterval = 0.25

    override init() {
        super.init()
        recognizer?.delegate = self
    }

    deinit {
        isAcceptingAudioLock.withLock { $0 = false }
        teardownRecognitionResources()
    }

    // MARK: - SFSpeechRecognizerDelegate

    func speechRecognizer(_ speechRecognizer: SFSpeechRecognizer, availabilityDidChange available: Bool) {
        speechQueue.async { [weak self] in
            guard let self, self.isEnabledOnQueue else { return }
            if !available {
                self.sessionGeneration += 1
                self.teardownRecognitionResources()
                self.syncAudioGateOnQueue()
                DispatchQueue.main.async {
                    self.state.isListening = false
                    self.state.statusMessage = "语音识别服务暂时不可用，等待恢复..."
                }
            } else if !self.isPausedOnQueue && self.recognitionTask == nil {
                let isOffline = speechRecognizer.supportsOnDeviceRecognition
                DispatchQueue.main.async {
                    self.state.isListening = true
                    self.state.statusText = isOffline ? "离线跟读中" : "在线跟读中"
                    self.state.statusMessage = isOffline ? nil : "未检测到中文离线语音包，已临时使用在线识别"
                }
                self.restartRecognitionSessionOnQueue()
            }
        }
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
            let tokens = self.tokenizer.buildTokens(from: parsed)
            let newHints = MandarinSpeechTokenizer.extractContextualHints(from: parsed)
            let hintsChanged = (newHints != self.contextualHints)
            self.contextualHints = newHints

            self.matcher.loadTokens(tokens, resetCursor: scriptChanged)

            if scriptChanged {
                DispatchQueue.main.async {
                    self.state.matchedUTF16Offset = 0
                    self.state.currentReadUTF16Offset = 0
                    self.state.matchTokenVersion += 1
                }
            } else {
                let currentIdx = self.matcher.currentTokenIndex
                let clampedOffset = tokens.isEmpty ? 0 : tokens[currentIdx].utf16Offset
                let clampedReadEnd = tokens.isEmpty ? 0 : tokens[currentIdx].utf16EndOffset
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
            self.matcher.reset()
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

            guard enabledNow else {
                self.syncAudioGateOnQueue()
                return
            }
            if paused {
                self.sessionGeneration += 1
                self.teardownRecognitionResources()
                self.syncAudioGateOnQueue()
            } else {
                self.matcher.resetMissTracking()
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
            guard let self, let readOffset = self.matcher.syncCursorToUTF16Offset(utf16Offset) else { return }
            DispatchQueue.main.async {
                self.state.currentReadUTF16Offset = readOffset
            }
        }
    }

    /// Toggles voice follow on/off. Requests Speech Recognition permission ONLY on user tap (Iron Rule #2).
    func setEnabled(_ enabled: Bool, script: ScriptItem?) {
        loadScript(script)

        guard enabled else {
            // Invalidate any in-flight `.notDetermined` authorization callback immediately
            authRequestGenerationLock.withLock { $0 += 1 }
            isAcceptingAudioLock.withLock { $0 = false }

            speechQueue.async { [weak self] in
                guard let self else { return }
                self.isEnabledOnQueue = false
                self.isPausedOnQueue = false
                self.consecutiveErrorCount = 0
                self.sessionGeneration += 1
                self.teardownRecognitionResources()
                self.syncAudioGateOnQueue()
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

        let authGen = authRequestGenerationLock.withLock { gen -> Int in
            gen += 1
            return gen
        }

        let authStatus = SFSpeechRecognizer.authorizationStatus()
        switch authStatus {
        case .authorized:
            startListeningAuthorized(expectedAuthGen: authGen)
        case .notDetermined:
            DispatchQueue.main.async {
                self.state.statusText = "请求语音权限..."
                self.state.statusMessage = nil
            }
            SFSpeechRecognizer.requestAuthorization { [weak self] newStatus in
                guard let self else { return }
                let currentGen = self.authRequestGenerationLock.withLock { $0 }
                guard currentGen == authGen else { return }

                if newStatus == .authorized {
                    self.startListeningAuthorized(expectedAuthGen: authGen)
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
    /// Uses an O(1) unfair-lock gate so disabled/paused states avoid ~50Hz queue dispatch & `CMSampleBuffer` retention.
    func appendAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        let shouldAccept = isAcceptingAudioLock.withLock { $0 }
        guard shouldAccept else { return }

        speechQueue.async { [weak self] in
            guard let self, self.isEnabledOnQueue, !self.isPausedOnQueue, let request = self.recognitionRequest else { return }
            request.appendAudioSampleBuffer(sampleBuffer)
        }
    }

    // MARK: - Internal Speech Session Management (strictly on speechQueue)

    private func syncAudioGateOnQueue() {
        let active = isEnabledOnQueue && !isPausedOnQueue && recognitionRequest != nil
        isAcceptingAudioLock.withLock { $0 = active }
    }

    private func startListeningAuthorized(expectedAuthGen: Int) {
        speechQueue.async { [weak self] in
            guard let self else { return }
            let currentGen = self.authRequestGenerationLock.withLock { $0 }
            guard currentGen == expectedAuthGen else { return }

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
            self.matcher.resetMissTracking()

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
        teardownRecognitionResources()
        guard isEnabledOnQueue, !isPausedOnQueue, let recognizer = recognizer, recognizer.isAvailable else {
            syncAudioGateOnQueue()
            return
        }

        sessionGeneration += 1
        let activeGen = sessionGeneration
        let now = CFAbsoluteTimeGetCurrent()
        sessionStartedAt = now
        lastTranscriptChangeAt = now
        lastRawTranscriptLength = 0
        matcher.resetForSessionRotation()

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
        syncAudioGateOnQueue()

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
        guard activeGen == sessionGeneration else { return }
        consecutiveErrorCount += 1
        let attempt = consecutiveErrorCount
        logger.debug("Speech task error (attempt \(attempt)): \(error.localizedDescription)")

        // Tear down dead request/task/timer immediately and advance generation to block any residual callbacks
        sessionGeneration += 1
        let scheduledGen = sessionGeneration
        teardownRecognitionResources()
        syncAudioGateOnQueue()

        if attempt > Self.maxConsecutiveErrors {
            // Circuit breaker: stop spinning and report honestly to the actor
            isEnabledOnQueue = false
            isPausedOnQueue = false
            syncAudioGateOnQueue()
            DispatchQueue.main.async {
                self.state.isEnabled = false
                self.state.isListening = false
                self.state.isPaused = false
                self.state.statusText = "语音跟随"
                self.state.statusMessage = "语音识别多次中断已自动暂停，请检查网络或中文离线语音包后重试"
            }
            return
        }

        let delay = Self.backoffDelays[min(attempt - 1, Self.backoffDelays.count - 1)]
        if attempt >= 2 {
            DispatchQueue.main.async {
                self.state.statusMessage = "语音识别波动，正在重连（\(attempt)/\(Self.maxConsecutiveErrors)）..."
            }
        }
        speechQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isEnabledOnQueue, !self.isPausedOnQueue, scheduledGen == self.sessionGeneration else { return }
            self.restartRecognitionSessionOnQueue()
        }
    }

    private func teardownRecognitionResources() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    // MARK: - Incremental Transcript Matching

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
        let supportsOffline = (recognizer?.supportsOnDeviceRecognition == true)
        DispatchQueue.main.async {
            if self.state.heardSnippet != snippet {
                self.state.heardSnippet = snippet
            }
            if self.state.statusMessage != nil && supportsOffline {
                self.state.statusMessage = nil
            }
        }

        guard !matcher.scriptTokens.isEmpty else { return }

        // Incremental tail window: tokenize raw ASR text directly without script syntax filtering
        let tailText = String(trimmed.suffix(24))
        let heardTokens = tokenizer.tokenizeRawTail(tailText)
        guard let decision = matcher.match(heardTokens: heardTokens, rawHeardLength: rawLen, now: now) else { return }

        DispatchQueue.main.async {
            var bumped = false
            if self.state.matchedUTF16Offset != decision.anchorUTF16Offset {
                self.state.matchedUTF16Offset = decision.anchorUTF16Offset
                bumped = true
            }
            if self.state.currentReadUTF16Offset != decision.readEndUTF16Offset {
                self.state.currentReadUTF16Offset = decision.readEndUTF16Offset
                bumped = true
            }
            if bumped {
                self.state.matchTokenVersion += 1
            }
        }
    }
}
