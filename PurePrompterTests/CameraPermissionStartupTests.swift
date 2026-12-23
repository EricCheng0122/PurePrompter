import XCTest
import AVFoundation
@testable import PurePrompter

final class CameraPermissionStartupTests: XCTestCase {
    private final class MockPermissionProvider: CameraPermissionProviding {
        var videoStatus: AVAuthorizationStatus = .notDetermined
        var audioStatus: AVAuthorizationStatus = .notDetermined
        var requestedMediaTypes: [AVMediaType] = []
        var pendingVideoCompletions: [@Sendable (Bool) -> Void] = []
        var pendingAudioCompletions: [@Sendable (Bool) -> Void] = []

        func authorizationStatus(for mediaType: AVMediaType) -> AVAuthorizationStatus {
            mediaType == .video ? videoStatus : audioStatus
        }

        func requestAccess(for mediaType: AVMediaType, completion: @escaping @Sendable (Bool) -> Void) {
            requestedMediaTypes.append(mediaType)
            if mediaType == .video {
                pendingVideoCompletions.append(completion)
            } else if mediaType == .audio {
                pendingAudioCompletions.append(completion)
            }
        }

        func completeNextVideo(granted: Bool) {
            videoStatus = granted ? .authorized : .denied
            let handler = pendingVideoCompletions.removeFirst()
            handler(granted)
        }

        func completeNextAudio(granted: Bool) {
            audioStatus = granted ? .authorized : .denied
            let handler = pendingAudioCompletions.removeFirst()
            handler(granted)
        }
    }

    // 1. Both notDetermined: requests video first, never requests audio before video resolves, then strictly serial audio
    func testColdLaunchNotDeterminedRequestsVideoThenAudioSerially() {
        let provider = MockPermissionProvider()
        let coordinator = CameraPermissionAndStartupCoordinator(permissionProvider: provider)
        var startedWithAudio: [Bool] = []
        coordinator.onStartSessionRequested = { hasAudio, done in
            startedWithAudio.append(hasAudio)
            done(true, nil)
        }

        coordinator.start(autoPrompt: true)
        XCTAssertEqual(coordinator.state, .requestingVideo)
        XCTAssertEqual(provider.requestedMediaTypes, [.video])
        XCTAssertTrue(startedWithAudio.isEmpty)

        // Grant video -> immediately transitions to requestingAudio (serial)
        provider.completeNextVideo(granted: true)
        XCTAssertEqual(coordinator.state, .requestingAudio)
        XCTAssertEqual(provider.requestedMediaTypes, [.video, .audio])
        XCTAssertTrue(startedWithAudio.isEmpty)

        // Grant audio -> starts session with audio
        provider.completeNextAudio(granted: true)
        XCTAssertEqual(startedWithAudio, [true])
        XCTAssertEqual(coordinator.state, .running(hasAudio: true))
    }

    // 2. Video already authorized, audio notDetermined: only requests audio
    func testVideoAuthorizedAudioNotDeterminedRequestsAudioOnly() {
        let provider = MockPermissionProvider()
        provider.videoStatus = .authorized
        provider.audioStatus = .notDetermined

        let coordinator = CameraPermissionAndStartupCoordinator(permissionProvider: provider)
        coordinator.onStartSessionRequested = { _, done in done(true, nil) }

        coordinator.start(autoPrompt: true)
        XCTAssertEqual(provider.requestedMediaTypes, [.audio])
        XCTAssertEqual(coordinator.state, .requestingAudio)

        provider.completeNextAudio(granted: true)
        XCTAssertEqual(coordinator.state, .running(hasAudio: true))
    }

    // 3. Video denied: never requests audio, enters .denied
    func testVideoDeniedDoesNotRequestAudioAndEntersDenied() {
        let provider = MockPermissionProvider()
        provider.videoStatus = .denied
        provider.audioStatus = .notDetermined

        let coordinator = CameraPermissionAndStartupCoordinator(permissionProvider: provider)
        var sessionStartCount = 0
        coordinator.onStartSessionRequested = { _, done in
            sessionStartCount += 1
            done(true, nil)
        }

        coordinator.start(autoPrompt: true)
        XCTAssertTrue(provider.requestedMediaTypes.isEmpty)
        XCTAssertEqual(sessionStartCount, 0)
        XCTAssertEqual(coordinator.state, .denied)
    }

    // 4. Audio denied: camera session still starts in silent mode (.running(hasAudio: false))
    func testAudioDeniedStillStartsSilentCameraSession() {
        let provider = MockPermissionProvider()
        provider.videoStatus = .authorized
        provider.audioStatus = .denied

        let coordinator = CameraPermissionAndStartupCoordinator(permissionProvider: provider)
        var startedWithAudio: [Bool] = []
        coordinator.onStartSessionRequested = { hasAudio, done in
            startedWithAudio.append(hasAudio)
            done(true, nil)
        }

        coordinator.start(autoPrompt: true)
        XCTAssertTrue(provider.requestedMediaTypes.isEmpty)
        XCTAssertEqual(startedWithAudio, [false])
        XCTAssertEqual(coordinator.state, .running(hasAudio: false))
    }

    // 5. Idempotency: calling start again while in-flight produces zero duplicate requests
    func testRepeatedStartWhileRequestInFlightIsIdempotent() {
        let provider = MockPermissionProvider()
        let coordinator = CameraPermissionAndStartupCoordinator(permissionProvider: provider)
        coordinator.onStartSessionRequested = { _, done in done(true, nil) }

        coordinator.start(autoPrompt: true)
        coordinator.start(autoPrompt: true)
        coordinator.refreshAfterReturningFromSettings()

        XCTAssertEqual(provider.requestedMediaTypes, [.video])
        XCTAssertEqual(coordinator.state, .requestingVideo)
    }

    // 6. Returning from System Settings after user grants video recovers automatically
    func testRefreshAfterReturningFromSettingsRecoversFromDenied() {
        let provider = MockPermissionProvider()
        provider.videoStatus = .denied
        provider.audioStatus = .authorized

        let coordinator = CameraPermissionAndStartupCoordinator(permissionProvider: provider)
        coordinator.onStartSessionRequested = { _, done in done(true, nil) }

        coordinator.start(autoPrompt: true)
        XCTAssertEqual(coordinator.state, .denied)

        // User enables camera in iOS Settings and returns to foreground
        provider.videoStatus = .authorized
        coordinator.refreshAfterReturningFromSettings()
        XCTAssertEqual(coordinator.state, .running(hasAudio: true))
    }

    // 7. Entire startup flow strictly requests only .video/.audio and never touches SFSpeechRecognizer
    func testStartupFlowNeverRequestsSpeechRecognition() {
        let provider = MockPermissionProvider()
        let coordinator = CameraPermissionAndStartupCoordinator(permissionProvider: provider)
        coordinator.onStartSessionRequested = { _, done in done(true, nil) }

        coordinator.start(autoPrompt: true)
        provider.completeNextVideo(granted: true)
        provider.completeNextAudio(granted: false)

        XCTAssertEqual(provider.requestedMediaTypes, [.video, .audio])
        XCTAssertEqual(coordinator.state, .running(hasAudio: false))
    }
}
