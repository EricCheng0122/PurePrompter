import Foundation
import Combine
import AVFoundation

enum MicInputKind: Equatable {
    case builtIn
    case usbExternal
    case bluetooth
}

struct AudioInputOption: Identifiable, Equatable {
    let uid: String
    let name: String
    let portType: AVAudioSession.Port
    let kind: MicInputKind

    var id: String { uid }

    var kindLabel: String {
        switch kind {
        case .usbExternal: return "USB 外接麦"
        case .bluetooth: return "蓝牙耳机麦"
        case .builtIn: return "手机机内麦"
        }
    }

    var systemIcon: String {
        switch kind {
        case .usbExternal: return "mic.badge.plus"
        case .bluetooth: return "headphones"
        case .builtIn: return "mic.fill"
        }
    }
}

/// Consolidated high-frequency audio meter snapshot (single `objectWillChange` emission per 8-12Hz tick).
struct AudioMeterLevels: Equatable {
    var leftLevel: Float = 0.0
    var rightLevel: Float = 0.0
    var leftPeak: Float = 0.0
    var rightPeak: Float = 0.0
    var isStereo: Bool = false
    var leftClipping: Bool = false
    var rightClipping: Bool = false
    var activeSegments: Int = 0 // 0 ... 10
    var isClipping: Bool = false

    /// Unified mono peak convenience level (0.0 ... 1.0).
    var level: Float {
        max(leftLevel, rightLevel)
    }

    static let zero = AudioMeterLevels()

    /// Deadband comparison matching prior 0.01 threshold to avoid unnecessary SwiftUI redraws.
    func isSignificantlyDifferent(from other: AudioMeterLevels) -> Bool {
        abs(leftLevel - other.leftLevel) >= 0.01
            || abs(rightLevel - other.rightLevel) >= 0.01
            || abs(leftPeak - other.leftPeak) >= 0.01
            || abs(rightPeak - other.rightPeak) >= 0.01
            || isStereo != other.isStereo
            || leftClipping != other.leftClipping
            || rightClipping != other.rightClipping
            || activeSegments != other.activeSegments
            || isClipping != other.isClipping
    }
}

/// Dedicated high-frequency audio level stream (CODE-05, Iron Rule #7).
/// Subscribed strictly by the leaf `Canvas` meter view (`LiveSegmentedAudioMeterView`) so 8-12Hz audio level
/// ticks NEVER wake `ExternalMicNoSignalBannerView` or outer top-bar pill shells.
final class AudioLevelStreamModel: ObservableObject {
    @Published var levels: AudioMeterLevels = .zero
}

/// Isolated observable audio route & alert state (CODE-05, Iron Rule #7).
/// High-frequency levels live in child `levelStream: AudioLevelStreamModel` so route/banner observers do ZERO 12Hz redraws,
/// while `meterState` remains a transparent forwarding accessor for existing callers and unit tests.
final class AudioMeterModel: ObservableObject {
    // MARK: - High-Frequency Child Stream (0.0 ... 1.0)
    let levelStream = AudioLevelStreamModel()

    /// Low-frequency clipping flag (only publishes when clipping state flips between false <-> true).
    @Published var isClippingActive: Bool = false

    var meterState: AudioMeterLevels {
        get { levelStream.levels }
        set {
            levelStream.levels = newValue
            let nextClipping = newValue.isClipping || newValue.leftClipping || newValue.rightClipping
            if isClippingActive != nextClipping {
                isClippingActive = nextClipping
            }
        }
    }

    // MARK: - Low-Frequency Route State
    @Published var micName: String = "iPhone 麦克风"
    @Published var isExternalMic: Bool = false
    @Published var micKind: MicInputKind = .builtIn
    @Published var activeInputUID: String = ""
    @Published var availableInputs: [AudioInputOption] = []
    /// nil = Auto priority (USB Mic > [optional Bluetooth HFP] > Built-in); non-nil = user manually locked this input UID
    @Published var preferredInputUID: String? = nil
    /// True when an external mic receiver (e.g. DJI Mic RX) is connected but audio level has no fluctuation
    @Published var isExternalMicNoSignal: Bool = false
    /// Temporarily hides the large top warning banner until signal recovers, mic reconnects, or a new take begins
    @Published var isNoSignalAlertDismissed: Bool = false

    // MARK: - Read-Only Convenience Accessors (Forwarding to `meterState`)
    var leftLevel: Float { meterState.leftLevel }
    var rightLevel: Float { meterState.rightLevel }
    var leftPeak: Float { meterState.leftPeak }
    var rightPeak: Float { meterState.rightPeak }
    var isStereo: Bool { meterState.isStereo }
    var leftClipping: Bool { meterState.leftClipping }
    var rightClipping: Bool { meterState.rightClipping }
    var activeSegments: Int { meterState.activeSegments }
    var isClipping: Bool { meterState.isClipping }
    var level: Float { meterState.level }

    /// Convenience alias for `micName`.
    var activeRouteName: String {
        get { micName }
        set { micName = newValue }
    }

    /// Convenience alias for `isExternalMicNoSignal`.
    var isExternalMicSilent: Bool {
        get { isExternalMicNoSignal }
        set { isExternalMicNoSignal = newValue }
    }
}

/// Isolated 1Hz recording timer model (Iron Rule #7).
/// Subscribed strictly by the recording duration badge so 1Hz ticks never redraw `MainCameraView` or telemetry views.
final class RecordingTimerModel: ObservableObject {
    @Published var recordingSeconds: Int = 0

    var formattedDuration: String {
        let hrs = recordingSeconds / 3600
        let mins = (recordingSeconds % 3600) / 60
        let secs = recordingSeconds % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }
}

/// Isolated low-frequency camera hardware telemetry, exposure/ISO HUD, storage, thermal, and AE/AF lock status (Iron Rule #7).
/// Decoupled from `CameraManager` and 1Hz `RecordingTimerModel` to eliminate full-screen SwiftUI redraws.
final class CameraTelemetryModel: ObservableObject {
    @Published var remainingMinutes: Int = 0
    @Published var hasStorageEstimate: Bool = false
    @Published var isLowStorage: Bool = false
    @Published var thermalState: ProcessInfo.ThermalState = .nominal
    /// Battery charge level (0.0 ... 1.0), or -1.0 if unavailable.
    @Published var batteryLevel: Float = 1.0
    @Published var isCharging: Bool = false
    @Published var isAEAFLocked: Bool = false
    @Published var currentEVOffset: Float = 0.0
    /// Detected physical telephoto lens zoom display (e.g. "3x", "4x", "5x") and numeric base factor.
    @Published var telephotoZoomDisplay: String = "4x"
    @Published var telephotoBaseFactor: CGFloat = 4.0
    /// Low-frequency active constituent device zoom factor (0.1x deadband deduplicated for live lens badge readout, UI-05).
    @Published var currentDeviceZoomFactor: CGFloat = 1.0
    /// Live ISO readout (moved off CameraManager so 8Hz Auto-ISO ticks never redraw MainCameraView).
    @Published var activeISOLabel: String = "AUTO"
    /// True when 50Hz anti-flicker shutter hits minISO in bright light and highlights are clipping.
    @Published var antiFlickerOverexposureWarning: Bool = false
    /// Structured shutter state (`true` = continuous auto shutter, `false` = 50Hz locked shutter).
    @Published var isAutoShutter: Bool = false

    var isThermalWarning: Bool {
        thermalState == .serious || thermalState == .critical
    }

    var isLowBattery: Bool {
        batteryLevel >= 0 && batteryLevel <= 0.15 && !isCharging
    }
}

/// Unified runtime scrolling state shared between TeleprompterOverlayView, VoiceFollowEngine, and MainCameraView.
/// Eliminates state split between auto-scroll and voice-follow when pausing/resuming mid-recording.
final class PrompterRuntimeState: ObservableObject {
    @Published var isAutoScrolling: Bool = false
    @Published var isPausedByUser: Bool = false
    @Published var resetToken: UUID = UUID()

    func triggerResetToTop() {
        resetToken = UUID()
    }

    func pauseAll() {
        isAutoScrolling = false
        isPausedByUser = true
    }

    func resumeAutoScroll() {
        isPausedByUser = false
        isAutoScrolling = true
    }
}

/// Descriptor for an orphaned/interrupted recording fragment found in `Application Support/PendingRecordings/`
/// on app launch, ready to be salvaged into the Photos library.
struct PendingRecoveryClip: Identifiable, Equatable {
    let id: UUID
    let url: URL
    let createdAt: Date
    let fileSizeBytes: Int64

    init(id: UUID = UUID(), url: URL, createdAt: Date, fileSizeBytes: Int64) {
        self.id = id
        self.url = url
        self.createdAt = createdAt
        self.fileSizeBytes = fileSizeBytes
    }

    var formattedSize: String {
        let mb = Double(fileSizeBytes) / (1024.0 * 1024.0)
        if mb >= 1024.0 {
            return String(format: "%.2f GB", mb / 1024.0)
        }
        return String(format: "%.1f MB", mb)
    }
}
