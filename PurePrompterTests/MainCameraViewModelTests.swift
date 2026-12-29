import XCTest
import Combine
import UIKit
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
        var savedRecordingIDs: [UInt64?] = []
        var delayByFileName: [String: UInt64] = [:]
        var onSaveStarted: (@Sendable (String) -> Void)?
        var onSaveCompleted: (@Sendable (String) -> Void)?

        func saveVideoToPhotos(fileURL: URL, duration: TimeInterval) async throws -> RecordedClipInfo {
            try await saveVideoToPhotos(fileURL: fileURL, duration: duration, recordingID: nil)
        }

        func saveVideoToPhotos(fileURL: URL, duration: TimeInterval, recordingID: UInt64?) async throws -> RecordedClipInfo {
            let name = fileURL.lastPathComponent
            onSaveStarted?(name)
            if let delayNs = delayByFileName[name], delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            savedDurations.append(duration)
            savedRecordingIDs.append(recordingID)
            if shouldFail {
                throw NSError(domain: "MockPhotoSaver", code: -1, userInfo: [NSLocalizedDescriptionKey: "Disk full"])
            }
            onSaveCompleted?(name)
            return RecordedClipInfo(
                id: "mock-asset-\(name)",
                tempFileURL: nil,
                thumbnail: nil,
                duration: duration,
                recordedAt: Date(),
                recordingID: recordingID
            )
        }

        func saveVideoToPhotos(
            fileURL: URL,
            duration: TimeInterval,
            completion: @escaping (Result<RecordedClipInfo, Error>) -> Void
        ) {
            Task {
                do {
                    let clip = try await saveVideoToPhotos(fileURL: fileURL, duration: duration, recordingID: nil)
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

    // 6. Slow take A + fast take B: FIFO serial queue guarantees A finishes first, B commits last, and lastClip points to B
    func testSlowTakeAAndFastTakeBPreservesTakeBAsLatestClip() async {
        let vm = MainCameraViewModel(clock: MockClock())
        let saver = MockPhotoSaver()
        let urlA = FileManager.default.temporaryDirectory.appendingPathComponent("takeA_slow.mov")
        let urlB = FileManager.default.temporaryDirectory.appendingPathComponent("takeB_fast.mov")
        saver.delayByFileName["takeA_slow.mov"] = 140_000_000 // 140ms slow save
        saver.delayByFileName["takeB_fast.mov"] = 10_000_000  // 10ms fast save

        let completionOrder = OSAllocatedUnfairLock(initialState: [String]())
        saver.onSaveCompleted = { name in
            completionOrder.withLock { $0.append(name) }
        }

        let taskA = vm.saveRecordedClipToPhotos(
            photoSaver: saver,
            recordingID: 1,
            fileURL: urlA,
            duration: 42.0,
            wasInterrupted: false
        )
        let taskB = vm.saveRecordedClipToPhotos(
            photoSaver: saver,
            recordingID: 2,
            fileURL: urlB,
            duration: 5.0,
            wasInterrupted: false
        )

        await taskA.value
        await taskB.value

        XCTAssertEqual(completionOrder.withLock { $0 }, ["takeA_slow.mov", "takeB_fast.mov"])
        XCTAssertEqual(vm.latestConfirmedClip?.id, "mock-asset-takeB_fast.mov")
        XCTAssertEqual(vm.latestConfirmedClip?.recordingID, 2)
        XCTAssertEqual(saver.savedRecordingIDs, [1, 2])
    }

    // 7. User starts & stops take B while take A save is still in flight; both commit cleanly and B wins lastClip
    func testTakeBStartedWhileTakeASaveInFlightPreservesTakeBAsLatest() async {
        let clock = MockClock()
        let vm = MainCameraViewModel(clock: clock)
        let saver = MockPhotoSaver()
        let urlA = FileManager.default.temporaryDirectory.appendingPathComponent("takeA_inflight.mov")
        let urlB = FileManager.default.temporaryDirectory.appendingPathComponent("takeB_next.mov")
        saver.delayByFileName["takeA_inflight.mov"] = 120_000_000
        saver.delayByFileName["takeB_next.mov"] = 15_000_000

        let taskA = vm.saveRecordedClipToPhotos(
            photoSaver: saver,
            recordingID: 10,
            fileURL: urlA,
            duration: 30.0,
            wasInterrupted: false
        )

        // While A is still saving, user starts take B immediately
        try? await Task.sleep(nanoseconds: 20_000_000)
        var startedTakeB = false
        let settings = CameraSettings(defaults: testDefaults)
        let prompterRuntime = PrompterRuntimeState()
        let voiceFollow = VoiceFollowEngine()
        var isStarting = false
        let context = MainCameraViewModel.RecordActionContext(
            isStartingRecording: { isStarting },
            setStartingRecording: { isStarting = $0 },
            isRecording: { false },
            isSessionRunning: { true },
            startSession: {},
            stopRecording: {},
            checkAudioReady: { completion in completion(.ready) },
            dismissExternalMicNoSignalAlert: {},
            startRecording: { startedTakeB = true },
            triggerWarningHaptic: {}
        )
        vm.handleRecordButtonTap(context: context, settings: settings, prompterRuntime: prompterRuntime, voiceFollowEngine: voiceFollow)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(startedTakeB, "User must be able to start take B while take A is still saving")

        let taskB = vm.saveRecordedClipToPhotos(
            photoSaver: saver,
            recordingID: 11,
            fileURL: urlB,
            duration: 6.0,
            wasInterrupted: false
        )

        await taskA.value
        await taskB.value

        XCTAssertEqual(vm.latestConfirmedClip?.id, "mock-asset-takeB_next.mov")
        XCTAssertEqual(vm.latestConfirmedClip?.recordingID, 11)
    }

    // 8. PhotoLibraryManager direct recordingID guard: out-of-order late arrival of take A cannot clobber take B
    func testPhotoLibraryManagerIgnoresOutOfOrderOlderRecordingID() {
        let photoManager = PhotoLibraryManager()
        let clipB = RecordedClipInfo(
            id: "asset-B",
            tempFileURL: nil,
            thumbnail: nil,
            duration: 4.5,
            recordedAt: Date(),
            recordingID: 2
        )
        let clipA = RecordedClipInfo(
            id: "asset-A",
            tempFileURL: nil,
            thumbnail: nil,
            duration: 38.0,
            recordedAt: Date(),
            recordingID: 1
        )

        photoManager.commitSavedClipIfLatest(clipB)
        XCTAssertEqual(photoManager.lastClip?.id, "asset-B")

        // Late completion of older take A must NOT overwrite lastClip
        photoManager.commitSavedClipIfLatest(clipA)
        XCTAssertEqual(photoManager.lastClip?.id, "asset-B")
        XCTAssertEqual(photoManager.lastClip?.recordingID, 2)
    }

    // 9. CODE-02: Token-keyed background task pool keeps background execution alive until ALL concurrent queued saves finish
    func testRefCountedBackgroundOperationPoolKeepsAliveUntilAllConcurrentSavesFinish() {
        var nextRawID = 100
        var activeRawIDs: Set<Int> = []
        var expirations: [Int: () -> Void] = [:]

        let coordinator = RecordingLifecycleCoordinator(
            beginHandler: { _, expiration in
                nextRawID += 1
                let assigned = nextRawID
                activeRawIDs.insert(assigned)
                expirations[assigned] = expiration
                return UIBackgroundTaskIdentifier(rawValue: assigned)
            },
            endHandler: { taskID in
                activeRawIDs.remove(taskID.rawValue)
            }
        )

        let tokenA = coordinator.beginBackgroundOperation(named: "SaveTakeA")
        let tokenB = coordinator.beginBackgroundOperation(named: "SaveTakeB")
        XCTAssertEqual(coordinator.activeBackgroundOperationCount, 2)
        XCTAssertEqual(activeRawIDs.count, 2)

        // Take A finishes first while Take B is still saving in background -> Take B's background task MUST remain alive!
        coordinator.endBackgroundOperation(tokenA)
        XCTAssertEqual(coordinator.activeBackgroundOperationCount, 1)
        XCTAssertEqual(activeRawIDs.count, 1)

        // Take B finishes -> all background tasks cleanly released
        coordinator.endBackgroundOperation(tokenB)
        XCTAssertEqual(coordinator.activeBackgroundOperationCount, 0)
        XCTAssertTrue(activeRawIDs.isEmpty)

        // System expiration callback also cleans up its token deterministically
        let tokenC = coordinator.beginBackgroundOperation(named: "ExpiringSave")
        XCTAssertEqual(coordinator.activeBackgroundOperationCount, 1)
        if let expID = activeRawIDs.first {
            expirations[expID]?()
        }
        XCTAssertEqual(coordinator.activeBackgroundOperationCount, 0)
        coordinator.endBackgroundOperation(tokenC) // idempotent double-end safety
        XCTAssertTrue(activeRawIDs.isEmpty)
    }

    // 10. UI-05: Re-tapping active rear lens resets pinch zoom to native optical baseline without triggering lens switch
    func testReTappingActiveRearLensResetsPinchZoomWithoutSwitchingLens() {
        let vm = MainCameraViewModel(clock: MockClock())
        let settings = CameraSettings(defaults: testDefaults)
        settings.selectedLens = .rearWide
        let prompterRuntime = PrompterRuntimeState()

        var resetCallCount = 0
        var switchCallCount = 0

        vm.switchToLens(
            .rearWide,
            settings: settings,
            prompterRuntime: prompterRuntime,
            isRecordEngaged: false,
            onResetActiveLensZoom: {
                resetCallCount += 1
                return true
            },
            telephotoDisplayLabel: "4x",
            performSwitch: { _, _, _ in
                switchCallCount += 1
            }
        )

        XCTAssertEqual(resetCallCount, 1)
        XCTAssertEqual(switchCallCount, 0)
        XCTAssertEqual(settings.selectedLens, .rearWide)

        // Verify live zoom badge formatting across constituent rear lenses
        XCTAssertEqual(
            CameraLensOption.rearWide.activeZoomBadgeLabel(deviceZoomFactor: 1.0, telephotoZoomDisplay: "4x", telephotoBaseFactor: 4.0),
            "1x"
        )
        XCTAssertEqual(
            CameraLensOption.rearWide.activeZoomBadgeLabel(deviceZoomFactor: 1.6, telephotoZoomDisplay: "4x", telephotoBaseFactor: 4.0),
            "1.6x"
        )
        XCTAssertEqual(
            CameraLensOption.rearUltraWide.activeZoomBadgeLabel(deviceZoomFactor: 1.0, telephotoZoomDisplay: "4x", telephotoBaseFactor: 4.0),
            "0.5x"
        )
        XCTAssertEqual(
            CameraLensOption.rearTelephoto.activeZoomBadgeLabel(deviceZoomFactor: 1.5, telephotoZoomDisplay: "4x", telephotoBaseFactor: 4.0),
            "6x"
        )
    }

    // 11. CODE-05: Normal 12Hz level updates publish ONLY on child `levelStream`, causing 0 redraws on `AudioMeterModel` route/banner observers
    func testAudioMeterLevelStreamIsolationDoesNotTriggerRouteModelWillChange() {
        let meter = AudioMeterModel()
        var routeChangeCount = 0
        var levelStreamChangeCount = 0
        var cancellables = Set<AnyCancellable>()

        meter.objectWillChange.sink { _ in
            routeChangeCount += 1
        }.store(in: &cancellables)

        meter.levelStream.objectWillChange.sink { _ in
            levelStreamChangeCount += 1
        }.store(in: &cancellables)

        // Simulate 10 frames of normal speech audio levels (no clipping transition)
        for step in 1...10 {
            let v = Float(step) * 0.06
            meter.meterState = AudioMeterLevels(
                leftLevel: v,
                rightLevel: v * 0.9,
                leftPeak: v,
                rightPeak: v,
                isStereo: true,
                leftClipping: false,
                rightClipping: false,
                activeSegments: min(8, step),
                isClipping: false
            )
        }

        XCTAssertEqual(levelStreamChangeCount, 10, "Leaf Canvas levelStream should receive all 10 level updates")
        XCTAssertEqual(routeChangeCount, 0, "Outer AudioMeterModel route/banner observers must incur ZERO redraws")
    }
}
