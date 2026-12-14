import Foundation
import SwiftUI

enum CameraLensOption: String, CaseIterable, Codable, Identifiable {
    case front = "front"
    case rearUltraWide = "rear_05x"
    case rearWide = "rear_1x"
    case rearWide2x = "rear_2x"
    case rearTelephoto = "rear_4x"

    var id: String { rawValue }

    var isFront: Bool { self == .front }

    var shortLabel: String {
        switch self {
        case .front: return "前置"
        case .rearUltraWide: return "0.5x"
        case .rearWide: return "1x"
        case .rearWide2x: return "2x"
        case .rearTelephoto: return "4x"
        }
    }

    var statusTag: String {
        switch self {
        case .front: return "前置"
        case .rearUltraWide: return "后置0.5x"
        case .rearWide: return "后置1x"
        case .rearWide2x: return "后置2x"
        case .rearTelephoto: return "后置4x"
        }
    }

    var targetZoomFactor: CGFloat {
        switch self {
        case .rearWide2x: return 2.0
        default: return 1.0
        }
    }
}

enum VideoFrameRate: Int, CaseIterable, Codable, Identifiable {
    case fps60 = 60
    case fps50 = 50
    case fps30 = 30

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .fps60: return "4K 60fps"
        case .fps50: return "4K 50fps"
        case .fps30: return "4K 30fps"
        }
    }

    var shortLabel: String {
        "\(rawValue)P"
    }

    /// Optimal shutter denominator for 50Hz anti-flicker under Chinese AC lighting.
    var antiFlickerShutterDenominator: Int32 {
        switch self {
        case .fps60, .fps50: return 100 // 1/100s
        case .fps30: return 50          // 1/50s
        }
    }
}

enum WhiteBalanceModeSetting: String, CaseIterable, Codable, Identifiable {
    case auto = "auto"
    case lockedCurrent = "locked"
    case manualKelvin = "manual"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "自动"
        case .lockedCurrent: return "锁定当前"
        case .manualKelvin: return "手动色温"
        }
    }
}

enum PrompterHeightPreset: String, CaseIterable, Codable, Identifiable {
    case compact = "compact"
    case standard = "standard"
    case large = "large"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .compact: return "紧凑"
        case .standard: return "标准"
        case .large: return "宽大"
        }
    }

    var heightPoints: CGFloat {
        switch self {
        case .compact: return 170
        case .standard: return 240
        case .large: return 330
        }
    }
}

final class CameraSettings: ObservableObject {
    private let defaults = UserDefaults.standard

    // MARK: - Camera & Image Quality
    @Published var selectedLens: CameraLensOption {
        didSet { defaults.set(selectedLens.rawValue, forKey: Keys.selectedLens) }
    }
    @Published var frameRate: VideoFrameRate {
        didSet { defaults.set(frameRate.rawValue, forKey: Keys.frameRate) }
    }
    /// 50Hz anti-flicker (locks shutter to 1/100s at 60/50fps or 1/50s at 30fps with smooth Auto-ISO)
    @Published var antiFlicker50Hz: Bool {
        didSet { defaults.set(antiFlicker50Hz, forKey: Keys.antiFlicker50Hz) }
    }
    /// Lock ISO completely when 50Hz anti-flicker is enabled (useful in fixed studio lighting)
    @Published var lockISO: Bool {
        didSet { defaults.set(lockISO, forKey: Keys.lockISO) }
    }
    /// Automatically lock current White Balance & ISO the moment recording starts (prevents color drift & exposure breathing)
    @Published var lockExposureAndWBDuringRecording: Bool {
        didSet { defaults.set(lockExposureAndWBDuringRecording, forKey: Keys.lockExposureAndWBDuringRecording) }
    }
    /// Strong visual + haptic alert when an external mic receiver (e.g. DJI Mic RX) is connected but audio level has no fluctuation
    @Published var externalMicNoSignalAlert: Bool {
        didSet { defaults.set(externalMicNoSignalAlert, forKey: Keys.externalMicNoSignalAlert) }
    }
    /// Exposure compensation in EV (-2.0 ... +2.0)
    @Published var exposureBias: Float {
        didSet { defaults.set(exposureBias, forKey: Keys.exposureBias) }
    }
    /// White balance mode
    @Published var wbMode: WhiteBalanceModeSetting {
        didSet { defaults.set(wbMode.rawValue, forKey: Keys.wbMode) }
    }
    /// Manual color temperature in Kelvin (3000K ... 7500K)
    @Published var wbKelvin: Float {
        didSet { defaults.set(wbKelvin, forKey: Keys.wbKelvin) }
    }
    /// Manual tint (-50 ... +50)
    @Published var wbTint: Float {
        didSet { defaults.set(wbTint, forKey: Keys.wbTint) }
    }
    /// false = auto un-mirror final recording (text on product bottles reads forward); true = keep mirrored
    @Published var mirrorRecordedVideo: Bool {
        didSet { defaults.set(mirrorRecordedVideo, forKey: Keys.mirrorRecordedVideo) }
    }

    // MARK: - Teleprompter Preferences
    /// Fine-grained scroll speed: 1.0 ... 10.0 in 0.1 increments
    @Published var scrollSpeed: Double {
        didSet { defaults.set(scrollSpeed, forKey: Keys.scrollSpeed) }
    }
    @Published var fontSize: Double {
        didSet { defaults.set(fontSize, forKey: Keys.fontSize) }
    }
    @Published var lineSpacing: Double {
        didSet { defaults.set(lineSpacing, forKey: Keys.lineSpacing) }
    }
    @Published var overlayOpacity: Double {
        didSet { defaults.set(overlayOpacity, forKey: Keys.overlayOpacity) }
    }
    @Published var prompterHeight: Double {
        didSet { defaults.set(prompterHeight, forKey: Keys.prompterHeight) }
    }
    /// Highlight the first paragraph (3-second hook) in warm yellow
    @Published var highlightHook: Bool {
        didSet { defaults.set(highlightHook, forKey: Keys.highlightHook) }
    }
    /// Auto reset teleprompter scroll to top when starting a new take or deleting the last take
    @Published var autoResetOnNewTake: Bool {
        didSet { defaults.set(autoResetOnNewTake, forKey: Keys.autoResetOnNewTake) }
    }

    private enum Keys {
        static let selectedLens = "pp_selectedLens"
        static let frameRate = "pp_frameRate"
        static let antiFlicker50Hz = "pp_antiFlicker50Hz"
        static let lockISO = "pp_lockISO"
        static let lockExposureAndWBDuringRecording = "pp_lockExposureAndWBDuringRecording"
        static let externalMicNoSignalAlert = "pp_externalMicNoSignalAlert"
        static let exposureBias = "pp_exposureBias"
        static let wbMode = "pp_wbMode"
        static let wbKelvin = "pp_wbKelvin"
        static let wbTint = "pp_wbTint"
        static let mirrorRecordedVideo = "pp_mirrorRecordedVideo"
        static let scrollSpeed = "pp_scrollSpeed"
        static let fontSize = "pp_fontSize"
        static let lineSpacing = "pp_lineSpacing"
        static let overlayOpacity = "pp_overlayOpacity"
        static let prompterHeight = "pp_prompterHeight"
        static let highlightHook = "pp_highlightHook"
        static let autoResetOnNewTake = "pp_autoResetOnNewTake_v2"
    }

    init() {
        let savedLens = defaults.string(forKey: Keys.selectedLens) ?? CameraLensOption.front.rawValue
        self.selectedLens = CameraLensOption(rawValue: savedLens) ?? .front

        let savedFPS = defaults.integer(forKey: Keys.frameRate)
        self.frameRate = VideoFrameRate(rawValue: savedFPS) ?? .fps60

        self.antiFlicker50Hz = defaults.object(forKey: Keys.antiFlicker50Hz) as? Bool ?? true
        self.lockISO = defaults.object(forKey: Keys.lockISO) as? Bool ?? false
        self.lockExposureAndWBDuringRecording = defaults.object(forKey: Keys.lockExposureAndWBDuringRecording) as? Bool ?? true
        self.externalMicNoSignalAlert = defaults.object(forKey: Keys.externalMicNoSignalAlert) as? Bool ?? true
        self.exposureBias = defaults.object(forKey: Keys.exposureBias) as? Float ?? 0.0

        let savedWB = defaults.string(forKey: Keys.wbMode) ?? WhiteBalanceModeSetting.auto.rawValue
        self.wbMode = WhiteBalanceModeSetting(rawValue: savedWB) ?? .auto
        self.wbKelvin = defaults.object(forKey: Keys.wbKelvin) as? Float ?? 5200
        self.wbTint = defaults.object(forKey: Keys.wbTint) as? Float ?? 0

        self.mirrorRecordedVideo = defaults.object(forKey: Keys.mirrorRecordedVideo) as? Bool ?? false

        let savedSpeed = defaults.object(forKey: Keys.scrollSpeed) as? Double ?? 3.5
        self.scrollSpeed = min(max(savedSpeed, 1.0), 10.0)
        self.fontSize = defaults.object(forKey: Keys.fontSize) as? Double ?? 28.0
        self.lineSpacing = defaults.object(forKey: Keys.lineSpacing) as? Double ?? 10.0
        self.overlayOpacity = defaults.object(forKey: Keys.overlayOpacity) as? Double ?? 0.52
        self.prompterHeight = defaults.object(forKey: Keys.prompterHeight) as? Double ?? 240.0
        self.highlightHook = defaults.object(forKey: Keys.highlightHook) as? Bool ?? true
        self.autoResetOnNewTake = defaults.object(forKey: Keys.autoResetOnNewTake) as? Bool ?? false
    }

    func adjustSpeed(by delta: Double) {
        let next = ((scrollSpeed + delta) * 10).rounded() / 10.0
        scrollSpeed = min(max(next, 1.0), 10.0)
    }

    func adjustFontSize(by delta: Double) {
        let next = (fontSize + delta).rounded()
        fontSize = min(max(next, 18.0), 46.0)
    }
}
