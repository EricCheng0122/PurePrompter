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
/// full-width ASCII normalization (1:1 UTF-16 coordinate preserving), bidirectional number/unit expansion,
/// and bounded per-instance pinyin caches (zero lock when used on `speechQueue`).
final class MandarinSpeechTokenizer {
    private static let compiledPolyphoneOverrides: [(chars: [Character], pinyins: [String])] = [
        ("朴雪", ["pu", "xue"]),
        ("黄芪", ["huang", "qi"]),
        ("枸杞", ["gou", "qi"]),
        ("红参", ["hong", "shen"]),
        ("人参", ["ren", "shen"]),
        ("西洋参", ["xi", "yang", "shen"]),
        ("党参", ["dang", "shen"]),
        ("海参", ["hai", "shen"]),
        ("丹参", ["dan", "shen"]),
        ("阿胶", ["e", "jiao"]),
        ("血红蛋白", ["xue", "hong", "dan", "bai"]),
        ("气血", ["qi", "xue"]),
        ("补气血", ["bu", "qi", "xue"]),
        ("补血", ["bu", "xue"]),
        ("贫血", ["pin", "xue"]),
        ("血脂", ["xue", "zhi"]),
        ("囤货", ["tun", "huo"]),
        ("囤够", ["tun", "gou"]),
        ("薄荷", ["bo", "he"]),
        ("便秘", ["bian", "mi"]),
        ("咀嚼", ["ju", "jue"]),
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

    /// Case-insensitive unit alias table (applied only when immediately preceded by a number).
    private static let unitAliasTable: [String: [(Character, String)]] = [
        "ml": [("毫", "hao"), ("升", "sheng")],
        "mg": [("毫", "hao"), ("克", "ke")],
        "ug": [("微", "wei"), ("克", "ke")],
        "mcg": [("微", "wei"), ("克", "ke")],
        "μg": [("微", "wei"), ("克", "ke")],
        "µg": [("微", "wei"), ("克", "ke")],
        "iu": [("国", "guo"), ("际", "ji"), ("单", "dan"), ("位", "wei")],
        "g": [("克", "ke")],
        "kg": [("千", "qian"), ("克", "ke")],
        "l": [("升", "sheng")],
        "mah": [("毫", "hao"), ("安", "an"), ("时", "shi")],
        "kcal": [("千", "qian"), ("卡", "ka")],
        "kj": [("千", "qian"), ("焦", "jiao")],
        "cm": [("厘", "li"), ("米", "mi")],
        "mm": [("毫", "hao"), ("米", "mi")],
        "km": [("千", "qian"), ("米", "mi")],
        "w": [("瓦", "wa")],
        "hz": [("赫", "he"), ("兹", "zi")]
    ]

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
        var lastNumberEndUTF16: Int? = nil

        while i < map.count {
            let pt = map[i]
            let normChar = Self.normalizeFullWidthASCII(pt.char)

            // 1. Contiguous CJK phrase run -> phrase-level CFStringTransform preserves polyphones
            if Self.isCJK(pt.char) {
                var j = i + 1
                while j < map.count && Self.isCJK(map[j].char) && map[j].utf16Offset == map[j - 1].utf16Offset + map[j - 1].utf16Length {
                    j += 1
                }
                let slice = Array(map[i..<j])
                appendCJKPhraseTokens(slice, into: &tokens)
                lastNumberEndUTF16 = nil
                i = j
                continue
            }

            // 2. Contiguous digit run (half-width or full-width, including optional `.`/`．` and trailing `%`/`％`)
            if Self.isASCIIDigit(normChar) {
                var j = i + 1
                var numberStr = String(normChar)
                var hasDecimal = false
                var endUTF16 = pt.utf16Offset + pt.utf16Length

                while j < map.count {
                    let nextNorm = Self.normalizeFullWidthASCII(map[j].char)
                    guard Self.isASCIIDigit(nextNorm) else { break }
                    let prevEnd = map[j - 1].utf16Offset + map[j - 1].utf16Length
                    let gap = map[j].utf16Offset - prevEnd
                    if gap == 0 {
                        numberStr.append(nextNorm)
                        endUTF16 = map[j].utf16Offset + map[j].utf16Length
                        j += 1
                    } else if gap == 1 && !hasDecimal && prevEnd < displayLen {
                        let sepUnit = nsDisplay.character(at: prevEnd)
                        if sepUnit == 0x2E || sepUnit == 0xFF0E { // '.' or '．'
                            hasDecimal = true
                            numberStr.append(".")
                            numberStr.append(nextNorm)
                            endUTF16 = map[j].utf16Offset + map[j].utf16Length
                            j += 1
                        } else {
                            break
                        }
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

                // Detect year context (e.g. `2026年`, `1998年`, `2000年`) vs quantity context (`2000mg`, `2000元`, `2500ml`)
                var isYearContext = false
                var allowImplicitYear = true
                if !hasDecimal && !isPercent && numberStr.count == 4 && endUTF16 < displayLen {
                    let followingUnit = nsDisplay.character(at: endUTF16)
                    if followingUnit == 0x5E74 { // '年'
                        isYearContext = true
                    } else if Self.isQuantityContextFollowUnit(followingUnit) {
                        allowImplicitYear = false
                    }
                }

                Self.appendExpandedNumberTokens(
                    numberString: numberStr,
                    isPercent: isPercent,
                    isYearOrSerial: isYearContext,
                    allowImplicitYearHeuristic: allowImplicitYear,
                    utf16Start: pt.utf16Offset,
                    utf16End: endUTF16,
                    into: &tokens
                )
                lastNumberEndUTF16 = isPercent ? nil : endUTF16
                i = j
                continue
            }

            // 3. Contiguous Latin letters / micro unit prefix (half-width or full-width, e.g. ml, ML, mg, μg, mcg, IU, G, mAh)
            if Self.isUnitOrLatinLetter(normChar) {
                var j = i + 1
                var rawWord = String(normChar)
                var endUTF16 = pt.utf16Offset + pt.utf16Length
                while j < map.count {
                    let nextNorm = Self.normalizeFullWidthASCII(map[j].char)
                    guard Self.isASCIILetter(nextNorm) && map[j].utf16Offset == map[j - 1].utf16Offset + map[j - 1].utf16Length else {
                        break
                    }
                    rawWord.append(nextNorm)
                    endUTF16 = map[j].utf16Offset + map[j].utf16Length
                    j += 1
                }
                let word = rawWord.lowercased()

                let isImmediatelyAfterNumber: Bool = {
                    guard let numEnd = lastNumberEndUTF16 else { return false }
                    let gap = pt.utf16Offset - numEnd
                    if gap == 0 { return true }
                    if gap == 1 && numEnd < displayLen {
                        let sep = nsDisplay.character(at: numEnd)
                        return sep == 0x20 || sep == 0x09 || sep == 0x3000
                    }
                    return false
                }()

                if isImmediatelyAfterNumber, let alias = Self.unitAliasTable[word] {
                    Self.appendWordAlias(alias, utf16Start: pt.utf16Offset, utf16End: endUTF16, into: &tokens)
                } else {
                    for k in i..<j {
                        let p = map[k]
                        let lower = String(Self.normalizeFullWidthASCII(p.char)).lowercased()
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
                lastNumberEndUTF16 = nil
                i = j
                continue
            }

            // 4. Other alphanumeric
            let raw = String(normChar).lowercased()
            let py = toToneStrippedPinyinSingle(raw)
            tokens.append(IndexedSpeechToken(
                char: Character(raw),
                pinyin: py,
                fuzzyPinyin: Self.normalizeFuzzyPinyin(py),
                altPinyin: nil,
                utf16Offset: pt.utf16Offset,
                utf16EndOffset: pt.utf16Offset + pt.utf16Length
            ))
            lastNumberEndUTF16 = nil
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

    /// Maps full-width ASCII characters (`０`–`９`, `Ａ`–`Ｚ`, `ａ`–`ｚ`, `％`, `．`, etc.) to 1:1 equal-length ASCII
    /// without altering UTF-16 offsets in `ParsedScript.displayText`.
    static func normalizeFullWidthASCII(_ ch: Character) -> Character {
        guard ch.unicodeScalars.count == 1, let scalar = ch.unicodeScalars.first else {
            return ch
        }
        let v = scalar.value
        if (0xFF01...0xFF5E).contains(v), let mapped = UnicodeScalar(v - 0xFEE0) {
            return Character(mapped)
        }
        return ch
    }

    private struct SpokenSyllableSpec {
        let char: Character
        let py: String
        let altPy: String?
    }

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

    private static func appendSyllableSpecs(
        _ specs: [SpokenSyllableSpec],
        utf16Start: Int,
        utf16End: Int,
        into tokens: inout [IndexedSpeechToken]
    ) {
        for spec in specs {
            tokens.append(IndexedSpeechToken(
                char: spec.char,
                pinyin: spec.py,
                fuzzyPinyin: normalizeFuzzyPinyin(spec.py),
                altPinyin: spec.altPy,
                utf16Offset: utf16Start,
                utf16EndOffset: utf16End
            ))
        }
    }

    /// Expands Arabic numerals (`2`, `99`, `2000mg`, `3.5`, `100%`, `10000`) into Chinese spoken syllables
    /// with `er` / `liang` bidirectional altPinyin support for `2` (`2支` <-> `两支`, `2000mg` <-> `两千毫克`).
    static func appendExpandedNumberTokens(
        numberString: String,
        isPercent: Bool,
        isYearOrSerial: Bool = false,
        allowImplicitYearHeuristic: Bool = true,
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

        let spokenIntSpecs = expandIntegerToSyllableSpecs(
            intPart,
            isYearOrSerial: isYearOrSerial,
            allowImplicitYearHeuristic: allowImplicitYearHeuristic && (fracPart == nil || fracPart!.isEmpty) && !isPercent
        )
        appendSyllableSpecs(spokenIntSpecs, utf16Start: utf16Start, utf16End: utf16End, into: &tokens)

        if let fracPart, !fracPart.isEmpty {
            appendWordAlias([("点", "dian")], utf16Start: utf16Start, utf16End: utf16End, into: &tokens)
            let fracPairs = fracPart.compactMap { ch -> (Character, String)? in
                guard let d = ch.wholeNumberValue, d >= 0 && d <= 9 else { return nil }
                return chineseDigitMap[d]
            }
            appendWordAlias(fracPairs, utf16Start: utf16Start, utf16End: utf16End, into: &tokens)
        }
    }

    /// Expands an integer digit string into spoken Chinese characters & pinyin.
    /// - Years (`2026`, or explicit `2000年` where `isYearOrSerial == true`), leading-zero codes (`05`, `008`),
    ///   and 10+ digit serial/phone numbers read digit-by-digit.
    /// - Round thousands like `2000` (when `isYearOrSerial == false`) and 1–9 digit quantities read using standard
    ///   Chinese 十/百/千/万/亿 grouping (`2000` -> `二千` with `altPinyin = "liang"` for `两千`).
    static func expandIntegerToChinese(_ digits: String, isYearOrSerial: Bool = false) -> [(Character, String)] {
        expandIntegerToSyllableSpecs(
            digits,
            isYearOrSerial: isYearOrSerial,
            allowImplicitYearHeuristic: true
        ).map { ($0.char, $0.py) }
    }

    private static func expandIntegerToSyllableSpecs(
        _ digits: String,
        isYearOrSerial: Bool,
        allowImplicitYearHeuristic: Bool
    ) -> [SpokenSyllableSpec] {
        guard !digits.isEmpty else { return [] }
        let isImplicit20xxYear = allowImplicitYearHeuristic
            && digits.count == 4
            && digits.hasPrefix("20")
            && !digits.hasSuffix("00")

        if isYearOrSerial
            || digits.count >= 10
            || isImplicit20xxYear
            || (digits.count > 1 && digits.hasPrefix("0")) {
            return digits.compactMap { ch in
                guard let d = ch.wholeNumberValue, d >= 0 && d <= 9 else { return nil }
                let pair = chineseDigitMap[d]
                return SpokenSyllableSpec(char: pair.char, py: pair.py, altPy: nil)
            }
        }
        guard let value = Int(digits) else { return [] }
        if value == 0 {
            let zero = chineseDigitMap[0]
            return [SpokenSyllableSpec(char: zero.char, py: zero.py, altPy: nil)]
        }
        // Standalone quantity `2` (e.g. `2支`, `2盒`, `2袋`, `2倍`) is almost universally spoken as `两` (`liang`)
        if value == 2 {
            return [SpokenSyllableSpec(char: "二", py: "er", altPy: "liang")]
        }

        if value < 10_000 {
            return expandUnderTenThousandSpecs(value, forceLeadingOneForTens: false)
        }

        let yi = value / 100_000_000
        let wan = (value % 100_000_000) / 10_000
        let rem = value % 10_000

        var out: [SpokenSyllableSpec] = []
        if yi > 0 {
            if yi == 2 {
                out.append(SpokenSyllableSpec(char: "二", py: "er", altPy: "liang"))
            } else {
                out.append(contentsOf: expandUnderTenThousandSpecs(yi, forceLeadingOneForTens: false))
            }
            out.append(SpokenSyllableSpec(char: "亿", py: "yi", altPy: nil))
        }
        if wan > 0 {
            if yi > 0 && wan < 1000 {
                let z = chineseDigitMap[0]
                out.append(SpokenSyllableSpec(char: z.char, py: z.py, altPy: nil))
            }
            if wan == 2 && yi == 0 {
                out.append(SpokenSyllableSpec(char: "二", py: "er", altPy: "liang"))
            } else {
                out.append(contentsOf: expandUnderTenThousandSpecs(wan, forceLeadingOneForTens: yi > 0))
            }
            out.append(SpokenSyllableSpec(char: "万", py: "wan", altPy: nil))
        }
        if rem > 0 {
            if (yi > 0 || wan > 0) && rem < 1000 {
                let z = chineseDigitMap[0]
                out.append(SpokenSyllableSpec(char: z.char, py: z.py, altPy: nil))
            }
            out.append(contentsOf: expandUnderTenThousandSpecs(rem, forceLeadingOneForTens: yi > 0 || wan > 0))
        }
        return out
    }

    private static func expandUnderTenThousandSpecs(_ value: Int, forceLeadingOneForTens: Bool) -> [SpokenSyllableSpec] {
        guard value > 0 && value < 10_000 else { return [] }
        var out: [SpokenSyllableSpec] = []
        let thousands = value / 1000
        let hundreds = (value % 1000) / 100
        let tens = (value % 100) / 10
        let ones = value % 10

        var needZero = false
        if thousands > 0 {
            let p = chineseDigitMap[thousands]
            // `2000` -> `两千` / `二千`
            out.append(SpokenSyllableSpec(char: p.char, py: p.py, altPy: thousands == 2 ? "liang" : nil))
            out.append(SpokenSyllableSpec(char: "千", py: "qian", altPy: nil))
        }
        if hundreds > 0 {
            let p = chineseDigitMap[hundreds]
            // `200` -> `两百` / `二百`
            out.append(SpokenSyllableSpec(char: p.char, py: p.py, altPy: hundreds == 2 ? "liang" : nil))
            out.append(SpokenSyllableSpec(char: "百", py: "bai", altPy: nil))
        } else if thousands > 0 && (tens > 0 || ones > 0) {
            needZero = true
        }
        if tens > 0 {
            if needZero {
                let z = chineseDigitMap[0]
                out.append(SpokenSyllableSpec(char: z.char, py: z.py, altPy: nil))
                needZero = false
            }
            let omitOne = !forceLeadingOneForTens && thousands == 0 && hundreds == 0 && tens == 1
            if !omitOne {
                let p = chineseDigitMap[tens]
                out.append(SpokenSyllableSpec(char: p.char, py: p.py, altPy: nil))
            }
            out.append(SpokenSyllableSpec(char: "十", py: "shi", altPy: nil))
        } else if hundreds > 0 && ones > 0 {
            needZero = true
        }
        if ones > 0 {
            if needZero {
                let z = chineseDigitMap[0]
                out.append(SpokenSyllableSpec(char: z.char, py: z.py, altPy: nil))
            }
            let p = chineseDigitMap[ones]
            out.append(SpokenSyllableSpec(char: p.char, py: p.py, altPy: nil))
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

    static func isUnitOrLatinLetter(_ ch: Character) -> Bool {
        if isASCIILetter(ch) { return true }
        return ch == "μ" || ch == "µ"
    }

    private static func isQuantityContextFollowUnit(_ utf16Unit: unichar) -> Bool {
        // ASCII letters (e.g. mg, ml, g, ug, kcal), micro sign (μ/µ), or common Chinese measure/currency characters
        if (utf16Unit >= 65 && utf16Unit <= 90) || (utf16Unit >= 97 && utf16Unit <= 122) {
            return true
        }
        if utf16Unit == 0x03BC || utf16Unit == 0x00B5 || utf16Unit == 0x20 { // μ, µ, space before unit
            return true
        }
        switch utf16Unit {
        case 0x5143, // 元
             0x5757, // 块
             0x6BEB, // 毫
             0x5FAE, // 微
             0x514B, // 克
             0x5347, // 升
             0x652F, // 支
             0x76D2, // 盒
             0x888B, // 袋
             0x74F6, // 瓶
             0x500D, // 倍
             0x7C92, // 粒
             0x7247, // 片
             0x6761: // 条
            return true
        default:
            return false
        }
    }
}
