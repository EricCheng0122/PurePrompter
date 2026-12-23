import XCTest
@testable import PurePrompter

final class ScriptTextParserTests: XCTestCase {
    override func setUp() {
        super.setUp()
        ScriptTextParser.clearCache()
    }

    func testRolePrefixRecognizedAndExcludedFromSpokenTrack() {
        let script = """
        演员：大家好欢迎来到直播间
        达人A: 今天给大家推荐好物
        """
        let parsed = ScriptTextParser.parse(script)

        let roleSegments = parsed.segments.filter { $0.kind == .rolePrefix }
        XCTAssertEqual(roleSegments.map(\.text), ["演员：", "达人A: "])

        let spokenString = String(parsed.spokenCharacterMap.map(\.char))
        XCTAssertEqual(spokenString, "大家好欢迎来到直播间今天给大家推荐好物")
        XCTAssertEqual(parsed.spokenCharCount, 19)
    }

    func testUnknownColonLabelsRemainSpokenAndMixedLineStripsOnlyOuterRole() {
        let script = """
        核心成分：红参
        适用人群：成人
        食用方法：每日两次
        """
        let parsed = ScriptTextParser.parse(script)
        XCTAssertTrue(parsed.segments.filter { $0.kind == .rolePrefix }.isEmpty)
        XCTAssertEqual(String(parsed.spokenCharacterMap.map(\.char)), "核心成分红参适用人群成人食用方法每日两次")
        XCTAssertEqual(parsed.spokenCharCount, 20)

        let mixed = ScriptTextParser.parse("演员：适用人群：成人")
        XCTAssertEqual(mixed.segments.filter { $0.kind == .rolePrefix }.map(\.text), ["演员："])
        XCTAssertEqual(String(mixed.spokenCharacterMap.map(\.char)), "适用人群成人")

        // Verify UTF-16 segment ranges are contiguous and cover the entire displayText
        var cursor = 0
        for seg in mixed.segments {
            XCTAssertEqual(seg.utf16Range.location, cursor)
            cursor += seg.utf16Range.length
        }
        XCTAssertEqual(cursor, mixed.displayText.utf16.count)
    }

    func testSpokenLeadInAndStepMarkersAreNotStrippedAsRolePrefix() {
        let script = """
        记住：一定要先摇匀
        重点：看清配料表
        第1步：拧开瓶盖
        第一步：直接饮用
        00:15 展示细节
        https://example.com
        """
        let parsed = ScriptTextParser.parse(script)

        let roleSegments = parsed.segments.filter { $0.kind == .rolePrefix }
        XCTAssertTrue(roleSegments.isEmpty, "Lead-in words, step markers, timestamps, and URLs must not be treated as role prefixes")

        let spokenString = String(parsed.spokenCharacterMap.map(\.char))
        XCTAssertTrue(spokenString.contains("记住一定要先摇匀"))
        XCTAssertTrue(spokenString.contains("重点看清配料表"))
        XCTAssertTrue(spokenString.contains("第1步拧开瓶盖"))
        XCTAssertTrue(spokenString.contains("第一步直接饮用"))
    }

    func testNestedParenthesesStageDirection() {
        let script = "请看（举起产品（蓝瓶）展示）这里"
        let parsed = ScriptTextParser.parse(script)

        let stageSegments = parsed.segments.filter { $0.kind == .stageDirection }
        XCTAssertEqual(stageSegments.map(\.text), ["（举起产品（蓝瓶）展示）"])

        let spokenString = String(parsed.spokenCharacterMap.map(\.char))
        XCTAssertEqual(spokenString, "请看这里")
    }

    func testCaseInsensitiveStageKeywordsAndInlineEmphasis() {
        let script = "今天【cta】下单，每瓶【都是】原液，配个【Bgm】节奏"
        let parsed = ScriptTextParser.parse(script)

        let stageTexts = parsed.segments.filter { $0.kind == .stageDirection }.map(\.text)
        XCTAssertEqual(stageTexts, ["【cta】", "【Bgm】"])

        let emphasisTexts = parsed.segments.filter { $0.kind == .emphasis }.map(\.text)
        XCTAssertEqual(emphasisTexts, ["【都是】"])

        let spokenString = String(parsed.spokenCharacterMap.map(\.char))
        XCTAssertEqual(spokenString, "今天下单每瓶都是原液配个节奏")
    }

    func testStandaloneBracketLineIsStageDirection() {
        let script = """
        【开场钩子】
        哈药蓝瓶钙铁锌
        """
        let parsed = ScriptTextParser.parse(script)

        let stageTexts = parsed.segments.filter { $0.kind == .stageDirection }.map(\.text)
        XCTAssertEqual(stageTexts, ["【开场钩子】"])
        XCTAssertEqual(String(parsed.spokenCharacterMap.map(\.char)), "哈药蓝瓶钙铁锌")
    }

    func testUTF16OffsetsAccurateWithEmojiSurrogatePairs() {
        let script = "🔥哈药红参饮💪真好喝🚀99元"
        let parsed = ScriptTextParser.parse(script)
        let nsDisplay = parsed.displayText as NSString

        XCTAssertEqual(String(parsed.spokenCharacterMap.map(\.char)), "哈药红参饮真好喝99元")
        // '🔥' takes 2 UTF-16 code units, so '哈' must start at offset 2
        XCTAssertEqual(parsed.spokenCharacterMap.first?.utf16Offset, 2)

        for point in parsed.spokenCharacterMap {
            let slice = nsDisplay.substring(with: NSRange(location: point.utf16Offset, length: point.utf16Length))
            XCTAssertEqual(slice, String(point.char))
        }
    }

    func testExtractRawSpokenPointsPreservesColonsAndBrackets() {
        let asrText = "小美：今天（测试）红参99"
        let points = ScriptTextParser.extractRawSpokenPoints(from: asrText)

        XCTAssertEqual(String(points.map(\.char)), "小美今天测试红参99")
        let nsText = asrText as NSString
        for pt in points {
            let slice = nsText.substring(with: NSRange(location: pt.utf16Offset, length: pt.utf16Length))
            XCTAssertEqual(slice, String(pt.char))
        }
    }

    func testCacheBehaviorAndEmptyInput() {
        XCTAssertEqual(ScriptTextParser.parse(""), .empty)
        XCTAssertEqual(ScriptTextParser.parse("   \r\n\t  "), .empty)

        let raw = "演员：测试缓存（微笑）\r\n第二行"
        let first = ScriptTextParser.parse(raw)
        let cached = ScriptTextParser.parse(raw)
        XCTAssertEqual(first, cached)

        ScriptTextParser.clearCache()
        let afterClear = ScriptTextParser.parse(raw)
        XCTAssertEqual(first, afterClear)
    }
}
