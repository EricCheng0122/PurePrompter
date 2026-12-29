import XCTest
import CoreFoundation
@testable import PurePrompter

final class ScriptImportCodecTests: XCTestCase {
    private var tempDir: URL!
    private var suiteName: String!
    private var testDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PurePrompterTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        suiteName = "com.pureprompter.tests.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    func testShootPrepJSONDecoding() throws {
        let json = """
        {
          "date": "0418",
          "actors": "小美",
          "scripts": [
            {
              "name": "俯拍促销",
              "product": "红参饮",
              "lines": ["演员：第一句钩子", "第二句卖点"]
            },
            {
              "name": "",
              "product": null,
              "lines": ["家里有挑食宝宝看过来"]
            }
          ]
        }
        """
        let data = Data(json.utf8)
        let batch = try ScriptImportCodec.decodeImportData(data, filename: "0418提词导入.json")

        XCTAssertEqual(batch.items.count, 2)
        XCTAssertEqual(batch.primarySessionDate, "0418")
        XCTAssertEqual(batch.sessionDates, ["0418"])
        XCTAssertEqual(batch.items[0].title, "俯拍促销")
        XCTAssertEqual(batch.items[0].category, "红参饮")
        XCTAssertEqual(batch.items[0].actor, "小美")
        XCTAssertEqual(batch.items[0].content, "演员：第一句钩子\n第二句卖点")
        XCTAssertEqual(batch.items[0].shotNumber, 1)
        XCTAssertEqual(batch.items[1].category, ScriptItem.defaultCategory)
        XCTAssertEqual(batch.items[1].title, "家里有挑食宝宝看过来")
    }

    func testShootPrepTXTDecodingStopsAtSummaryFooter() throws {
        let txt = """
        拍摄日期：0420
        演员：阿强
        ========
        【脚本 1】高转化钩子 [钙铁锌]  180字
        家里有挑食不爱吃饭的小朋友，这条千万别划走！
        ========
        【脚本 2】成分解析 [朴雪]  210字
        看清配料表再给孩子喝。
        校验汇总
        总计 2 条脚本
        """
        let batch = try ScriptImportCodec.decodeImportData(Data(txt.utf8), filename: "0420题词.txt")

        XCTAssertEqual(batch.items.count, 2)
        XCTAssertEqual(batch.primarySessionDate, "0420")
        XCTAssertEqual(batch.items[0].title, "高转化钩子")
        XCTAssertEqual(batch.items[0].category, "钙铁锌")
        XCTAssertEqual(batch.items[0].actor, "阿强")
        XCTAssertEqual(batch.items[1].title, "成分解析")
        XCTAssertEqual(batch.items[1].category, "朴雪")
        XCTAssertFalse(batch.items[1].content.contains("总计 2 条脚本"))
    }

    func testLegacyV1TolerantCodableMigration() throws {
        let legacyJSON = """
        [
          {
            "title": "旧版口播稿",
            "category": "   ",
            "content": "这是 v1.x 留下的老脚本",
            "updatedAt": 750000000
          }
        ]
        """
        let decoded = try ScriptImportCodec.decodeScriptsStorageJSON(Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded[0].title, "旧版口播稿")
        XCTAssertEqual(decoded[0].category, ScriptItem.defaultCategory)
        XCTAssertEqual(decoded[0].content, "这是 v1.x 留下的老脚本")
        XCTAssertNil(decoded[0].sessionDate)
        XCTAssertEqual(decoded[0].orderIndex, 0)
        XCTAssertFalse(decoded[0].isDone)
    }

    func testCorruptedExplicitJSONThrowsUnrecognizedFormat() {
        let badJSON = Data("{ not valid json".utf8)
        XCTAssertThrowsError(try ScriptImportCodec.decodeImportData(badJSON, filename: "broken.json")) { error in
            XCTAssertEqual(error as? ScriptImportError, .unrecognizedFormat)
        }
    }

    func testFileTooLargeThrowsFileTooLargeError() {
        let oversized = Data(repeating: 0x41, count: ScriptImportCodec.maxImportFileSizeBytes + 1)
        XCTAssertThrowsError(try ScriptImportCodec.decodeImportData(oversized, filename: "huge.txt")) { error in
            XCTAssertEqual(error as? ScriptImportError, .fileTooLarge(maxMB: 10))
        }
    }

    func testClipboardPlainTextFallbackAndGenericSplitting() {
        let single = ScriptImportCodec.decodeImportText("普通剪贴板台词一段")
        XCTAssertEqual(single.items.count, 1)
        XCTAssertEqual(single.items[0].content, "普通剪贴板台词一段")

        let multi = ScriptImportCodec.decodeImportText("""
        #01 开场A
        第一条台词内容
        #02 开场B
        第二条台词内容
        """)
        XCTAssertEqual(multi.items.count, 2)
        XCTAssertEqual(multi.items[0].title, "开场A")
        XCTAssertEqual(multi.items[1].shotNumber, 2)
    }

    func testFilenameDateRegexRejectsCapacitiesAndExtractsValidDates() {
        XCTAssertNil(ScriptImportCodec.extractDateFromFilename("1000ml口服液.txt"))
        XCTAssertNil(ScriptImportCodec.extractDateFromFilename("3600秒口播.txt"))
        XCTAssertNil(ScriptImportCodec.extractDateFromFilename("9999脚本.json"))
        XCTAssertEqual(ScriptImportCodec.extractDateFromFilename("0418提词导入.json"), "0418")
        XCTAssertEqual(ScriptImportCodec.extractDateFromFilename("20260418题词.txt"), "0418")
        XCTAssertEqual(ScriptImportCodec.extractDateFromFilename("2026-12-05_拍摄.json"), "1205")
    }

    func testScriptStoreReplaceMatchingSessionsDeduplicatesUUIDAndNeverWipesWhenUndated() throws {
        let storageURL = tempDir.appendingPathComponent("scripts.json")
        let sharedID = UUID()

        let existing = [
            ScriptItem(id: sharedID, title: "0417旧稿", content: "保留", sessionDate: "0417", orderIndex: 0),
            ScriptItem(title: "0418旧稿", content: "将被替换", sessionDate: "0418", orderIndex: 1)
        ]
        try ScriptImportCodec.encodeScriptsStorageJSON(existing).write(to: storageURL, options: [.atomic])

        let store = ScriptStore(fileURL: storageURL, userDefaults: testDefaults)
        XCTAssertEqual(store.scripts.count, 2)

        // Import backup JSON containing a duplicate UUID (sharedID) for session 0418
        let incoming = [
            ScriptItem(id: sharedID, title: "0418新稿A", content: "新A", sessionDate: "0418"),
            ScriptItem(id: sharedID, title: "0418新稿B", content: "新B", sessionDate: "0418")
        ]
        let backupData = try ScriptImportCodec.encodeBackupJSON(scripts: incoming)
        let result = try store.importFromData(backupData, filename: "backup.json", replaceMode: .replaceMatchingSessions)

        XCTAssertEqual(result.importedCount, 2)
        // 0417 preserved + 2 new 0418 items = 3 total; 0418旧稿 replaced
        XCTAssertEqual(store.scripts.count, 3)
        XCTAssertEqual(store.scripts.filter { $0.sessionDate == "0417" }.count, 1)
        XCTAssertEqual(store.scripts.filter { $0.sessionDate == "0418" }.count, 2)
        // All UUIDs must be strictly unique
        XCTAssertEqual(Set(store.scripts.map(\.id)).count, 3)

        // Undated import with .replaceMatchingSessions must safely append instead of wiping library
        let undatedResult = store.importFromText("无日期临时口播", replaceMode: .replaceMatchingSessions)
        XCTAssertEqual(undatedResult.importedCount, 1)
        XCTAssertEqual(store.scripts.count, 4)

        // Flush async save and verify persistence by reloading into a fresh ScriptStore
        store.flushPendingSaves()
        let reloaded = ScriptStore(fileURL: storageURL, userDefaults: testDefaults)
        XCTAssertEqual(reloaded.scripts.count, 4)
        XCTAssertEqual(reloaded.scripts.map(\.title), store.scripts.map(\.title))
    }

    func testScriptStoreBacksUpCorruptedJSONWithTimestamp() throws {
        let storageURL = tempDir.appendingPathComponent("pure_prompter_scripts.json")
        try Data("corrupted{{{".utf8).write(to: storageURL, options: [.atomic])

        let store = ScriptStore(fileURL: storageURL, userDefaults: testDefaults)
        XCTAssertTrue(store.scripts.isEmpty)
        XCTAssertNotNil(store.storageErrorMessage)

        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertTrue(files.contains(where: { $0.hasPrefix("pure_prompter_scripts.") && $0.hasSuffix(".bak") }))
    }

    func testPlainTextEncodingDetectionUTF8UTF16BOMAndEvenLengthGB18030() {
        let sample = "红参黄芪阿胶饮真好喝"

        // 1. UTF-8
        XCTAssertEqual(ScriptImportCodec.decodePlainText(from: Data(sample.utf8)), sample)

        // 2. UTF-16 LE with BOM
        if let leBody = sample.data(using: .utf16LittleEndian) {
            var leWithBOM = Data([0xFF, 0xFE])
            leWithBOM.append(leBody)
            XCTAssertEqual(ScriptImportCodec.decodePlainText(from: leWithBOM), sample)
        }

        // 3. UTF-16 BE with BOM
        if let beBody = sample.data(using: .utf16BigEndian) {
            var beWithBOM = Data([0xFE, 0xFF])
            beWithBOM.append(beBody)
            XCTAssertEqual(ScriptImportCodec.decodePlainText(from: beWithBOM), sample)
        }

        // 4. Even-length GB18030 without BOM (must NOT be misdecoded as UTF-16 mojibake)
        let gbEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        ))
        let gbData = sample.data(using: gbEnc)!
        XCTAssertEqual(gbData.count % 2, 0, "Test fixture must have even byte length")
        XCTAssertEqual(ScriptImportCodec.decodePlainText(from: gbData), sample)
    }

    func testOversizedClipboardThrowsFileTooLarge() {
        let oversized = String(repeating: "A", count: ScriptImportCodec.maxClipboardBytes + 1024)
        XCTAssertThrowsError(try ScriptImportCodec.decodeClipboardText(oversized)) { error in
            XCTAssertEqual(error as? ScriptImportError, .fileTooLarge(maxMB: 2))
        }
    }

    @MainActor
    func testAsyncImportGenerationDropsStaleCommit() async throws {
        let storageURL = tempDir.appendingPathComponent("async_gen_scripts.json")
        let store = ScriptStore(fileURL: storageURL, userDefaults: testDefaults)

        let olderTask = Task { @MainActor in
            try await store.importFromTextAsync(
                "旧任务台词内容",
                replaceMode: .replaceAll,
                beforeCommit: {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }
            )
        }

        // Let olderTask start and enter beforeCommit sleep
        try? await Task.sleep(nanoseconds: 25_000_000)

        let newerResult = try await store.importFromTextAsync(
            "新任务台词内容",
            replaceMode: .replaceAll
        )
        let olderResult = try await olderTask.value

        XCTAssertEqual(newerResult?.importedCount, 1)
        XCTAssertNil(olderResult, "Stale older import must be dropped and return nil")
        XCTAssertEqual(store.scripts.map(\.content), ["新任务台词内容"])
    }

    @MainActor
    func testScriptImportBusColdLaunchFIFOQueueImportsInOrderAndSurvivesBadFile() async throws {
        let storageURL = tempDir.appendingPathComponent("bus_fifo_scripts.json")
        let store = ScriptStore(fileURL: storageURL, userDefaults: testDefaults)
        store.scripts = []

        let url1 = tempDir.appendingPathComponent("01_first.txt")
        let badURL = tempDir.appendingPathComponent("02_broken.json")
        let url3 = tempDir.appendingPathComponent("03_third.txt")

        try "第一条冷启动台词".write(to: url1, atomically: true, encoding: .utf8)
        try "{ invalid json !!!".write(to: badURL, atomically: true, encoding: .utf8)
        try "第三条冷启动台词".write(to: url3, atomically: true, encoding: .utf8)

        let bus = ScriptImportBus()
        // Enqueue BEFORE store is attached (simulating cold-launch onOpenURL)
        bus.handleIncomingFileURL(url1)
        bus.handleIncomingFileURL(badURL)
        bus.handleIncomingFileURL(url3)

        bus.attach(store: store)
        await bus.waitForPendingImports()

        XCTAssertEqual(store.scripts.map(\.content), ["第一条冷启动台词", "第三条冷启动台词"])
        XCTAssertNil(bus.latestError, "Later valid file in FIFO queue should clear earlier bad-file error")
        XCTAssertEqual(bus.latestResult?.importedCount, 1)
    }

    @MainActor
    func testScriptImportBusConcurrentNewerImportSupersedesStaleQueuedURL() async throws {
        let storageURL = tempDir.appendingPathComponent("bus_concurrent_scripts.json")
        let store = ScriptStore(fileURL: storageURL, userDefaults: testDefaults)
        store.scripts = []

        let slowURL = tempDir.appendingPathComponent("slow_external.txt")
        try "慢速外部文件台词".write(to: slowURL, atomically: true, encoding: .utf8)

        let bus = ScriptImportBus()
        bus.beforeURLCommitHook = { _ in
            try? await Task.sleep(nanoseconds: 140_000_000)
        }
        bus.attach(store: store)
        bus.handleIncomingFileURL(slowURL)

        // Wait until slowURL enters beforeCommit sleep, then trigger a newer direct import on the store
        try? await Task.sleep(nanoseconds: 25_000_000)
        let newerResult = try await store.importFromTextAsync("最新剪贴板台词", replaceMode: .replaceAll)
        await bus.waitForPendingImports()

        XCTAssertEqual(newerResult?.importedCount, 1)
        XCTAssertEqual(store.scripts.map(\.content), ["最新剪贴板台词"])
        XCTAssertNil(bus.latestResult, "Superseded external URL import must not overwrite latestResult")
    }

    func testDailySessionAutoStampingSameDayReplaceAndActiveScriptPinning() throws {
        let storageURL = tempDir.appendingPathComponent("daily_session_scripts.json")
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let fixedToday = cal.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 10, minute: 30))!

        let yesterdayItems = [
            ScriptItem(title: "昨日旧稿A", content: "昨天拍完的", sessionDate: "1228", orderIndex: 0)
        ]
        try ScriptImportCodec.encodeScriptsStorageJSON(yesterdayItems).write(to: storageURL, options: [.atomic])

        let store = ScriptStore(
            fileURL: storageURL,
            userDefaults: testDefaults,
            nowProvider: { fixedToday }
        )
        XCTAssertEqual(store.todaySessionDate, "1229")

        // 1. Undated clipboard import automatically stamps today's session ("1229") and keeps yesterday ("1228") separate
        let res1 = store.importFromText("#01 今日钩子一\n台词一\n#02 今日钩子二\n台词二")
        XCTAssertEqual(res1.sessionDate, "1229")
        XCTAssertEqual(store.scriptCount(inSession: "1229"), 2)
        XCTAssertEqual(store.scriptCount(inSession: "1228"), 1)
        XCTAssertEqual(store.allSessionDates.first, "1229", "Today's session must always appear first")

        // 2. Manual addScript without explicit date also stamps today ("1229")
        let added = store.addScript(title: "今日补拍三", category: "红参饮", content: "补拍第三条")
        XCTAssertEqual(added.sessionDate, "1229")
        XCTAssertEqual(store.scriptCount(inSession: "1229"), 3)

        // 3. Active script top-pinning helper (`UI-08`): moves active script (#03) to index 0 while preserving #01, #02 order
        let todayIndexed = store.scripts
            .filter { store.effectiveSessionDate(for: $0) == "1229" }
            .enumerated()
            .map { (fullIndex: $0.offset, item: $0.element) }
        let pinned = ScriptStore.orderedSessionQueue(
            items: todayIndexed,
            activeSelectedID: added.id,
            pinActiveToTop: true
        )
        XCTAssertEqual(pinned.map(\.item.title), ["今日补拍三", "今日钩子一", "今日钩子二"])
        XCTAssertEqual(pinned.first?.fullIndex, 2, "Original shoot order badge #03 is preserved even when pinned to top")

        let unpinnedEditOrder = ScriptStore.orderedSessionQueue(
            items: todayIndexed,
            activeSelectedID: added.id,
            pinActiveToTop: false
        )
        XCTAssertEqual(unpinnedEditOrder.map(\.item.title), ["今日钩子一", "今日钩子二", "今日补拍三"])

        // 4. `.replaceSession("1229")` replaces ONLY today's scripts while leaving yesterday's "1228" untouched
        let updatedBatch = ScriptImportCodec.decodeImportText("全新覆盖版今日单条")
        let replaced = store.commitDecodedBatch(updatedBatch, replaceMode: .replaceSession("1229"))
        XCTAssertEqual(replaced.importedCount, 1)
        XCTAssertEqual(store.scriptCount(inSession: "1229"), 1)
        XCTAssertEqual(store.scriptCount(inSession: "1228"), 1)
    }
}
