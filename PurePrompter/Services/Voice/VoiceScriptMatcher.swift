import Foundation

struct VoiceMatchDecision: Equatable {
    let matchedTokenIndex: Int
    let anchorUTF16Offset: Int
    let readEndUTF16Offset: Int
}

struct AlignmentScratchBuffers {
    var prevDP: [Double] = []
    var currDP: [Double] = []
    var prevCnt: [Int] = []
    var currCnt: [Int] = []

    mutating func ensureCapacity(_ size: Int) {
        if prevDP.count < size {
            prevDP = Array(repeating: 0.0, count: size)
            currDP = Array(repeating: 0.0, count: size)
            prevCnt = Array(repeating: 0, count: size)
            currCnt = Array(repeating: 0, count: size)
        }
    }
}

/// Pure-Foundation incremental 3-tier fuzzy subsequence matcher (Forward + NG Backtrack + Wide Anti-Stall)
/// using pre-allocated 1D rolling DP buffers for zero hot-path heap allocations.
final class VoiceScriptMatcher {
    private(set) var scriptTokens: [IndexedSpeechToken] = []
    private(set) var currentTokenIndex: Int = 0
    private(set) var lastMatchedHeardCount: Int = 0
    private(set) var lastMatchTime: CFAbsoluteTime = 0
    private(set) var consecutiveMissCount: Int = 0
    private(set) var pendingBacktrackCandidate: Int? = nil

    private var scratch = AlignmentScratchBuffers()

    init() {}

    func loadTokens(_ tokens: [IndexedSpeechToken], resetCursor: Bool, now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        scriptTokens = tokens
        if resetCursor {
            reset(now: now)
        } else if scriptTokens.isEmpty {
            currentTokenIndex = 0
        } else {
            currentTokenIndex = min(max(0, currentTokenIndex), scriptTokens.count - 1)
        }
    }

    func reset(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        currentTokenIndex = 0
        lastMatchedHeardCount = 0
        consecutiveMissCount = 0
        pendingBacktrackCandidate = nil
        lastMatchTime = now
    }

    func resetForSessionRotation() {
        lastMatchedHeardCount = 0
    }

    func resetMissTracking(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        consecutiveMissCount = 0
        pendingBacktrackCandidate = nil
        lastMatchTime = now
    }

    /// Moves cursor to the first spoken token at or after `utf16Offset` and returns the new read-dimming end offset.
    @discardableResult
    func syncCursorToUTF16Offset(_ utf16Offset: Int, now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Int? {
        guard !scriptTokens.isEmpty else { return nil }
        let newIdx: Int
        if let idx = scriptTokens.firstIndex(where: { $0.utf16Offset >= utf16Offset }) {
            newIdx = idx
        } else {
            newIdx = max(0, scriptTokens.count - 1)
        }
        currentTokenIndex = newIdx
        lastMatchedHeardCount = 0
        consecutiveMissCount = 0
        pendingBacktrackCandidate = nil
        lastMatchTime = now
        return newIdx > 0 ? scriptTokens[newIdx - 1].utf16EndOffset : 0
    }

    /// Evaluates the trailing heard tokens against the current script and returns a committed match if found.
    func match(
        heardTokens: [IndexedSpeechToken],
        rawHeardLength: Int,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) -> VoiceMatchDecision? {
        guard !scriptTokens.isEmpty, heardTokens.count >= 2 else { return nil }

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
            if fwdMatch.index >= currentTokenIndex || (currentTokenIndex - fwdMatch.index <= 2 && rawHeardLength > lastMatchedHeardCount) {
                return commitMatch(matchedIdx: fwdMatch.index, heardCount: rawHeardLength, now: now)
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
                    return commitMatch(matchedIdx: backMatch.index, heardCount: rawHeardLength, now: now)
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
                return commitMatch(matchedIdx: skipMatch.index, heardCount: rawHeardLength, now: now)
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
                return commitMatch(matchedIdx: globalMatch.index, heardCount: rawHeardLength, now: now)
            }
        }

        return nil
    }

    // MARK: - Window Search & Zero-Allocation Rolling 1D DP Alignment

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
        // Maximum possible windowLen is tail.count + 6; pre-size scratch once per window search
        scratch.ensureCapacity(tail.count + 7)

        for candidateEnd in range {
            let aligned = Self.scoreAlignment(
                tail: tail,
                script: scriptTokens,
                candidateEnd: candidateEnd,
                minScriptIndex: minScriptIdx,
                scratch: &scratch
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

    private func commitMatch(matchedIdx: Int, heardCount: Int, now: CFAbsoluteTime) -> VoiceMatchDecision {
        currentTokenIndex = matchedIdx
        lastMatchedHeardCount = heardCount
        lastMatchTime = now
        consecutiveMissCount = 0
        pendingBacktrackCandidate = nil

        // Scroll anchor trails 2 tokens behind latest spoken word for steady reading comfort
        let anchorIdx = max(0, matchedIdx - 2)
        let targetOffset = scriptTokens[anchorIdx].utf16Offset
        let readEndOffset = scriptTokens[matchedIdx].utf16EndOffset

        return VoiceMatchDecision(
            matchedTokenIndex: matchedIdx,
            anchorUTF16Offset: targetOffset,
            readEndUTF16Offset: readEndOffset
        )
    }

    /// Order-preserving fuzzy subsequence alignment ending at `candidateEnd`, using 4 pre-allocated
    /// 1D rolling buffers (zero heap allocations per candidate).
    static func scoreAlignment(
        tail: [IndexedSpeechToken],
        script: [IndexedSpeechToken],
        candidateEnd: Int,
        minScriptIndex: Int,
        scratch: inout AlignmentScratchBuffers
    ) -> (weightedHits: Double, matchedCount: Int, endMatched: Bool) {
        let spanStart = max(minScriptIndex, candidateEnd - tail.count - 5)
        let windowLen = candidateEnd - spanStart + 1
        guard windowLen >= 2, !tail.isEmpty else { return (0, 0, false) }

        let rows = tail.count
        let cols = windowLen
        scratch.ensureCapacity(cols + 1)

        for j in 0...cols {
            scratch.prevDP[j] = 0.0
            scratch.prevCnt[j] = 0
        }

        for i in 1...rows {
            let h = tail[i - 1]
            scratch.currDP[0] = 0.0
            scratch.currCnt[0] = 0

            for j in 1...cols {
                let s = script[spanStart + j - 1]
                let sim = tokenSimilarity(h, s)
                var best = scratch.prevDP[j]
                var bestC = scratch.prevCnt[j]

                let leftDP = scratch.currDP[j - 1]
                if leftDP > best {
                    best = leftDP
                    bestC = scratch.currCnt[j - 1]
                }
                if sim > 0 {
                    let diag = scratch.prevDP[j - 1] + sim
                    if diag > best {
                        best = diag
                        bestC = scratch.prevCnt[j - 1] + 1
                    }
                }
                scratch.currDP[j] = best
                scratch.currCnt[j] = bestC
            }

            swap(&scratch.prevDP, &scratch.currDP)
            swap(&scratch.prevCnt, &scratch.currCnt)
        }

        let lastSpoken = tail[rows - 1]
        let endSim = tokenSimilarity(lastSpoken, script[candidateEnd])
        let endMatched = endSim > 0
        let endBonus = endMatched ? 0.45 : 0.0

        return (scratch.prevDP[cols] + endBonus, scratch.prevCnt[cols], endMatched)
    }

    static func tokenSimilarity(_ a: IndexedSpeechToken, _ b: IndexedSpeechToken) -> Double {
        if a.char == b.char { return 1.0 }
        if !a.pinyin.isEmpty && a.pinyin == b.pinyin { return 0.88 }
        if let altA = a.altPinyin, !altA.isEmpty, altA == b.pinyin { return 0.78 }
        if let altB = b.altPinyin, !altB.isEmpty, altB == a.pinyin { return 0.78 }
        if !a.fuzzyPinyin.isEmpty && a.fuzzyPinyin == b.fuzzyPinyin { return 0.70 }
        return 0.0
    }
}
