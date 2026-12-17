import Foundation
import AVFoundation
import Speech
import os

/// Isolated observable state for Voice-Follow teleprompter so high-frequency partial speech updates
/// ONLY re-render the teleprompter overlay & tiny status pill (never MainCameraView!).
final class VoiceFollowState: ObservableObject {
    @Published var isEnabled: Bool = false
    @Published var isListening: Bool = false
    @Published var statusText: String = "语音跟随"
    @Published var heardSnippet: String = ""
    @Published var matchedUTF16Offset: Int = 0
    @Published var matchTokenVersion: Int = 0
    @Published var authError: String? = nil
}

private struct IndexedSpeechToken {
    let char: Character
    let pinyin: String
    let fuzzyPinyin: String
    let utf16Offset: Int
}

final class VoiceFollowEngine {
    private let logger = Logger(subsystem: "com.pureprompter.camera", category: "VoiceFollow")
    let state = VoiceFollowState()

    private let speechQueue = DispatchQueue(label: "com.pureprompter.voicefollow.queue", qos: .userInitiated)
    private let recognizer: SFSpeechRecognizer? = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))

    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var restartTimer: DispatchSourceTimer?

    private var isEnabledOnQueue: Bool = false
    private var scriptIDOnQueue: UUID?
    private var scriptTokens: [IndexedSpeechToken] = []
    private var contextualHints: [String] = []
    private var currentTokenIndex: Int = 0
    private var lastMatchedHeardCount: Int = 0
    private var sessionGeneration: Int = 0

    deinit {
        stopInternalSync()
    }

    // MARK: - Public API
    func updateScript(_ script: ScriptItem?) {
        let newID = script?.id
        let content = script?.content ?? ""
        speechQueue.async { [weak self] in
            guard let self else { return }
            let scriptChanged = (self.scriptIDOnQueue != newID)
            self.scriptIDOnQueue = newID
            self.scriptTokens = Self.tokenizeScript(content)
            self.contextualHints = Self.extractContextualHints(from: content)
            if scriptChanged {
                self.currentTokenIndex = 0
                self.lastMatchedHeardCount = 0
                DispatchQueue.main.async {
                    self.state.matchedUTF16Offset = 0
                    self.state.matchTokenVersion += 1
                }
            }
            if self.isEnabledOnQueue && scriptChanged {
                self.restartRecognitionSessionOnQueue()
            }
        }
    }

    func resetToTop() {
        speechQueue.async { [weak self] in
            guard let self else { return }
            self.currentTokenIndex = 0
            self.lastMatchedHeardCount = 0
            DispatchQueue.main.async {
                self.state.matchedUTF16Offset = 0
                self.state.matchTokenVersion += 1
            }
            if self.isEnabledOnQueue {
                self.restartRecognitionSessionOnQueue()
            }
        }
    }

    /// Seamlessly restarts the speech recognition task when a USB-C mic (e.g. DJI Mic) hot-plugs or unplugs
    /// so SFSpeechAudioBufferRecognitionRequest adapts immediately to the new audio stream format.
    func handleAudioRouteChanged() {
        speechQueue.async { [weak self] in
            guard let self, self.isEnabledOnQueue else { return }
            self.restartRecognitionSessionOnQueue()
        }
    }

    /// Called when the user manually scrubs the teleprompter so voice follow resumes from the new visible position.
    func syncCursorToUTF16Offset(_ utf16Offset: Int) {
        speechQueue.async { [weak self] in
            guard let self, !self.scriptTokens.isEmpty else { return }
            if let idx = self.scriptTokens.firstIndex(where: { $0.utf16Offset >= utf16Offset }) {
                self.currentTokenIndex = idx
            } else {
                self.currentTokenIndex = max(0, self.scriptTokens.count - 1)
            }
            self.lastMatchedHeardCount = 0
        }
    }

    /// Toggles voice follow on/off. Requests Speech Recognition permission ONLY on user tap (respects TCC iron rule #2).
    func setEnabled(_ enabled: Bool, script: ScriptItem?) {
        updateScript(script)

        guard enabled else {
            speechQueue.async { [weak self] in
                guard let self else { return }
                self.isEnabledOnQueue = false
                self.teardownRecognitionOnQueue()
                DispatchQueue.main.async {
                    self.state.isEnabled = false
                    self.state.isListening = false
                    self.state.statusText = "语音跟随"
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
            }
            SFSpeechRecognizer.requestAuthorization { [weak self] newStatus in
                guard let self else { return }
                if newStatus == .authorized {
                    self.startListeningAuthorized()
                } else {
                    DispatchQueue.main.async {
                        self.state.isEnabled = false
                        self.state.isListening = false
                        self.state.statusText = "语音跟随"
                        self.state.authError = "未开启「语音识别」权限，请前往「设置 → 原感提词 → 语音识别」开启"
                    }
                }
            }
        case .denied, .restricted:
            DispatchQueue.main.async {
                self.state.isEnabled = false
                self.state.isListening = false
                self.state.statusText = "语音跟随"
                self.state.authError = "「语音识别」权限已关闭，请前往「设置 → 原感提词 → 语音识别」开启"
            }
        @unknown default:
            break
        }
    }

    /// Thread-safe audio sample buffer hook called directly from CameraManager's audioDataQueue (zero AVAudioEngine conflict!).
    func appendAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        speechQueue.async { [weak self] in
            guard let self, self.isEnabledOnQueue, let request = self.recognitionRequest else { return }
            request.appendAudioSampleBuffer(sampleBuffer)
        }
    }

    // MARK: - Internal Speech Session Management (strictly on speechQueue)
    private func startListeningAuthorized() {
        speechQueue.async { [weak self] in
            guard let self else { return }
            guard let recognizer = self.recognizer, recognizer.isAvailable else {
                DispatchQueue.main.async {
                    self.state.isEnabled = false
                    self.state.isListening = false
                    self.state.statusText = "语音跟随"
                    self.state.authError = "中文离线语音识别当前不可用，请检查系统语言/听写设置"
                }
                return
            }

            self.isEnabledOnQueue = true
            DispatchQueue.main.async {
                self.state.authError = nil
                self.state.isEnabled = true
                self.state.isListening = true
                self.state.statusText = recognizer.supportsOnDeviceRecognition ? "离线跟读中" : "跟读中"
            }
            self.restartRecognitionSessionOnQueue()
        }
    }

    private func restartRecognitionSessionOnQueue() {
        teardownRecognitionOnQueue()
        guard isEnabledOnQueue, let recognizer = recognizer, recognizer.isAvailable else { return }

        sessionGeneration += 1
        let activeGen = sessionGeneration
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
                guard let self, self.isEnabledOnQueue, activeGen == self.sessionGeneration else { return }

                if let result {
                    let transcript = result.bestTranscription.formattedString
                    self.handleTranscriptOnQueue(transcript)
                    if result.isFinal {
                        self.restartRecognitionSessionOnQueue()
                        return
                    }
                }

                if let error {
                    self.logger.debug("Speech task ended/restarting: \(error.localizedDescription)")
                    // Seamless rolling restart after brief delay to avoid tight error loops
                    self.speechQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                        guard let self, self.isEnabledOnQueue, activeGen == self.sessionGeneration else { return }
                        self.restartRecognitionSessionOnQueue()
                    }
                }
            }
        }

        // Proactively rotate session every 48s before Apple's ~60s continuous dictation limit
        let timer = DispatchSource.makeTimerSource(queue: speechQueue)
        timer.schedule(deadline: .now() + 48.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.isEnabledOnQueue, activeGen == self.sessionGeneration else { return }
            self.restartRecognitionSessionOnQueue()
        }
        restartTimer = timer
        timer.resume()
    }

    private func teardownRecognitionOnQueue() {
        restartTimer?.cancel()
        restartTimer = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func stopInternalSync() {
        restartTimer?.cancel()
        restartTimer = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    // MARK: - Fuzzy Mandarin Pinyin Sliding-Window Matcher
    private func handleTranscriptOnQueue(_ transcript: String) {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let snippet = String(trimmed.suffix(16))
        DispatchQueue.main.async {
            if self.state.heardSnippet != snippet {
                self.state.heardSnippet = snippet
            }
        }

        guard !scriptTokens.isEmpty else { return }
        let heardTokens = Self.tokenizeScript(trimmed)
        guard heardTokens.count >= 2 else { return }

        // Use the trailing 3...10 spoken tokens to anchor current reading position
        let tailLen = min(heardTokens.count, 10)
        let tail = Array(heardTokens.suffix(tailLen))

        let searchStart = max(0, currentTokenIndex - 3)
        // Tight +18 char lookahead (~1.2 lines) prevents repeated words 2 lines below (e.g. "给孩子") from hijacking cursor
        let searchEnd = min(scriptTokens.count - 1, currentTokenIndex + 18)
        guard searchStart <= searchEnd else { return }

        var bestEndIndex: Int?
        var bestScore: Double = 0.0

        // Evaluate candidate anchor positions in the forward window
        for candidateEnd in searchStart...searchEnd {
            let matchResult = Self.scoreAlignment(
                tail: tail,
                script: scriptTokens,
                candidateEnd: candidateEnd,
                minScriptIndex: searchStart
            )
            guard matchResult.matchedCount >= 2 else { continue }
            let delta = candidateEnd - currentTokenIndex
            // Require a strong 4-char match for any forward jump >6 chars (blocks repeated 2-3 char phrases!)
            if delta > 6 && matchResult.matchedCount < 4 { continue }
            let ratio = matchResult.weightedHits / Double(tail.count)
            let minRequiredRatio = delta > 6 ? 0.68 : (tail.count <= 3 ? 0.62 : 0.50)
            guard ratio >= minRequiredRatio || (delta <= 6 && matchResult.matchedCount >= 4) else { continue }

            // Stronger forward distance bias prefers continuous reading over jumping ahead
            let distancePenalty: Double
            if delta < 0 {
                distancePenalty = Double(-delta) * 0.16
            } else {
                distancePenalty = Double(delta) * 0.035
            }

            let totalScore = matchResult.weightedHits - distancePenalty
            if totalScore > bestScore {
                bestScore = totalScore
                bestEndIndex = candidateEnd
            }
        }

        guard let matchedIdx = bestEndIndex else { return }

        // Prevent accidental backward jitter on partial rewrites, while allowing smooth forward tracking
        if matchedIdx >= currentTokenIndex || (currentTokenIndex - matchedIdx <= 2 && heardTokens.count > lastMatchedHeardCount) {
            currentTokenIndex = matchedIdx
            lastMatchedHeardCount = heardTokens.count
            // Trail anchor 2 tokens behind latest spoken word; combined with Line-2 yellow guide band,
            // Line 1 always stays visible as a full-line safety buffer above the active reading line!
            let anchorIdx = max(0, matchedIdx - 2)
            let targetOffset = scriptTokens[anchorIdx].utf16Offset
            DispatchQueue.main.async {
                if self.state.matchedUTF16Offset != targetOffset {
                    self.state.matchedUTF16Offset = targetOffset
                    self.state.matchTokenVersion += 1
                }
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
    ) -> (weightedHits: Double, matchedCount: Int) {
        let spanStart = max(minScriptIndex, candidateEnd - tail.count - 5)
        let windowLen = candidateEnd - spanStart + 1
        guard windowLen >= 2 else { return (0, 0) }

        // Compact DP (max 10 x 16) for highest-scoring order-preserving match ending near candidateEnd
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

        // Bonus if the very last spoken token matches at or within 1 char of candidateEnd
        let lastSpoken = tail[rows - 1]
        let endSim = tokenSimilarity(lastSpoken, script[candidateEnd])
        let endBonus = endSim > 0 ? 0.45 : 0.0

        return (dp[rows][cols] + endBonus, cnt[rows][cols])
    }

    private static func tokenSimilarity(_ a: IndexedSpeechToken, _ b: IndexedSpeechToken) -> Double {
        if a.char == b.char { return 1.0 }
        if !a.pinyin.isEmpty && a.pinyin == b.pinyin { return 0.88 }
        if !a.fuzzyPinyin.isEmpty && a.fuzzyPinyin == b.fuzzyPinyin { return 0.72 }
        return 0.0
    }

    // MARK: - Chinese + Pinyin Normalization
    private static func tokenizeScript(_ text: String) -> [IndexedSpeechToken] {
        var tokens: [IndexedSpeechToken] = []
        tokens.reserveCapacity(text.count)

        var utf16Pos = 0
        for ch in text {
            let step = ch.utf16.count
            if isSpeechMeaningful(ch) {
                let raw = String(ch).lowercased()
                let py = toToneStrippedPinyin(raw)
                let fuzzy = normalizeFuzzyPinyin(py)
                tokens.append(IndexedSpeechToken(
                    char: Character(raw),
                    pinyin: py,
                    fuzzyPinyin: fuzzy,
                    utf16Offset: utf16Pos
                ))
            }
            utf16Pos += step
        }
        return tokens
    }

    private static func isSpeechMeaningful(_ ch: Character) -> Bool {
        for scalar in ch.unicodeScalars {
            // CJK Unified Ideographs
            if (0x4E00...0x9FFF).contains(scalar.value) { return true }
            if CharacterSet.alphanumerics.contains(scalar) { return true }
        }
        return false
    }

    private static func toToneStrippedPinyin(_ s: String) -> String {
        let mutable = NSMutableString(string: s) as CFMutableString
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        let str = (mutable as String).lowercased()
        return str.filter { $0.isLetter || $0.isNumber }
    }

    /// Normalizes common Mandarin pronunciation confusions (flat/retroflex & front/back nasal)
    /// so dictation typos still match the intended script syllable.
    private static func normalizeFuzzyPinyin(_ py: String) -> String {
        var out = py
        if out.hasPrefix("zh") {
            out = "z" + out.dropFirst(2)
        } else if out.hasPrefix("ch") {
            out = "c" + out.dropFirst(2)
        } else if out.hasPrefix("sh") {
            out = "s" + out.dropFirst(2)
        }
        if out.hasSuffix("ang") {
            out = String(out.dropLast())
        } else if out.hasSuffix("eng") {
            out = String(out.dropLast())
        } else if out.hasSuffix("ing") {
            out = String(out.dropLast())
        }
        return out
    }

    /// Extracts short script clauses/keywords as contextual hints to bias Apple's speech recognizer
    /// toward product names (e.g. 哈药、朴雪、钙铁锌、红参黄芪阿胶饮).
    private static func extractContextualHints(from text: String) -> [String] {
        let separators = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
        let rawClauses = text.components(separatedBy: separators)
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
                // Slice longer clauses into overlapping 4-char chunks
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
