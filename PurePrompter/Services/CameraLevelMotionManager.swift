import Foundation
import CoreMotion
import UIKit

enum CameraLevelMode: Equatable {
    /// Upright shooting (|pitch| <= 75°): dual-axis Roll + Pitch HUD
    case horizon
    /// Flat-lay downward (pitch < -75°) or upward (pitch > 75°): dual crosshair HUD
    case flatSurface
}

/// Consolidated value-type HUD state so CameraLevelHUDView only redraws on meaningful motion changes (>= 0.15° or lock transition).
struct LevelHUDState: Equatable {
    var rollDegrees: Double = 0.0
    var pitchDegrees: Double = 0.0
    var isRollLevel: Bool = false
    var isPitchLevel: Bool = false
    var isDualAxisLevel: Bool = false
    var isActive: Bool = false

    // Extended fields for full dual-axis + flat-lay HUD rendering
    var mode: CameraLevelMode = .horizon
    var filteredRollDeg: Double = 0.0
    var flatOffsetX: Double = 0.0
    var flatOffsetY: Double = 0.0
    var isFlatLocked: Bool = false
    var lockPulseToken: Int = 0
}

/// Isolated observable model for CameraLevelHUDView so MainCameraView (holding CameraLevelMotionManager via @StateObject)
/// NEVER receives 20-60Hz objectWillChange redraws during handheld shooting (Iron Rule #7).
final class LevelHUDModel: ObservableObject {
    @Published var hudState: LevelHUDState = LevelHUDState()
}

/// Isolated CoreMotion manager for the dual-axis electronic spirit level.
/// Holds zero @Published properties itself; CameraLevelHUDView subscribes strictly to `hudModel` (Iron Rule #7).
/// Delegates all 3D gravity math, EMA filtering, hysteresis, and deadband deduplication to `LevelMotionProcessor`.
final class CameraLevelMotionManager: ObservableObject {
    // MARK: - Isolated Sub-Model (Zero MainCameraView Redraws!)
    let hudModel = LevelHUDModel()

    // MARK: - Read-only Compatibility Accessors (zero @Published on manager)
    var hudState: LevelHUDState { hudModel.hudState }
    var mode: CameraLevelMode { hudModel.hudState.mode }
    var displayRollDeg: Double { hudModel.hudState.rollDegrees }
    var displayPitchDeg: Double { hudModel.hudState.pitchDegrees }
    var filteredRollDeg: Double { hudModel.hudState.filteredRollDeg }
    var flatOffsetX: Double { hudModel.hudState.flatOffsetX }
    var flatOffsetY: Double { hudModel.hudState.flatOffsetY }
    var isRollLocked: Bool { hudModel.hudState.isRollLevel }
    var isPitchLocked: Bool { hudModel.hudState.isPitchLevel }
    var isFlatLocked: Bool { hudModel.hudState.isFlatLocked }
    var lockPulseToken: Int { hudModel.hudState.lockPulseToken }
    var isActive: Bool { hudModel.hudState.isActive }

    // MARK: - Private CoreMotion & Thread-Safe State
    private let motionManager = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.pureprompter.level.motion"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInteractive
        return q
    }()

    private let stateLock = NSLock()
    private var isRecordingFlag: Bool = false
    private var isEnabledFlag: Bool = true
    private var isRunningFlag: Bool = false
    private var processor = LevelMotionProcessor()

    // Main-thread only
    private var hapticGenerator: UIImpactFeedbackGenerator?

    deinit {
        stop()
    }

    // MARK: - Lifecycle Control
    private func applyUpdateInterval(isRecording: Bool) {
        // 60Hz in standby for smooth alignment; 20Hz in recording ghost mode to minimize CPU/battery
        let targetInterval: TimeInterval = isRecording ? (1.0 / 20.0) : (1.0 / 60.0)
        if abs(motionManager.deviceMotionUpdateInterval - targetInterval) > 0.001 {
            motionManager.deviceMotionUpdateInterval = targetInterval
        }
    }

    func start(isRecording: Bool, enabled: Bool) {
        stateLock.lock()
        isRecordingFlag = isRecording
        isEnabledFlag = enabled
        let alreadyRunning = isRunningFlag
        stateLock.unlock()

        guard enabled, motionManager.isDeviceMotionAvailable else {
            stop()
            return
        }

        if !isRecording {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.hapticGenerator == nil {
                    self.hapticGenerator = UIImpactFeedbackGenerator(style: .rigid)
                }
                self.hapticGenerator?.prepare()
            }
        }

        applyUpdateInterval(isRecording: isRecording)
        guard !alreadyRunning else { return }

        stateLock.lock()
        isRunningFlag = true
        processor.resetFilter(isActive: true)
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if !self.hudModel.hudState.isActive {
                var next = self.hudModel.hudState
                next.isActive = true
                self.hudModel.hudState = next
            }
        }

        motionManager.startDeviceMotionUpdates(to: motionQueue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            self.processMotionOnMotionQueue(motion)
        }
    }

    func updateState(isRecording: Bool, enabled: Bool) {
        stateLock.lock()
        isRecordingFlag = isRecording
        isEnabledFlag = enabled
        let running = isRunningFlag
        stateLock.unlock()

        if !enabled {
            stop()
            return
        }

        if !running {
            start(isRecording: isRecording, enabled: enabled)
        } else {
            applyUpdateInterval(isRecording: isRecording)
            if !isRecording {
                DispatchQueue.main.async { [weak self] in
                    self?.hapticGenerator?.prepare()
                }
            }
        }
    }

    func stop() {
        stateLock.lock()
        let wasRunning = isRunningFlag
        isRunningFlag = false
        processor.resetFilter(isActive: false)
        stateLock.unlock()

        if wasRunning {
            motionManager.stopDeviceMotionUpdates()
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.hudModel.hudState.isActive {
                var next = self.hudModel.hudState
                next.isActive = false
                self.hudModel.hudState = next
            }
        }
    }

    // MARK: - Motion Queue Processing
    private func processMotionOnMotionQueue(_ motion: CMDeviceMotion) {
        let g = motion.gravity

        stateLock.lock()
        let running = isRunningFlag
        let enabled = isEnabledFlag
        let recording = isRecordingFlag
        guard running && enabled else {
            stateLock.unlock()
            return
        }
        let output = processor.processGravity(gx: g.x, gy: g.y, gz: g.z)
        stateLock.unlock()

        guard output.shouldPublish else { return }

        // Strictly mute all haptics while recording (Iron Rule #8: protects OIS & microphone audio!)
        let shouldFireHaptic = output.didTriggerNewLock && !recording
        let candidate = output.state

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.hudModel.hudState != candidate {
                self.hudModel.hudState = candidate
            }

            if shouldFireHaptic {
                // Re-verify recording state right before firing Taptic Engine
                self.stateLock.lock()
                let currentlyRecording = self.isRecordingFlag
                self.stateLock.unlock()
                guard !currentlyRecording else { return }

                if self.hapticGenerator == nil {
                    self.hapticGenerator = UIImpactFeedbackGenerator(style: .rigid)
                }
                self.hapticGenerator?.impactOccurred(intensity: 0.78)
                self.hapticGenerator?.prepare()
            }
        }
    }
}
