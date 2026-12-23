import XCTest
import os
@testable import PurePrompter

@MainActor
final class MainCameraViewModelTests: XCTestCase {
    private final class MockClock: Clock, @unchecked Sendable {
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        var currentMonotonic: CFAbsoluteTime = 100.0
        func now() -> Date { currentNow }
        func monotonicNow() -> CFAbsoluteTime { currentMonotonic }
    }

    private final class MockPhotoSaver: PhotoSaving, @unchecked Sendable {
        var shouldFail = false
        var savedDurations: [TimeInterval] = []

        func saveVideoToPhotos(fileURL: URL, duration: TimeInterval) async throws -> RecordedClipInfo {
            savedDurations.append(duration)
            if shouldFail {
                throw NSError(domain: "MockPhotoSaver", code: -1, userInfo: [NSLocalizedDescriptionKey: "Disk full"])
            }
            return RecordedClipInfo(
                id: "mock-asset-\(savedDurations.count)",
                tempFileURL: nil,
                thumbnail: nil,
                duration: duration,
                recordedAt: Date()
            )
        }

        func saveVideoToPhotos(
            fileURL: URL,
            duration: TimeInterval,
            completion: @escaping (Result<RecordedClipInfo, Error>) -> Void
        ) {
            Task {
                do {
                    let clip = try await saveVideoToPhotos(fileURL: fileURL, duration: duration)
                    completion(.success(clip))
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }

    private var suiteName: String!
    private var testDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.pureprompter.vmTests.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        super.tearDown()
    }

    // 1. Rapid double-tap on record button within 0.35s triggers recording start strictly once
    func testRapidRecordDoubleTapTriggersOnlyOnce() async {
        let clock = MockClock()
        let vm = MainCameraViewModel(clock: clock)
        let settings = CameraSettings(defaults: testDefaults)
        let prompterRuntime = PrompterRuntimeState()
        let voiceFollow = VoiceFollowEngine()

        var isStarting = false
        var startRecordingCount = 0

        let context = MainCameraViewModel.RecordActionContext(
            isStartingRecording: { isStarting },
            setStartingRecording: { isStarting = $0 },
            isRecording: { false },
            isSessionRunning: { true },
            startSession: {},
            stopRecording: {},
            checkAudioReady: { completion in completion(.ready) },
            dismissExternalMicNoSignalAlert: {},
            startRecording: { startRecordingCount += 1 },
            triggerWarningHaptic: {}
        )

        vm.handleRecordButtonTap(context: context, settings: settings, prompterRuntime: prompterRuntime, voiceFollowEngine: voiceFollow)
        // Second tap 0.1s later (inside 0.35s debounce window) must be ignored
        clock.currentNow = clock.currentNow.addingTimeInterval(0.10)
        clock.currentMonotonic += 0.10
        vm.handleRecordButtonTap(context: context, settings: settings, prompterRuntime: prompterRuntime, voiceFollowEngine: voiceFollow)

        // Allow internal @MainActor Task inside checkAudioReady callback to execute
        try? await Task.sleep(nanoseconds: 25_000_000)

        XCTAssertEqual(startRecordingCount, 1)
        XCTAssertTrue(isStarting)
    }

    // 2. Recording start error resets isStartingRecording back to false and stops scrolling
    func testRecordingStartFailureResetsIsStartingRecording() {
        let vm = MainCameraViewModel(clock: MockClock())
        let prompterRuntime = PrompterRuntimeState()
        prompterRuntime.isAutoScrolling = true
        var isStarting = true

        vm.handleRecordingError(
            "编码器启动失败",
            setStartingRecording: { isStarting = $0 },
            prompterRuntime: prompterRuntime
        )

        XCTAssertFalse(isStarting)
        XCTAssertFalse(prompterRuntime.isAutoScrolling)
    }

    // 3 & 4. Save failure enters retryable state preserving PTS duration; retry success clears pendingFailedSave
    func testSaveFailureEntersRetryStateAndRetrySuccessClearsIt() async {
        let vm = MainCameraViewModel(clock: MockClock())
        let saver = MockPhotoSaver()
        saver.shouldFail = true

        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("retry_\(UUID().uuidString).mov")
        let mediaPTSDuration: TimeInterval = 18.75

        let bgCompletedCount = OSAllocatedUnfairLock(initialState: 0)
        let failTask = vm.saveRecordedClipToPhotos(
            photoSaver: saver,
            fileURL: tempURL,
            duration: mediaPTSDuration,
            wasInterrupted: false,
            onBackgroundSaveCompleted: { bgCompletedCount.withLock { $0 += 1 } }
        )
        await failTask.value

        XCTAssertNotNil(vm.pendingFailedSave)
        XCTAssertEqual(vm.pendingFailedSave?.url, tempURL)
        XCTAssertEqual(vm.pendingFailedSave?.duration ?? -1, mediaPTSDuration, accuracy: 0.001)
        XCTAssertEqual(bgCompletedCount.withLock { $0 }, 1)

        // Retry succeeds -> clears pendingFailedSave and notifies completion
        saver.shouldFail = false
        let retryTask = vm.retryFailedSave(
            photoSaver: saver,
            onBackgroundSaveCompleted: { bgCompletedCount.withLock { $0 += 1 } }
        )
        XCTAssertNotNil(retryTask)
        await retryTask?.value

        XCTAssertNil(vm.pendingFailedSave)
        XCTAssertEqual(bgCompletedCount.withLock { $0 }, 2)
        XCTAssertEqual(saver.savedDurations, [mediaPTSDuration, mediaPTSDuration])
    }

    // 5. Stale lens-switch failure rollback closure must NOT overwrite newer user lens selection
    func testRapidLensSwitchStaleFailureRollbackDoesNotOverwriteLatestLens() async {
        let vm = MainCameraViewModel(clock: MockClock())
        let settings = CameraSettings(defaults: testDefaults)
        settings.selectedLens = .front
        let prompterRuntime = PrompterRuntimeState()

        var firstFailureRollback: (@Sendable (CameraLensOption) -> Void)?

        // First switch: front -> rearWide (captures rollback closure without firing yet)
        vm.switchToLens(.rearWide, settings: settings, prompterRuntime: prompterRuntime, isRecordEngaged: false) { _, _, onFailure in
            firstFailureRollback = onFailure
        }
        XCTAssertEqual(settings.selectedLens, .rearWide)

        // Second switch immediately after: rearWide -> rearTelephoto
        vm.switchToLens(.rearTelephoto, settings: settings, prompterRuntime: prompterRuntime, isRecordEngaged: false) { _, _, _ in }
        XCTAssertEqual(settings.selectedLens, .rearTelephoto)

        // Now the stale first switch reports failure and attempts to roll back to .front
        firstFailureRollback?(.front)
        try? await Task.sleep(nanoseconds: 25_000_000)

        // Latest selection (.rearTelephoto) must remain intact!
        XCTAssertEqual(settings.selectedLens, .rearTelephoto)
    }
}
