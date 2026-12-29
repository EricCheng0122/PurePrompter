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
        shortLabel(telephotoZoomDisplay: "4x")
    }

    /// Dynamic label that replaces the default "4x" with the actual physical telephoto factor (e.g. "3x", "4x", "5x").
    func shortLabel(telephotoZoomDisplay: String) -> String {
        switch self {
        case .front: return "前置"
        case .rearUltraWide: return "0.5x"
        case .rearWide: return "1x"
        case .rearWide2x: return "2x"
        case .rearTelephoto: return telephotoZoomDisplay.isEmpty ? "4x" : telephotoZoomDisplay
        }
    }

    var statusTag: String {
        statusTag(telephotoZoomDisplay: "4x")
    }

    func statusTag(telephotoZoomDisplay: String) -> String {
        switch self {
        case .front: return "前置"
        case .rearUltraWide: return "后置0.5x"
        case .rearWide: return "后置1x"
        case .rearWide2x: return "后置2x"
        case .rearTelephoto:
            let zoom = telephotoZoomDisplay.isEmpty ? "4x" : telephotoZoomDisplay
            return "后置\(zoom)"
        }
    }

    var targetZoomFactor: CGFloat {
        switch self {
        case .rearWide2x: return 2.0
        default: return 1.0
        }
    }

    /// Constituent device zoom -> user-facing optical equivalent multiplier (e.g. UltraWide 1.0 -> 0.5x, Tele 1.0 -> 4.0x).
    func opticalDisplayMultiplier(telephotoBaseFactor: CGFloat = 4.0) -> CGFloat {
        switch self {
        case .front: return 1.0
        case .rearUltraWide: return 0.5
        case .rearWide, .rearWide2x: return 1.0
        case .rearTelephoto: return max(2.0, telephotoBaseFactor)
        }
    }

    /// Formats the live optical-equivalent zoom label for an active rear lens circle (UI-05).
    func activeZoomBadgeLabel(
        deviceZoomFactor: CGFloat,
        telephotoZoomDisplay: String,
        telephotoBaseFactor: CGFloat
    ) -> String {
        guard !isFront else { return "前置" }
        if abs(deviceZoomFactor - targetZoomFactor) < 0.06 {
            return shortLabel(telephotoZoomDisplay: telephotoZoomDisplay)
        }
        let displayZoom = max(0.5, deviceZoomFactor * opticalDisplayMultiplier(telephotoBaseFactor: telephotoBaseFactor))
        return Self.formatZoomLabel(displayZoom)
    }

    static func formatZoomLabel(_ factor: CGFloat) -> String {
        let rounded = (factor * 10).rounded() / 10
        if abs(rounded.rounded() - rounded) < 0.05 {
            return "\(Int(rounded.rounded()))x"
        }
        return String(format: "%.1fx", rounded)
    }
}

enum VideoFrameRate: Int, CaseIterable, Codable, Identifiable {
    case fps60 = 60
    case fps50 = 50
    case fps30 = 30
    case fps25 = 25
    case fhd1080p60 = 108060

    var id: Int { rawValue }

    var actualFPS: Int {
        switch self {
        case .fps60, .fhd1080p60: return 60
        case .fps50: return 50
        case .fps30: return 30
        case .fps25: return 25
        }
    }

    var displayName: String {
        "\(actualFPS)"
    }

    var is4K: Bool {
        self != .fhd1080p60
    }

    var targetWidth: Int32 {
        is4K ? 3840 : 1920
    }

    var targetHeight: Int32 {
        is4K ? 2160 : 1080
    }

    var label: String {
        switch self {
        case .fps60: return "4K 60"
        case .fps50: return "4K 50"
        case .fps30: return "4K 30"
        case .fps25: return "4K 25"
        case .fhd1080p60: return "1080P 60"
        }
    }

    var shortLabel: String {
        is4K ? "4K \(actualFPS)P" : "1080P \(actualFPS)P"
    }

    /// Optimal shutter denominator for 50Hz anti-flicker under Chinese AC lighting.
    /// 60/50fps -> 1/100s; 30/25fps -> 1/50s (25fps + 1/50s is native 180-degree shutter).
    var antiFlickerShutterDenominator: Int32 {
        switch self {
        case .fps60, .fps50, .fhd1080p60: return 100
        case .fps30, .fps25: return 50
        }
    }

    /// Convenience alias for `antiFlickerShutterDenominator`.
    var antiFlickerShutterDenom: Int32 {
        antiFlickerShutterDenominator
    }
}

enum VideoBitratePreset: String, CaseIterable, Codable, Identifiable {
    case standard = "standard"
    case high = "high"
    case cinema = "cinema"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .standard: return "标准"
        case .high: return "高清"
        case .cinema: return "电影"
        }
    }

    /// Target HEVC video bit rate in bits per second for the given frame rate & resolution.
    func targetBitRateBps(for frameRate: VideoFrameRate) -> Int {
        if !frameRate.is4K {
            // 1080P 60fps
            switch self {
            case .standard: return 20_000_000
            case .high: return 28_000_000
            case .cinema: return 35_000_000
            }
        }
        // 4K base at 60fps, scaled proportionally for 50/30/25fps
        let base4K60: Double
        switch self {
        case .standard: base4K60 = 45_000_000
        case .high: base4K60 = 65_000_000
        case .cinema: base4K60 = 88_000_000
        }
        let scaled = base4K60 * (Double(frameRate.actualFPS) / 60.0)
        return Int(scaled.rounded())
    }

    /// Short Mbps label for UI pills, e.g. "65M" or "28M".
    func mbpsLabel(for frameRate: VideoFrameRate) -> String {
        let mbps = Int((Double(targetBitRateBps(for: frameRate)) / 1_000_000.0).rounded())
        return "\(mbps)M"
    }

    /// Estimated storage consumption in bytes per minute (video + 192kbps audio overhead).
    func estimatedBytesPerMinute(for frameRate: VideoFrameRate) -> Double {
        let totalBps = Double(targetBitRateBps(for: frameRate)) + 192_000.0
        return totalBps * 60.0 / 8.0
    }

    /// Estimated storage consumption in MB per minute.
    func estimatedMBPerMinute(for frameRate: VideoFrameRate) -> Double {
        estimatedBytesPerMinute(for: frameRate) / (1024.0 * 1024.0)
    }
}

enum RearStabilizationMode: String, CaseIterable, Codable, Identifiable {
    case off = "off"
    case standard = "standard"
    case cinematicExtended = "cinematicExtended"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "关闭"
        case .standard: return "标准"
        case .cinematicExtended: return "增强"
        }
    }
}

enum SafetyGuideMode: String, CaseIterable, Codable, Identifiable {
    case none = "none"
    case douyin = "douyin"
    case xiaohongshu = "xiaohongshu"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: return "关闭"
        case .douyin: return "抖音"
        case .xiaohongshu: return "小红书"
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

/// Thread-safe value snapshot of CameraSettings for background capture queues (sessionQueue / writerQueue).
struct CameraSettingsSnapshot: Equatable {
    let selectedLens: CameraLensOption
    let frameRate: VideoFrameRate
    let bitratePreset: VideoBitratePreset
    let rearStabilization: RearStabilizationMode
    let antiFlicker50Hz: Bool
    let lockISO: Bool
    let lockExposureAndWBDuringRecording: Bool
    let externalMicNoSignalAlert: Bool
    let frontVideoStabilization: Bool
    let lockPortraitOrientation: Bool
    let allowBluetoothHFPAuto: Bool
    let exposureBias: Float
    let wbMode: WhiteBalanceModeSetting
    let wbKelvin: Float
    let wbTint: Float
    let mirrorRecordedVideo: Bool

    func withExposureBias(_ bias: Float) -> CameraSettingsSnapshot {
        CameraSettingsSnapshot(
            selectedLens: selectedLens,
            frameRate: frameRate,
            bitratePreset: bitratePreset,
            rearStabilization: rearStabilization,
            antiFlicker50Hz: antiFlicker50Hz,
            lockISO: lockISO,
            lockExposureAndWBDuringRecording: lockExposureAndWBDuringRecording,
            externalMicNoSignalAlert: externalMicNoSignalAlert,
            frontVideoStabilization: frontVideoStabilization,
            lockPortraitOrientation: lockPortraitOrientation,
            allowBluetoothHFPAuto: allowBluetoothHFPAuto,
            exposureBias: bias,
            wbMode: wbMode,
            wbKelvin: wbKelvin,
            wbTint: wbTint,
            mirrorRecordedVideo: mirrorRecordedVideo
        )
    }
}

final class CameraSettings: ObservableObject {
    private let defaults: UserDefaults

    // MARK: - Camera & Image Quality
    @Published var selectedLens: CameraLensOption {
        didSet { defaults.set(selectedLens.rawValue, forKey: Keys.selectedLens) }
    }
    @Published var frameRate: VideoFrameRate {
        didSet { defaults.set(frameRate.rawValue, forKey: Keys.frameRate) }
    }
    /// Target HEVC bitrate preset (standard 45M / high 65M / cinema 88M for 4K60)
    @Published var bitratePreset: VideoBitratePreset {
        didSet { defaults.set(bitratePreset.rawValue, forKey: Keys.bitratePreset) }
    }
    /// Rear camera EIS stabilization mode (off / standard / cinematicExtended)
    @Published var rearStabilization: RearStabilizationMode {
        didSet { defaults.set(rearStabilization.rawValue, forKey: Keys.rearStabilization) }
    }
    /// 50Hz anti-flicker (locks shutter to 1/100s at 60/50fps or 1/50s at 30/25fps with smooth Auto-ISO)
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
    /// Strong visual alert when an external mic receiver (e.g. DJI Mic RX) is connected but audio level has no fluctuation
    @Published var externalMicNoSignalAlert: Bool {
        didSet { defaults.set(externalMicNoSignalAlert, forKey: Keys.externalMicNoSignalAlert) }
    }
    /// Front camera EIS stabilization: false = off (widest native FOV matching iOS Camera, zero 10% crop); true = standard EIS
    @Published var frontVideoStabilization: Bool {
        didSet { defaults.set(frontVideoStabilization, forKey: Keys.frontVideoStabilization) }
    }
    /// Dual-axis electronic spirit level HUD (pre-record rigid haptic + silent ghost mode while recording)
    @Published var showSpiritLevel: Bool {
        didSet { defaults.set(showSpiritLevel, forKey: Keys.showSpiritLevel) }
    }
    /// Rule-of-thirds composition grid overlay (preview only, never baked into recorded video)
    @Published var showGrid: Bool {
        didSet { defaults.set(showGrid, forKey: Keys.showGrid) }
    }
    /// Social platform safe-area overlay guide (Douyin / Xiaohongshu; preview only)
    @Published var safetyGuideMode: SafetyGuideMode {
        didSet { defaults.set(safetyGuideMode.rawValue, forKey: Keys.safetyGuideMode) }
    }
    /// Lock recorded video orientation to portrait (prevents accidental sideways clips when tripod tilts slightly)
    @Published var lockPortraitOrientation: Bool {
        didSet { defaults.set(lockPortraitOrientation, forKey: Keys.lockPortraitOrientation) }
    }
    /// Whether Auto mic priority may automatically pick Bluetooth HFP (16kHz); default false to prevent silent quality drop
    @Published var allowBluetoothHFPAuto: Bool {
        didSet { defaults.set(allowBluetoothHFPAuto, forKey: Keys.allowBluetoothHFPAuto) }
    }
    /// Exposure compensation in EV (-2.0 ... +2.0)
    @Published var exposureBias: Float {
        didSet {
            let clamped = min(max(exposureBias, -2.0), 2.0)
            if clamped != exposureBias {
                exposureBias = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.exposureBias)
        }
    }
    /// White balance mode
    @Published var wbMode: WhiteBalanceModeSetting {
        didSet { defaults.set(wbMode.rawValue, forKey: Keys.wbMode) }
    }
    /// Manual color temperature in Kelvin (3000K ... 7500K)
    @Published var wbKelvin: Float {
        didSet {
            let clamped = min(max(wbKelvin, 3000.0), 7500.0)
            if clamped != wbKelvin {
                wbKelvin = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.wbKelvin)
        }
    }
    /// Manual tint (-50 ... +50)
    @Published var wbTint: Float {
        didSet {
            let clamped = min(max(wbTint, -50.0), 50.0)
            if clamped != wbTint {
                wbTint = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.wbTint)
        }
    }
    /// false = auto un-mirror final recording (text on product bottles reads forward); true = keep mirrored
    @Published var mirrorRecordedVideo: Bool {
        didSet { defaults.set(mirrorRecordedVideo, forKey: Keys.mirrorRecordedVideo) }
    }

    // MARK: - Teleprompter Preferences
    /// Fine-grained scroll speed: 1.0 ... 10.0 in 0.1 increments
    @Published var scrollSpeed: Double {
        didSet {
            let clamped = min(max(scrollSpeed, 1.0), 10.0)
            if clamped != scrollSpeed {
                scrollSpeed = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.scrollSpeed)
        }
    }
    @Published var fontSize: Double {
        didSet {
            let clamped = min(max(fontSize, 18.0), 46.0)
            if clamped != fontSize {
                fontSize = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.fontSize)
        }
    }
    @Published var lineSpacing: Double {
        didSet { defaults.set(lineSpacing, forKey: Keys.lineSpacing) }
    }
    @Published var overlayOpacity: Double {
        didSet {
            let clamped = min(max(overlayOpacity, 0.0), 1.0)
            if clamped != overlayOpacity {
                overlayOpacity = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.overlayOpacity)
        }
    }
    @Published var prompterHeight: Double {
        didSet { defaults.set(prompterHeight, forKey: Keys.prompterHeight) }
    }
    /// Highlight the first spoken hook sentence/paragraph in warm yellow
    @Published var highlightHook: Bool {
        didSet { defaults.set(highlightHook, forKey: Keys.highlightHook) }
    }
    /// Auto reset teleprompter scroll to top when starting a new take (default false for jump-cut workflow)
    @Published var autoResetOnNewTake: Bool {
        didSet { defaults.set(autoResetOnNewTake, forKey: Keys.autoResetOnNewTake) }
    }
    /// Keep teleprompter completely stationary during recording (ideal for short scripts that fit on screen)
    @Published var staticPrompterOnRecord: Bool {
        didSet { defaults.set(staticPrompterOnRecord, forKey: Keys.staticPrompterOnRecord) }
    }
    /// Vertical offset (points from default v1.5.2 top position) so user can drag prompter out of actor framing zone
    @Published var prompterOffsetY: Double {
        didSet {
            let clamped = max(0.0, prompterOffsetY)
            if clamped != prompterOffsetY {
                prompterOffsetY = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.prompterOffsetY)
        }
    }

    private enum Keys {
        static let selectedLens = "pp_selectedLens"
        static let frameRate = "pp_frameRate"
        static let bitratePreset = "pp_bitratePreset"
        static let rearStabilization = "pp_rearStabilization"
        static let antiFlicker50Hz = "pp_antiFlicker50Hz"
        static let lockISO = "pp_lockISO"
        static let lockExposureAndWBDuringRecording = "pp_lockExposureAndWBDuringRecording"
        static let externalMicNoSignalAlert = "pp_externalMicNoSignalAlert"
        static let frontVideoStabilization = "pp_frontVideoStabilization"
        static let showSpiritLevel = "pp_showSpiritLevel"
        static let showGrid = "pp_showGrid"
        static let safetyGuideMode = "pp_safetyGuideMode"
        static let lockPortraitOrientation = "pp_lockPortraitOrientation"
        static let allowBluetoothHFPAuto = "pp_allowBluetoothHFPAuto"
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
        static let staticPrompterOnRecord = "pp_staticPrompterOnRecord"
        static let prompterOffsetY = "pp_prompterOffsetY"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let savedLens = defaults.string(forKey: Keys.selectedLens) ?? CameraLensOption.front.rawValue
        self.selectedLens = CameraLensOption(rawValue: savedLens) ?? .front

        let savedFPS = defaults.integer(forKey: Keys.frameRate)
        self.frameRate = VideoFrameRate(rawValue: savedFPS) ?? .fps60

        let savedBitrate = defaults.string(forKey: Keys.bitratePreset) ?? VideoBitratePreset.high.rawValue
        self.bitratePreset = VideoBitratePreset(rawValue: savedBitrate) ?? .high

        let savedRearStab = defaults.string(forKey: Keys.rearStabilization) ?? RearStabilizationMode.standard.rawValue
        self.rearStabilization = RearStabilizationMode(rawValue: savedRearStab) ?? .standard

        self.antiFlicker50Hz = defaults.object(forKey: Keys.antiFlicker50Hz) as? Bool ?? true
        self.lockISO = defaults.object(forKey: Keys.lockISO) as? Bool ?? false
        self.lockExposureAndWBDuringRecording = defaults.object(forKey: Keys.lockExposureAndWBDuringRecording) as? Bool ?? true
        self.externalMicNoSignalAlert = defaults.object(forKey: Keys.externalMicNoSignalAlert) as? Bool ?? true
        self.frontVideoStabilization = defaults.object(forKey: Keys.frontVideoStabilization) as? Bool ?? false
        self.showSpiritLevel = defaults.object(forKey: Keys.showSpiritLevel) as? Bool ?? true
        self.showGrid = defaults.object(forKey: Keys.showGrid) as? Bool ?? false

        let savedGuide = defaults.string(forKey: Keys.safetyGuideMode) ?? SafetyGuideMode.none.rawValue
        self.safetyGuideMode = SafetyGuideMode(rawValue: savedGuide) ?? .none

        self.lockPortraitOrientation = defaults.object(forKey: Keys.lockPortraitOrientation) as? Bool ?? true
        self.allowBluetoothHFPAuto = defaults.object(forKey: Keys.allowBluetoothHFPAuto) as? Bool ?? false

        let savedEV = defaults.object(forKey: Keys.exposureBias) as? Float ?? 0.0
        self.exposureBias = min(max(savedEV, -2.0), 2.0)

        let savedWB = defaults.string(forKey: Keys.wbMode) ?? WhiteBalanceModeSetting.auto.rawValue
        self.wbMode = WhiteBalanceModeSetting(rawValue: savedWB) ?? .auto

        let savedKelvin = defaults.object(forKey: Keys.wbKelvin) as? Float ?? 5200
        self.wbKelvin = min(max(savedKelvin, 3000.0), 7500.0)

        let savedTint = defaults.object(forKey: Keys.wbTint) as? Float ?? 0
        self.wbTint = min(max(savedTint, -50.0), 50.0)

        self.mirrorRecordedVideo = defaults.object(forKey: Keys.mirrorRecordedVideo) as? Bool ?? false

        let savedSpeed = defaults.object(forKey: Keys.scrollSpeed) as? Double ?? 3.5
        self.scrollSpeed = min(max(savedSpeed, 1.0), 10.0)

        let savedFontSize = defaults.object(forKey: Keys.fontSize) as? Double ?? 28.0
        self.fontSize = min(max(savedFontSize, 18.0), 46.0)

        self.lineSpacing = defaults.object(forKey: Keys.lineSpacing) as? Double ?? 10.0

        let savedOpacity = defaults.object(forKey: Keys.overlayOpacity) as? Double ?? 0.52
        self.overlayOpacity = min(max(savedOpacity, 0.0), 1.0)

        self.prompterHeight = defaults.object(forKey: Keys.prompterHeight) as? Double ?? 240.0

        self.highlightHook = defaults.object(forKey: Keys.highlightHook) as? Bool ?? true
        self.autoResetOnNewTake = defaults.object(forKey: Keys.autoResetOnNewTake) as? Bool ?? false
        self.staticPrompterOnRecord = defaults.object(forKey: Keys.staticPrompterOnRecord) as? Bool ?? false
        self.prompterOffsetY = max(0.0, defaults.object(forKey: Keys.prompterOffsetY) as? Double ?? 0.0)
    }

    func snapshot() -> CameraSettingsSnapshot {
        CameraSettingsSnapshot(
            selectedLens: selectedLens,
            frameRate: frameRate,
            bitratePreset: bitratePreset,
            rearStabilization: rearStabilization,
            antiFlicker50Hz: antiFlicker50Hz,
            lockISO: lockISO,
            lockExposureAndWBDuringRecording: lockExposureAndWBDuringRecording,
            externalMicNoSignalAlert: externalMicNoSignalAlert,
            frontVideoStabilization: frontVideoStabilization,
            lockPortraitOrientation: lockPortraitOrientation,
            allowBluetoothHFPAuto: allowBluetoothHFPAuto,
            exposureBias: exposureBias,
            wbMode: wbMode,
            wbKelvin: wbKelvin,
            wbTint: wbTint,
            mirrorRecordedVideo: mirrorRecordedVideo
        )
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
