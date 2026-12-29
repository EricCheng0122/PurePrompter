import XCTest
@testable import PurePrompter

final class VoiceFollowTests: XCTestCase {
    private var tokenizer: MandarinSpeechTokenizer!

    override func setUp() {
        super.setUp()
        tokenizer = MandarinSpeechTokenizer()
    }

    // MARK: - MandarinSpeechTokenizer

    func testPolyphoneOverridesForDomainPhrases() {
        let parsed = ScriptTextParser.parse("红参西洋参阿胶")
        let tokens = tokenizer.buildTokens(from: parsed)

        XCTAssertEqual(tokens.map(\.pinyin), ["hong", "shen", "xi", "yang", "shen", "e", "jiao"])
    }

    func testHealthSupplementPolyphonesAndMicrogramIUUnits() {
        let parsed = ScriptTextParser.parse("朴雪红参阿胶黄芪饮配枸杞提升血红蛋白趁划算囤货")
        let tokens = tokenizer.buildTokens(from: parsed)
        let pinyins = tokens.map(\.pinyin)

        // "朴雪" must be "pu xue" (never "piao"), "黄芪" -> "huang qi", "枸杞" -> "gou qi", "囤货" -> "tun huo"
        XCTAssertEqual(Array(pinyins.prefix(2)), ["pu", "xue"])
        XCTAssertTrue(pinyins.contains("qi"))
        XCTAssertTrue(pinyins.contains("tun"))

        let unitTokens = tokenizer.buildTokens(from: ScriptTextParser.parse("含50μg生物素100mcg叶酸400IU维D"))
        let chars = String(unitTokens.map(\.char))
        XCTAssertTrue(chars.contains("五十微克"))
        XCTAssertTrue(chars.contains("一百微克"))
        XCTAssertTrue(chars.contains("四百国际单位"))
    }

    func testBidirectionalTwoAndLiangAndRoundThousand2000Matching() {
        // 1. Round thousands with units (`2000mg`, `2000元`) must expand as quantity "二千" (with altPinyin "liang"), NOT year "二零零零"
        let mg2000 = tokenizer.buildTokens(from: ScriptTextParser.parse("四袋足足2000mg红参粉只要200元每天2支"))
        let mgChars = String(mg2000.map(\.char))
        XCTAssertTrue(mgChars.contains("二千毫克"))
        XCTAssertTrue(mgChars.contains("二百元"))
        XCTAssertTrue(mgChars.contains("二支"))
        XCTAssertFalse(mgChars.contains("二零零零"))

        // Explicit year `2000年` must still read digit-by-digit
        let year2000 = tokenizer.buildTokens(from: ScriptTextParser.parse("2000年老品牌"))
        XCTAssertTrue(String(year2000.map(\.char)).hasPrefix("二零零零年"))

        // 2. End-to-end VoiceScriptMatcher: actor speaks "两支" and "两千毫克" against script "2支" and "2000mg"
        let scriptParsed = ScriptTextParser.parse("每袋实打实添加红参粉2000mg每天只要喝2支满满都是浓浆")
        let scriptTokens = tokenizer.buildTokens(from: scriptParsed)
        let matcher = VoiceScriptMatcher()
        matcher.loadTokens(scriptTokens, resetCursor: true, now: 10.0)

        let heard2000 = tokenizer.tokenizeRawTail("添加红参粉两千毫克")
        let decision1 = matcher.match(heardTokens: heard2000, rawHeardLength: heard2000.count, now: 11.0)
        XCTAssertNotNil(decision1, "Spoken 两千毫克 must match script 2000mg")

        let heardLiangZhi = tokenizer.tokenizeRawTail("每天只要喝两支")
        let decision2 = matcher.match(heardTokens: heardLiangZhi, rawHeardLength: heardLiangZhi.count, now: 12.0)
        XCTAssertNotNil(decision2, "Spoken 两支 must match script 2支 via altPinyin=liang")
        XCTAssertGreaterThan(decision2?.matchedTokenIndex ?? 0, decision1?.matchedTokenIndex ?? 0)
    }

    func testNumberAndUnitExpansionsIncludingLowercaseG() {
        let parsed = ScriptTextParser.parse("99元3.5倍100%含量500ml20mg50g")
        let tokens = tokenizer.buildTokens(from: parsed)
        let chars = String(tokens.map(\.char))

        XCTAssertTrue(chars.contains("九十九元"))
        XCTAssertTrue(chars.contains("三点五倍"))
        XCTAssertTrue(chars.contains("百分之一百含量"))
        XCTAssertTrue(chars.contains("五百毫升"))
        XCTAssertTrue(chars.contains("二十毫克"))
        XCTAssertTrue(chars.contains("五十克"))

        // Standalone 'g' NOT preceded by a digit must remain letter 'g', not expand to '克'
        let standalone = tokenizer.tokenizeRawTail("选择g款")
        XCTAssertFalse(standalone.contains(where: { $0.char == "克" }))
        XCTAssertTrue(standalone.contains(where: { $0.char == "g" && $0.altPinyin == "ji" }))
    }

    func testYearAndLeadingZeroNumbersReadDigitByDigit() {
        let year = MandarinSpeechTokenizer.expandIntegerToChinese("2026")
        XCTAssertEqual(String(year.map(\.0)), "二零二六")

        let leadingZero = MandarinSpeechTokenizer.expandIntegerToChinese("05")
        XCTAssertEqual(String(leadingZero.map(\.0)), "零五")
    }

    func testCaseInsensitiveUnitAliasesAndLargeNumberExpansion() {
        let upperG = tokenizer.buildTokens(from: ScriptTextParser.parse("500G"))
        let lowerG = tokenizer.buildTokens(from: ScriptTextParser.parse("500g"))
        XCTAssertEqual(upperG.map(\.char), lowerG.map(\.char))
        XCTAssertEqual(upperG.map(\.pinyin), lowerG.map(\.pinyin))
        XCTAssertEqual(String(upperG.map(\.char)), "五百克")

        let mlTokens = tokenizer.buildTokens(from: ScriptTextParser.parse("250ML"))
        XCTAssertTrue(String(mlTokens.map(\.char)).contains("二百五十毫升"))

        let mgTokens = tokenizer.buildTokens(from: ScriptTextParser.parse("20MG"))
        XCTAssertTrue(String(mgTokens.map(\.char)).contains("二十毫克"))

        let mahTokens = tokenizer.buildTokens(from: ScriptTextParser.parse("10000mAh"))
        XCTAssertTrue(String(mahTokens.map(\.char)).contains("一万毫安时"))

        let wanYuan = tokenizer.buildTokens(from: ScriptTextParser.parse("10000元"))
        XCTAssertEqual(String(wanYuan.map(\.char)), "一万元")

        let yearTokens = tokenizer.buildTokens(from: ScriptTextParser.parse("2026年"))
        XCTAssertEqual(String(yearTokens.map(\.char)), "二零二六年")
    }

    func testFullWidthASCIINormalizationAndUTF16Offsets() {
        let fullWidth = ScriptTextParser.parse("５０％")
        let halfWidth = ScriptTextParser.parse("50%")
        let fwTokens = tokenizer.buildTokens(from: fullWidth)
        let hwTokens = tokenizer.buildTokens(from: halfWidth)

        XCTAssertEqual(fwTokens.map(\.char), hwTokens.map(\.char))
        XCTAssertEqual(fwTokens.map(\.pinyin), hwTokens.map(\.pinyin))
        XCTAssertEqual(String(fwTokens.map(\.char)), "百分之五十")

        let mixed = ScriptTextParser.parse("含量５０％净重５００Ｇ")
        let mixedTokens = tokenizer.buildTokens(from: mixed)
        let totalUTF16 = mixed.displayText.utf16.count
        XCTAssertFalse(mixedTokens.isEmpty)
        for token in mixedTokens {
            XCTAssertGreaterThanOrEqual(token.utf16Offset, 0)
            XCTAssertLessThan(token.utf16Offset, token.utf16EndOffset)
            XCTAssertLessThanOrEqual(token.utf16EndOffset, totalUTF16)
        }
        XCTAssertEqual(String(mixedTokens.map(\.char)), "含量百分之五十净重五百克")
    }

    func testTokenizeRawTailDoesNotStripASRColonsOrParentheses() {
        let tokens = tokenizer.tokenizeRawTail("演员：今天（测试）红参饮")
        let chars = String(tokens.map(\.char))
        XCTAssertEqual(chars, "演员今天测试红参饮")
    }

    func testFuzzyPinyinNormalization() {
        XCTAssertEqual(
            MandarinSpeechTokenizer.normalizeFuzzyPinyin("zhong"),
            MandarinSpeechTokenizer.normalizeFuzzyPinyin("zong")
        )
        XCTAssertEqual(
            MandarinSpeechTokenizer.normalizeFuzzyPinyin("sheng"),
            MandarinSpeechTokenizer.normalizeFuzzyPinyin("sen")
        )
        XCTAssertEqual(
            MandarinSpeechTokenizer.normalizeFuzzyPinyin("nan"),
            MandarinSpeechTokenizer.normalizeFuzzyPinyin("lan")
        )
        XCTAssertEqual(
            MandarinSpeechTokenizer.normalizeFuzzyPinyin("fu"),
            MandarinSpeechTokenizer.normalizeFuzzyPinyin("hu")
        )
        XCTAssertEqual(
            MandarinSpeechTokenizer.normalizeFuzzyPinyin("ren"),
            MandarinSpeechTokenizer.normalizeFuzzyPinyin("len")
        )
    }

    func testExtractContextualHintsExcludesStageDirections() {
        let parsed = ScriptTextParser.parse("演员：哈药红参饮（举起产品展示）每一瓶【都是】原液")
        let hints = MandarinSpeechTokenizer.extractContextualHints(from: parsed)

        XCTAssertTrue(hints.contains(where: { $0.contains("哈药红参饮") }))
        XCTAssertTrue(hints.contains(where: { $0.contains("都是") }))
        XCTAssertFalse(hints.contains(where: { $0.contains("举起产品") }))
        XCTAssertFalse(hints.contains(where: { $0.contains("演员") }))
    }

    // MARK: - VoiceScriptMatcher

    func testForwardMatchingAndTrailingAnchorOffset() {
        let scriptText = "家里有挑食不爱吃饭的小朋友这条千万别划走很多宝妈不知道孩子胃口差"
        let parsed = ScriptTextParser.parse(scriptText)
        let tokens = tokenizer.buildTokens(from: parsed)

        let matcher = VoiceScriptMatcher()
        matcher.loadTokens(tokens, resetCursor: true, now: 100.0)

        let heard1 = tokenizer.tokenizeRawTail("家里有挑食不爱吃饭")
        let decision1 = matcher.match(heardTokens: heard1, rawHeardLength: heard1.count, now: 101.0)
        XCTAssertNotNil(decision1)
        XCTAssertEqual(decision1?.matchedTokenIndex, 8) // "饭"
        XCTAssertEqual(decision1?.anchorUTF16Offset, tokens[6].utf16Offset) // trails 2 tokens
        XCTAssertEqual(decision1?.readEndUTF16Offset, tokens[8].utf16EndOffset)

        let heard2 = tokenizer.tokenizeRawTail("不爱吃饭的小朋友这条千万别划走")
        let decision2 = matcher.match(heardTokens: heard2, rawHeardLength: heard2.count, now: 102.0)
        XCTAssertNotNil(decision2)
        XCTAssertGreaterThan(decision2?.matchedTokenIndex ?? 0, decision1?.matchedTokenIndex ?? 0)
    }

    func testFuzzyPinyinMatchingInMatcher() {
        let parsed = ScriptTextParser.parse("真正的红参黄芪饮品让你更有精神")
        let tokens = tokenizer.buildTokens(from: parsed)

        let matcher = VoiceScriptMatcher()
        matcher.loadTokens(tokens, resetCursor: true, now: 10.0)

        // Flat/retroflex & front/back nasal confusion: 曾正的红生
        let heard = tokenizer.tokenizeRawTail("曾正的红生")
        let decision = matcher.match(heardTokens: heard, rawHeardLength: heard.count, now: 10.5)
        XCTAssertNotNil(decision)
        XCTAssertEqual(decision?.matchedTokenIndex, 4) // aligns to "参"
    }

    func testScoreAlignmentReusesScratchBuffersDeterministically() {
        let scriptTokens = tokenizer.buildTokens(from: ScriptTextParser.parse("哈药红参黄芪阿胶饮"))
        let tail = tokenizer.tokenizeRawTail("红参黄芪阿胶")
        var scratch = AlignmentScratchBuffers()

        let first = VoiceScriptMatcher.scoreAlignment(
            tail: tail,
            script: scriptTokens,
            candidateEnd: 7, // "胶"
            minScriptIndex: 0,
            scratch: &scratch
        )
        let second = VoiceScriptMatcher.scoreAlignment(
            tail: tail,
            script: scriptTokens,
            candidateEnd: 7,
            minScriptIndex: 0,
            scratch: &scratch
        )

        XCTAssertEqual(first.matchedCount, 6)
        XCTAssertTrue(first.endMatched)
        XCTAssertEqual(first.weightedHits, second.weightedHits, accuracy: 0.0001)
        XCTAssertEqual(first.matchedCount, second.matchedCount)
    }

    func testNGBacktrackRecoverySnapsCursorBackward() {
        let scriptText = "第一句开场白欢迎大家来到直播间第二句讲解配料表非常干净第三句介绍优惠价格赶紧下单"
        let tokens = tokenizer.buildTokens(from: ScriptTextParser.parse(scriptText))

        let matcher = VoiceScriptMatcher()
        matcher.loadTokens(tokens, resetCursor: true, now: 100.0)

        // Move cursor near index 28 ("第三句...")
        matcher.syncCursorToUTF16Offset(tokens[28].utf16Offset, now: 101.0)
        XCTAssertEqual(matcher.currentTokenIndex, 28)

        // Actor NGs and re-reads the opening phrase ("欢迎大家来到直播间")
        let reread = tokenizer.tokenizeRawTail("欢迎大家来到直播间")
        let decision = matcher.match(heardTokens: reread, rawHeardLength: reread.count, now: 102.0)

        XCTAssertNotNil(decision)
        XCTAssertLessThan(decision?.matchedTokenIndex ?? 99, 20)
        XCTAssertEqual(matcher.currentTokenIndex, decision?.matchedTokenIndex)
    }

    func testWideForwardReAnchorAfterStall() {
        let scriptText = "前面有很多铺垫台词一二三四五六七八九十继续讲产品背景和研发故事然后终于来到最后的超级福利限时抢购马上点击小黄车"
        let tokens = tokenizer.buildTokens(from: ScriptTextParser.parse(scriptText))

        let matcher = VoiceScriptMatcher()
        matcher.loadTokens(tokens, resetCursor: true, now: 100.0)

        // Jump far ahead (> 20 tokens) after >= 1.5s stall
        let jumped = tokenizer.tokenizeRawTail("超级福利限时抢购马上点击")
        let decision = matcher.match(heardTokens: jumped, rawHeardLength: jumped.count, now: 102.0)

        XCTAssertNotNil(decision)
        XCTAssertGreaterThan(decision?.matchedTokenIndex ?? 0, 35)
    }

    func testSyncCursorToUTF16OffsetUpdatesCursorAndReadEnd() {
        let parsed = ScriptTextParser.parse("🔥测试一二三四五六")
        let tokens = tokenizer.buildTokens(from: parsed)

        let matcher = VoiceScriptMatcher()
        matcher.loadTokens(tokens, resetCursor: true, now: 50.0)

        let targetOffset = tokens[3].utf16Offset
        let readEnd = matcher.syncCursorToUTF16Offset(targetOffset, now: 51.0)

        XCTAssertEqual(matcher.currentTokenIndex, 3)
        XCTAssertEqual(readEnd, tokens[2].utf16EndOffset)
    }
}
