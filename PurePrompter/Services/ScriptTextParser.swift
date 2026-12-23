import Foundation

/// Classification of each contiguous text span inside `ParsedScript.displayText`.
enum ScriptSegmentKind: Equatable, Hashable {
    /// Normal spoken dialogue (included in voice-follow matching & spoken char count).
    case spoken
    /// Short inline correction/emphasis marker such as `【都是】` or `【每一支】` from shoot-prep workflow
    /// (inner text IS spoken and highlighted visually; brackets themselves are ignored in matching & count).
    case emphasis
    /// Line-leading speaker/role prefix such as `演员：` / `旁白：` / `画外音：`
    /// (rendered dimmed, excluded from voice-follow matching & spoken char count).
    case rolePrefix
    /// Inline or standalone stage/camera/action direction such as `（举起产品）` / `(微笑)` / `【近景摇瓶】`
    /// (rendered dimmed, excluded from voice-follow matching & spoken char count).
    case stageDirection

    /// Whether this segment represents words the actor actually speaks aloud.
    var isSpokenTrack: Bool {
        self == .spoken || self == .emphasis
    }
}

struct ParsedScriptSegment: Equatable {
    let kind: ScriptSegmentKind
    let text: String
    /// Exact UTF-16 range inside `ParsedScript.displayText`.
    let utf16Range: NSRange
}

struct SpokenCharacterPoint: Equatable {
    let char: Character
    /// Exact UTF-16 start offset inside `ParsedScript.displayText`.
    let utf16Offset: Int
    /// Exact UTF-16 code unit length of `char` (1 for BMP, 2 for surrogate pairs).
    let utf16Length: Int
}

/// Unified single-source-of-truth representation shared by `ScriptItem`, `TeleprompterOverlayView`,
/// and `VoiceFollowEngine` so UI rendering ranges and speech-recognition offsets never drift.
struct ParsedScript: Equatable {
    /// Normalized text (CRLF -> LF, trimmed outer whitespace/newlines) used identically by UITextView and VoiceFollowEngine.
    let displayText: String
    /// Contiguous, non-overlapping segments covering every UTF-16 unit of `displayText`.
    let segments: [ParsedScriptSegment]
    /// UTF-16 range of the opening spoken hook (first paragraph containing spoken dialogue), relative to `displayText`.
    let hookUTF16Range: NSRange?
    /// Ordered spoken characters (CJK / letters / digits) with exact UTF-16 coordinates inside `displayText`.
    /// Excludes `.rolePrefix`, `.stageDirection`, punctuation, brackets, and whitespace.
    let spokenCharacterMap: [SpokenCharacterPoint]
    /// Effective number of characters the actor needs to speak aloud.
    let spokenCharCount: Int
    /// Estimated speaking duration in seconds at ~3.5 chars/sec (information-flow ad pacing).
    let estimatedSeconds: Int
    /// Human-readable duration label, e.g. `"约32秒"` or `"约1分40秒"`.
    let formattedDuration: String

    static let empty = ParsedScript(
        displayText: "",
        segments: [],
        hookUTF16Range: nil,
        spokenCharacterMap: [],
        spokenCharCount: 0,
        estimatedSeconds: 0,
        formattedDuration: "0秒"
    )
}

private final class ParsedScriptCacheBox {
    let value: ParsedScript
    init(_ value: ParsedScript) {
        self.value = value
    }
}

/// Pure-Foundation parser shared across ScriptItem, TeleprompterOverlayView, and VoiceFollowEngine.
///
/// Parsing rules (never drops characters inside `displayText`):
/// 1. Leading speaker/role prefix at the beginning of a line (1...12 chars followed by `：` or `:`,
///    excluding URLs, pure timestamps, step markers, and spoken lead-in words) -> `.rolePrefix`.
/// 2. Full-width `（...）` and half-width `(...)` inline spans (supports nested parentheses) -> `.stageDirection`.
/// 3. Full-width `【...】` and half-width `[...]` spans:
///    - Standalone line (only content on the line besides optional role prefix), OR
///    - Inner text contains stage/camera/production keywords (case-insensitive), OR
///    - Inner text > 8 characters -> `.stageDirection`.
///    - Otherwise (short inline typo-fix or highlight word like `【都是】`, `【每一支】`) -> `.emphasis`.
/// 4. Everything else -> `.spoken`.
enum ScriptTextParser {
    private static let stageKeywords: [String] = [
        "画面", "动作", "景别", "特写", "近景", "中景", "远景", "全景", "俯拍", "仰拍",
        "空镜", "转场", "停顿", "字幕", "花字", "贴片", "BGM", "音效", "音乐",
        "镜头", "切换", "展示", "举瓶", "举起", "拿着", "摇匀", "倒出", "撕开", "配料表",
        "包装", "产品", "微笑", "点头", "指向", "看镜头", "尾口", "2版", "二版",
        "钩子", "痛点", "CTA", "口播", "画外音", "旁白", "备注", "提示", "道具", "服装", "场景"
    ]

    /// High-confidence whitelist of known speaker/role prefixes (optionally followed by a short identifier suffix such as `A`/`1`/`甲`).
    /// Arbitrary unknown `标签：内容` (e.g. `核心成分：红参`, `适用人群：成人`, `食用方法：每日两次`) remain `.spoken`.
    private static let knownRolePrefixes: Set<String> = [
        "演员", "旁白", "画外音", "口播", "主播", "主持人", "达人",
        "女声", "男声", "女生", "男生", "女主", "男主",
        "配音", "客服", "医生", "专家", "老师", "老板",
        "顾客", "用户", "博主", "嘉宾", "解说", "字幕"
    ]

    private static let knownRolePrefixesByLengthDesc: [String] = knownRolePrefixes.sorted { $0.count > $1.count }

    private static let roleSuffixRegex = try! NSRegularExpression(
        pattern: #"^[A-Za-z0-9甲乙丙丁一二三四五六七八九十#\-]{1,3}$"#
    )

    /// High-frequency spoken lead-in phrases followed by `：` / `:` that must NOT be stripped as speaker role prefixes.
    private static let spokenLeadInPrefixes: Set<String> = [
        "记住", "记住啊", "注意", "注意看", "注意听", "重点", "重点是", "重点来",
        "比如", "比如说", "比方", "比方说", "例如", "总结", "提示", "温馨提示",
        "核心", "关键", "秘诀", "技巧", "结论", "建议", "提醒", "说明", "其实", "切记", "别忘了"
    ]

    private static let stepMarkerRegex = try! NSRegularExpression(
        pattern: #"^第[0-9一二三四五六七八九十两百]+[步点个条招天周月瓶支盒罐袋次遍]$"#
    )

    private static let rolePrefixForbiddenChars = CharacterSet(charactersIn: "，。！？、；\"'“”‘’（）()【】[]<>《》/\\")

    private static let parseCache: NSCache<NSString, ParsedScriptCacheBox> = {
        let cache = NSCache<NSString, ParsedScriptCacheBox>()
        cache.countLimit = 128
        return cache
    }()

    static func clearCache() {
        parseCache.removeAllObjects()
    }

    static func parse(_ rawContent: String) -> ParsedScript {
        if rawContent.isEmpty {
            return .empty
        }
        let cacheKey = rawContent as NSString
        if let cached = parseCache.object(forKey: cacheKey) {
            return cached.value
        }

        let parsed = parseUncached(rawContent)
        parseCache.setObject(ParsedScriptCacheBox(parsed), forKey: cacheKey)
        return parsed
    }

    private static func parseUncached(_ rawContent: String) -> ParsedScript {
        let normalized = rawContent
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !normalized.isEmpty else { return .empty }

        var rawSegments: [ParsedScriptSegment] = []
        let lines = normalized.components(separatedBy: "\n")
        var currentUTF16Offset = 0

        for (lineIdx, line) in lines.enumerated() {
            if !line.isEmpty {
                let lineSegments = parseLine(line, baseUTF16Offset: currentUTF16Offset)
                rawSegments.append(contentsOf: lineSegments)
                currentUTF16Offset += line.utf16.count
            }
            if lineIdx < lines.count - 1 {
                let newlineRange = NSRange(location: currentUTF16Offset, length: 1)
                rawSegments.append(ParsedScriptSegment(kind: .spoken, text: "\n", utf16Range: newlineRange))
                currentUTF16Offset += 1
            }
        }

        // Merge adjacent segments of identical kind to keep AttributedString building lean
        let segments = mergeAdjacentSegments(rawSegments)

        // Build spokenCharacterMap with exact UTF-16 offsets matching `displayText`
        var spokenMap: [SpokenCharacterPoint] = []
        spokenMap.reserveCapacity(normalized.count)

        for seg in segments where seg.kind.isSpokenTrack {
            var offset = seg.utf16Range.location
            for ch in seg.text {
                let len = ch.utf16.count
                if seg.kind == .emphasis && (ch == "【" || ch == "】" || ch == "[" || ch == "]") {
                    offset += len
                    continue
                }
                if isSpokenWordCharacter(ch) {
                    spokenMap.append(SpokenCharacterPoint(char: ch, utf16Offset: offset, utf16Length: len))
                }
                offset += len
            }
        }

        let hookRange = computeHookUTF16Range(in: normalized, segments: segments)
        let spokenCount = spokenMap.count
        let estSeconds = spokenCount == 0 ? 0 : max(5, Int((Double(spokenCount) / 3.5).rounded()))
        let formatted = formatDuration(seconds: estSeconds)

        return ParsedScript(
            displayText: normalized,
            segments: segments,
            hookUTF16Range: hookRange,
            spokenCharacterMap: spokenMap,
            spokenCharCount: spokenCount,
            estimatedSeconds: estSeconds,
            formattedDuration: formatted
        )
    }

    /// Extracts spoken word character points directly from raw ASR transcript text WITHOUT applying
    /// script syntax rules (role prefixes / stage directions), so colons or brackets emitted by
    /// SFSpeechRecognizer never strip spoken words.
    static func extractRawSpokenPoints(from rawText: String) -> [SpokenCharacterPoint] {
        guard !rawText.isEmpty else { return [] }
        var points: [SpokenCharacterPoint] = []
        points.reserveCapacity(rawText.count)
        var offset = 0
        for ch in rawText {
            let len = ch.utf16.count
            if isSpokenWordCharacter(ch) {
                points.append(SpokenCharacterPoint(char: ch, utf16Offset: offset, utf16Length: len))
            }
            offset += len
        }
        return points
    }

    static func formatDuration(seconds: Int) -> String {
        guard seconds > 0 else { return "0秒" }
        if seconds < 60 {
            return "约\(seconds)秒"
        }
        let mins = seconds / 60
        let secs = seconds % 60
        if secs == 0 {
            return "约\(mins)分钟"
        }
        return "约\(mins)分\(secs)秒"
    }

    // MARK: - Line Parsing

    private static func parseLine(_ line: String, baseUTF16Offset: Int) -> [ParsedScriptSegment] {
        var result: [ParsedScriptSegment] = []
        var cursor = line.startIndex
        var utf16Cursor = baseUTF16Offset

        // 1. Check optional line-leading role prefix (e.g. "演员：", "旁白：")
        if let roleEnd = matchRolePrefixEnd(in: line) {
            let roleText = String(line[cursor..<roleEnd])
            let roleLen = roleText.utf16.count
            result.append(ParsedScriptSegment(
                kind: .rolePrefix,
                text: roleText,
                utf16Range: NSRange(location: utf16Cursor, length: roleLen)
            ))
            cursor = roleEnd
            utf16Cursor += roleLen
        }

        let remainder = line[cursor...]
        let trimmedRemainder = remainder.trimmingCharacters(in: .whitespaces)
        let isSingleStandaloneBracketLine: Bool = {
            if trimmedRemainder.hasPrefix("【") && trimmedRemainder.hasSuffix("】") {
                let inner = trimmedRemainder.dropFirst().dropLast()
                return !inner.contains("【") && !inner.contains("】")
            }
            if trimmedRemainder.hasPrefix("[") && trimmedRemainder.hasSuffix("]") {
                let inner = trimmedRemainder.dropFirst().dropLast()
                return !inner.contains("[") && !inner.contains("]")
            }
            return false
        }()

        // 2. Scan inline brackets/parentheses on the remaining line
        var spokenStart = cursor
        var spokenStartUTF16 = utf16Cursor
        var idx = cursor
        var currentUTF16 = utf16Cursor

        while idx < line.endIndex {
            let ch = line[idx]
            if let closer = closingDelimiter(for: ch) {
                if let closeIdx = findMatchingClose(
                    in: line,
                    from: line.index(after: idx),
                    opener: ch,
                    closer: closer
                ) {
                    // Flush preceding spoken text
                    if spokenStart < idx {
                        let spokenText = String(line[spokenStart..<idx])
                        let spokenLen = spokenText.utf16.count
                        result.append(ParsedScriptSegment(
                            kind: .spoken,
                            text: spokenText,
                            utf16Range: NSRange(location: spokenStartUTF16, length: spokenLen)
                        ))
                    }

                    let afterClose = line.index(after: closeIdx)
                    let bracketText = String(line[idx..<afterClose])
                    let bracketLen = bracketText.utf16.count
                    let innerText = String(line[line.index(after: idx)..<closeIdx])
                    let kind = classifyBracketSpan(
                        opener: ch,
                        innerText: innerText,
                        isStandaloneLine: isSingleStandaloneBracketLine
                    )

                    result.append(ParsedScriptSegment(
                        kind: kind,
                        text: bracketText,
                        utf16Range: NSRange(location: currentUTF16, length: bracketLen)
                    ))

                    idx = afterClose
                    currentUTF16 += bracketLen
                    spokenStart = idx
                    spokenStartUTF16 = currentUTF16
                    continue
                }
            }

            currentUTF16 += ch.utf16.count
            idx = line.index(after: idx)
        }

        // Flush trailing spoken text
        if spokenStart < line.endIndex {
            let spokenText = String(line[spokenStart..<line.endIndex])
            let spokenLen = spokenText.utf16.count
            result.append(ParsedScriptSegment(
                kind: .spoken,
                text: spokenText,
                utf16Range: NSRange(location: spokenStartUTF16, length: spokenLen)
            ))
        }

        return result
    }

    private static func matchRolePrefixEnd(in line: String) -> String.Index? {
        var idx = line.startIndex
        // Skip leading horizontal spaces
        while idx < line.endIndex && (line[idx] == " " || line[idx] == "\t" || line[idx] == "\u{3000}") {
            idx = line.index(after: idx)
        }
        let labelStart = idx
        var charCount = 0

        while idx < line.endIndex && charCount <= 12 {
            let ch = line[idx]
            if ch == "：" || ch == ":" {
                guard charCount >= 1 else { return nil }
                let label = String(line[labelStart..<idx])
                let lower = label.lowercased()
                // Avoid URLs (http://, https://)
                if lower == "http" || lower == "https" { return nil }
                // Avoid pure numbers / timestamps like 00:15 or ratios like 3:1
                if label.allSatisfy({ $0.isNumber }) { return nil }
                // Avoid high-frequency spoken lead-in phrases (e.g. "记住：", "重点：", "注意：")
                if spokenLeadInPrefixes.contains(label) { return nil }
                // Avoid spoken step markers (e.g. "第1步：", "第一步：", "第二点：")
                let nsLabel = label as NSString
                if stepMarkerRegex.firstMatch(in: label, range: NSRange(location: 0, length: nsLabel.length)) != nil {
                    return nil
                }
                // Avoid sentences with internal punctuation or brackets
                if label.unicodeScalars.contains(where: { rolePrefixForbiddenChars.contains($0) }) {
                    return nil
                }
                // Only match high-confidence known speaker roles (optionally with short suffix like `演员A` / `达人1`)
                guard isKnownRoleLabel(label) else { return nil }

                var afterColon = line.index(after: idx)
                // Consume optional horizontal spaces right after colon
                while afterColon < line.endIndex && (line[afterColon] == " " || line[afterColon] == "\t") {
                    afterColon = line.index(after: afterColon)
                }
                return afterColon
            }
            if ch.isWhitespace { return nil }
            charCount += 1
            idx = line.index(after: idx)
        }
        return nil
    }

    private static func isKnownRoleLabel(_ label: String) -> Bool {
        if knownRolePrefixes.contains(label) {
            return true
        }
        for base in knownRolePrefixesByLengthDesc {
            if label.hasPrefix(base) {
                let suffix = String(label.dropFirst(base.count))
                guard !suffix.isEmpty, suffix.count <= 3 else { continue }
                let nsSuffix = suffix as NSString
                if roleSuffixRegex.firstMatch(in: suffix, range: NSRange(location: 0, length: nsSuffix.length)) != nil {
                    return true
                }
            }
        }
        return false
    }

    private static func closingDelimiter(for opener: Character) -> Character? {
        switch opener {
        case "（": return "）"
        case "(": return ")"
        case "【": return "】"
        case "[": return "]"
        default: return nil
        }
    }

    /// Finds matching closing bracket while tracking nesting depth (supports e.g. `（举起产品（蓝瓶）展示）`).
    private static func findMatchingClose(
        in line: String,
        from start: String.Index,
        opener: Character,
        closer: Character
    ) -> String.Index? {
        var idx = start
        var depth = 1
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == opener {
                depth += 1
            } else if ch == closer {
                depth -= 1
                if depth == 0 {
                    return idx
                }
            }
            idx = line.index(after: idx)
        }
        return nil
    }

    private static func classifyBracketSpan(
        opener: Character,
        innerText: String,
        isStandaloneLine: Bool
    ) -> ScriptSegmentKind {
        // Parentheses (...) / （...） are always stage/action directions
        if opener == "（" || opener == "(" {
            return .stageDirection
        }

        // Square brackets 【...】 / [...]
        let trimmed = innerText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || isStandaloneLine || trimmed.count > 8 {
            return .stageDirection
        }
        for keyword in stageKeywords {
            if trimmed.localizedCaseInsensitiveContains(keyword) {
                return .stageDirection
            }
        }
        return .emphasis
    }

    private static func mergeAdjacentSegments(_ input: [ParsedScriptSegment]) -> [ParsedScriptSegment] {
        guard !input.isEmpty else { return [] }
        var merged: [ParsedScriptSegment] = []
        merged.reserveCapacity(input.count)

        for seg in input {
            if let last = merged.last,
               last.kind == seg.kind,
               last.utf16Range.location + last.utf16Range.length == seg.utf16Range.location {
                let combined = ParsedScriptSegment(
                    kind: last.kind,
                    text: last.text + seg.text,
                    utf16Range: NSRange(
                        location: last.utf16Range.location,
                        length: last.utf16Range.length + seg.utf16Range.length
                    )
                )
                merged[merged.count - 1] = combined
            } else {
                merged.append(seg)
            }
        }
        return merged
    }

    /// Computes the UTF-16 range of the opening spoken hook (first paragraph containing spoken dialogue).
    private static func computeHookUTF16Range(
        in displayText: String,
        segments: [ParsedScriptSegment]
    ) -> NSRange? {
        // Find the first segment containing actual spoken word characters
        guard let firstSpokenSeg = segments.first(where: { seg in
            seg.kind.isSpokenTrack && seg.text.contains(where: { isSpokenWordCharacter($0) })
        }) else {
            return nil
        }

        let nsText = displayText as NSString
        let totalLen = nsText.length
        let startLoc = firstSpokenSeg.utf16Range.location
        guard startLoc < totalLen else { return nil }

        // Find end of this line/paragraph (first newline after startLoc)
        let searchRange = NSRange(location: startLoc, length: totalLen - startLoc)
        let newlineRange = nsText.range(of: "\n", options: [], range: searchRange)
        let endLoc = (newlineRange.location != NSNotFound) ? newlineRange.location : totalLen
        guard endLoc > startLoc else { return nil }

        return NSRange(location: startLoc, length: endLoc - startLoc)
    }

    static func isSpokenWordCharacter(_ ch: Character) -> Bool {
        for scalar in ch.unicodeScalars {
            let v = scalar.value
            // CJK Unified Ideographs + Extensions
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0x20000...0x2A6DF).contains(v) {
                return true
            }
            // ASCII letters & digits (and full-width digits/letters)
            if CharacterSet.alphanumerics.contains(scalar) {
                return true
            }
        }
        return false
    }
}
