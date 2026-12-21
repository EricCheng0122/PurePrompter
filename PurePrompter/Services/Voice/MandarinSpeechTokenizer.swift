import Foundation

struct IndexedSpeechToken: Equatable {
    let char: Character
    let pinyin: String
    let fuzzyPinyin: String
    let altPinyin: String?
    let utf16Offset: Int
    let utf16EndOffset: Int
}

/// Pure-Foundation Mandarin phonetic tokenizer with phrase-level polyphone overrides,
/// bidirectional number/unit expansion, and bounded per-instance pinyin caches (zero lock when used on `speechQueue`).
final class MandarinSpeechTokenizer {
    private static let compiledPolyphoneOverrides: [(chars: [Character], pinyins: [String])] = [
        ("红参", ["hong", "shen"]),
        ("人参", ["ren", "shen"]),
        ("西洋参", ["xi", "yang", "shen"]),
        ("党参", ["dang", "shen"]),
        ("海参", ["hai", "shen"]),
        ("丹参", ["dan", "shen"]),
        ("阿胶", ["e", "jiao"]),
        ("薄荷", ["bo", "he"]),
        ("便秘", ["bian", "mi"]),
        ("咀嚼", ["ju", "jue"]),
        ("血脂", ["xue", "zhi"]),
        ("调理", ["tiao", "li"]),
        ("重磅", ["zhong", "bang"]),
        ("重要", ["zhong", "yao"]),
        ("成长", ["cheng", "zhang"]),
        ("长大", ["zhang", "da"]),
        ("银行", ["yin", "hang"]),
        ("行业", ["hang", "ye"]),
        ("划算", ["hua", "suan"]),
        ("便宜", ["pian", "yi"])
    ].map { (Array($0.0), $0.1) }

    private static let letterAltPinyin: [Character: String] = [
        "a": "ei", "b": "bi", "c": "xi", "d": "di", "e": "yi",
        "g": "ji", "k": "kei", "p": "pi", "t": "ti", "v": "wei"
    ]

    private static let chineseDigitMap: [(char: Character, py: String)] = [
        ("零", "ling"), ("一", "yi"), ("二", "er"), ("三", "san"), ("四", "si"),
        ("五", "wu"), ("六", "liu"), ("七", "qi"), ("八", "ba"), ("九", "jiu")
    ]

    private static let maxPhraseCacheEntries = 512
    private static let maxSingleCacheEntries = 1024

    private var phrasePinyinCache: [String: [String]] = [:]
    private var singlePinyinCache: [String: String] = [:]

    init() {}

    func clearCaches() {
        phrasePinyinCache.removeAll(keepingCapacity: false)
        singlePinyinCache.removeAll(keepingCapacity: false)
    }

    /// Builds speech tokens directly from `ParsedScript.spokenCharacterMap` (100% shared UTF-16 coordinates).
    func buildTokens(from parsed: ParsedScript) -> [IndexedSpeechToken] {
        buildTokens(fromPoints: parsed.spokenCharacterMap, sourceText: parsed.displayText)
    }

    /// Lightweight incremental tokenizer for the trailing snippet of Apple Speech's partial transcript.
    /// Intentionally bypasses `ScriptTextParser.parse` so colons/brackets emitted by ASR never drop spoken words.
    func tokenizeRawTail(_ tailText: String) -> [IndexedSpeechToken] {
        let points = ScriptTextParser.extractRawSpokenPoints(from: tailText)
        return buildTokens(fromPoints: points, sourceText: tailText)
    }

    private func buildTokens(fromPoints map: [SpokenCharacterPoint], sourceText: String) -> [IndexedSpeechToken] {
        guard !map.isEmpty else { return [] }
        let nsDisplay = sourceText as NSString
        let displayLen = nsDisplay.length

        var tokens: [IndexedSpeechToken] = []
        tokens.reserveCapacity(map.count + 16)

        var i = 0
        var prevWasDigit = false
        while i < map.count {
            let pt = map[i]

            // 1. Contiguous CJK phrase run -> phrase-level CFStringTransform preserves polyphones
            if Self.isCJK(pt.char) {
                var j = i + 1
                while j < map.count && Self.isCJK(map[j].char) && map[j].utf16Offset == map[j - 1].utf16Offset + map[j - 1].utf16Length {
                    j += 1
                }
                let slice = Array(map[i..<j])
                appendCJKPhraseTokens(slice, into: &tokens)
                prevWasDigit = false
                i = j
                continue
            }

            // 2. Contiguous ASCII digit run (including optional decimal `.` and trailing `%` in sourceText)
            if Self.isASCIIDigit(pt.char) {
                var j = i + 1
                var numberStr = String(pt.char)
                var hasDecimal = false
                var endUTF16 = pt.utf16Offset + pt.utf16Length

                while j < map.count && Self.isASCIIDigit(map[j].char) {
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

                // Check for immediate `%` or `％` after number in sourceText
                var isPercent = false
                if endUTF16 < displayLen {
                    let nextUnit = nsDisplay.character(at: endUTF16)
                    if nextUnit == 0x25 || nextUnit == 0xFF05 { // '%' or '％'
                        isPercent = true
                        endUTF16 += 1
                    }
                }

                Self.appendExpandedNumberTokens(
                    numberString: numberStr,
                    isPercent: isPercent,
                    utf16Start: pt.utf16Offset,
                    utf16End: endUTF16,
                    into: &tokens
                )
                prevWasDigit = !isPercent
                i = j
                continue
            }

            // 3. Contiguous ASCII Latin letters (e.g. ml, mg, g, VC, DHA, pH)
            if Self.isASCIILetter(pt.char) {
                var j = i + 1
                var rawWord = String(pt.char)
                var endUTF16 = pt.utf16Offset + pt.utf16Length
                while j < map.count && Self.isASCIILetter(map[j].char) && map[j].utf16Offset == map[j - 1].utf16Offset + map[j - 1].utf16Length {
                    rawWord.append(map[j].char)
                    endUTF16 = map[j].utf16Offset + map[j].utf16Length
                    j += 1
                }
                let word = rawWord.lowercased()

                // Expand common ad unit abbreviations so spoken "毫升" / "毫克" / "克" aligns with "ml" / "mg" / "g"
                if word == "ml" {
                    Self.appendWordAlias([("毫", "hao"), ("升", "sheng")], utf16Start: pt.utf16Offset, utf16End: endUTF16, into: &tokens)
                } else if word == "mg" {
                    Self.appendWordAlias([("毫", "hao"), ("克", "ke")], utf16Start: pt.utf16Offset, utf16End: endUTF16, into: &tokens)
                } else if rawWord == "g" && prevWasDigit {
                    Self.appendWordAlias([("克", "ke")], utf16Start: pt.utf16Offset, utf16End: endUTF16, into: &tokens)
                } else {
                    for k in i..<j {
                        let p = map[k]
                        let lower = String(p.char).lowercased()
                        let ch = Character(lower)
                        tokens.append(IndexedSpeechToken(
                            char: ch,
                            pinyin: lower,
                            fuzzyPinyin: lower,
                            altPinyin: Self.letterAltPinyin[ch],
                            utf16Offset: p.utf16Offset,
                            utf16EndOffset: p.utf16Offset + p.utf16Length
                        ))
                    }
                }
                prevWasDigit = false
                i = j
                continue
            }

            // 4. Other alphanumeric (e.g. full-width digits/letters)
            let raw = String(pt.char).lowercased()
            let py = toToneStrippedPinyinSingle(raw)
            tokens.append(IndexedSpeechToken(
                char: Character(raw),
                pinyin: py,
                fuzzyPinyin: Self.normalizeFuzzyPinyin(py),
                altPinyin: nil,
                utf16Offset: pt.utf16Offset,
                utf16EndOffset: pt.utf16Offset + pt.utf16Length
            ))
            prevWasDigit = false
            i += 1
        }

        return tokens
    }

    private func appendCJKPhraseTokens(_ points: [SpokenCharacterPoint], into tokens: inout [IndexedSpeechToken]) {
        guard !points.isEmpty else { return }
        let phrase = String(points.map(\.char))
        var syllables = phrasePinyinSyllables(phrase, expectedCount: points.count)

        // Apply precompiled targeted domain polyphone phrase overrides
        let chars = points.map(\.char)
        for entry in Self.compiledPolyphoneOverrides {
            let target = entry.chars
            guard target.count == entry.pinyins.count, target.count <= chars.count else { continue }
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
                        syllables[start + offset] = entry.pinyins[offset]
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
                fuzzyPinyin: Self.normalizeFuzzyPinyin(py),
                altPinyin: nil,
                utf16Offset: pt.utf16Offset,
                utf16EndOffset: pt.utf16Offset + pt.utf16Length
            ))
        }
    }

    private func phrasePinyinSyllables(_ phrase: String, expectedCount: Int) -> [String] {
        if let cached = phrasePinyinCache[phrase], cached.count == expectedCount {
            return cached
        }

        let mutable = NSMutableString(string: phrase) as CFMutableString
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        let latin = (mutable as String).lowercased()
        let parts = latin
            .components(separatedBy: .whitespacesAndNewlines)
            .map { $0.filter { $0.isLetter || $0.isNumber } }
            .filter { !$0.isEmpty }

        let result: [String]
        if parts.count == expectedCount {
            result = parts
        } else {
            // Safe fallback per character if CFStringTransform splits unexpectedly
            result = phrase.map { toToneStrippedPinyinSingle(String($0)) }
        }

        if phrasePinyinCache.count >= Self.maxPhraseCacheEntries {
            phrasePinyinCache.removeAll(keepingCapacity: true)
        }
        phrasePinyinCache[phrase] = result
        return result
    }

    private func toToneStrippedPinyinSingle(_ s: String) -> String {
        if let cached = singlePinyinCache[s] {
            return cached
        }
        let mutable = NSMutableString(string: s) as CFMutableString
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        let str = (mutable as String).lowercased()
        let result = str.filter { $0.isLetter || $0.isNumber }

        if singlePinyinCache.count >= Self.maxSingleCacheEntries {
            singlePinyinCache.removeAll(keepingCapacity: true)
        }
        singlePinyinCache[s] = result
        return result
    }

    // MARK: - Pure Static Helpers (Unit-Testable)

    static func appendWordAlias(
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
    static func appendExpandedNumberTokens(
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

    static func expandIntegerToChinese(_ digits: String) -> [(Character, String)] {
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

    /// Normalizes common Mandarin pronunciation confusions:
    /// flat/retroflex (zh/ch/sh), initial n/l, f/h, r/l, and front/back nasals (ang/eng/ing/uang/iang).
    static func normalizeFuzzyPinyin(_ py: String) -> String {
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
    static func extractContextualHints(from parsed: ParsedScript) -> [String] {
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

    static func isCJK(_ ch: Character) -> Bool {
        for scalar in ch.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0x20000...0x2A6DF).contains(v) {
                return true
            }
        }
        return false
    }

    static func isASCIIDigit(_ ch: Character) -> Bool {
        guard let ascii = ch.asciiValue else { return false }
        return ascii >= 48 && ascii <= 57
    }

    static func isASCIILetter(_ ch: Character) -> Bool {
        guard let ascii = ch.asciiValue else { return false }
        return (ascii >= 65 && ascii <= 90) || (ascii >= 97 && ascii <= 122)
    }
}
