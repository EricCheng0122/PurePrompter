import XCTest
@testable import PurePrompter

final class ClipLibraryStoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PurePrompterClipLibTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    func testClipLibraryStoreSessionFilteringPersistenceAndRemoval() {
        let indexURL = tempDir.appendingPathComponent("clip_index.json")
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let today = cal.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 11, minute: 30))!
        let oldDay = cal.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 16, minute: 0))!

        let store = ClipLibraryStore(fileURL: indexURL, nowProvider: { today })
        XCTAssertEqual(store.todaySessionDate, "1229")

        store.registerSavedClip(
            localIdentifier: "asset-old-1",
            recordedAt: oldDay,
            duration: 13.0,
            scriptTitle: "钙铁锌旧片",
            resolutionLabel: "4K 60P SDR",
            lensLabel: "前置"
        )
        store.registerSavedClip(
            localIdentifier: "asset-today-1",
            recordedAt: today,
            duration: 20.4,
            scriptTitle: "朴雪红参饮-手持特写",
            resolutionLabel: "4K 60P SDR",
            lensLabel: "后置1x"
        )
        store.registerSavedClip(
            localIdentifier: "asset-today-2",
            recordedAt: today.addingTimeInterval(35),
            duration: 11.2,
            scriptTitle: "道地药材盘俯拍",
            resolutionLabel: "4K 60P SDR",
            lensLabel: "后置2x"
        )

        // Today's session strictly isolates 1229 clips newest-first
        XCTAssertEqual(store.localIdentifiers(), ["asset-today-2", "asset-today-1"])
        XCTAssertEqual(store.allAppLocalIdentifiers(), ["asset-today-2", "asset-today-1", "asset-old-1"])
        XCTAssertEqual(store.meta(for: "asset-today-1")?.scriptTitle, "朴雪红参饮-手持特写")

        // Flush and reload from disk
        store.flushPendingSaves()
        let reloaded = ClipLibraryStore(fileURL: indexURL, nowProvider: { today })
        XCTAssertEqual(reloaded.localIdentifiers(), ["asset-today-2", "asset-today-1"])
        XCTAssertEqual(reloaded.allAppLocalIdentifiers().count, 3)

        // Removing a bad take updates both in-memory index and persisted file
        reloaded.removeClips(localIdentifiers: ["asset-today-1"])
        reloaded.flushPendingSaves()

        let afterDelete = ClipLibraryStore(fileURL: indexURL, nowProvider: { today })
        XCTAssertEqual(afterDelete.localIdentifiers(), ["asset-today-2"])
        XCTAssertNil(afterDelete.meta(for: "asset-today-1"))
    }

    func testViewfinderGeometry9x16AlignmentAndCompactDurationFormatting() {
        // 1. iPhone 17 Pro Max (440 x 956, safeTop = 62, safeBottom = 34)
        let proMax = CameraViewfinderGeometry.compute(
            screenSize: CGSize(width: 440, height: 956),
            safeTop: 62,
            safeBottom: 34
        )
        XCTAssertEqual(proMax.width, 440, accuracy: 0.01)
        XCTAssertEqual(proMax.height, 440.0 * 16.0 / 9.0, accuracy: 0.01)
        // Must sit cleanly below the 28-32pt top status bar (`62 + 38 = 100pt`) with 12pt continuous corner radius
        XCTAssertEqual(proMax.topOffset, 100.0, accuracy: 0.01)
        XCTAssertEqual(proMax.cornerRadius, 12.0, accuracy: 0.01)
        XCTAssertLessThanOrEqual(proMax.topOffset + proMax.height, 956.0)

        // 2. Legacy 16:9 screen (375 x 667, safeTop = 20) degrades gracefully without overflowing bottom
        let se = CameraViewfinderGeometry.compute(
            screenSize: CGSize(width: 375, height: 667),
            safeTop: 20,
            safeBottom: 0
        )
        XCTAssertEqual(se.width, 375, accuracy: 0.01)
        XCTAssertLessThanOrEqual(se.topOffset + se.height, 667.01)
        XCTAssertEqual(se.cornerRadius, 0.0, accuracy: 0.01)

        // 3. Hurricane compact duration formatting
        XCTAssertEqual(GalleryDurationFormatter.formatCompact(7.2), "0:07")
        XCTAssertEqual(GalleryDurationFormatter.formatCompact(19.8), "0:20")
        XCTAssertEqual(GalleryDurationFormatter.formatCompact(65.0), "1:05")
        XCTAssertEqual(GalleryDurationFormatter.formatCompact(3725.0), "1:02:05")
    }
}
