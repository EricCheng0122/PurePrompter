import SwiftUI

// MARK: - Top Bar (Strict Fixed 32pt Height — Keeps Teleprompter Directly Under Front Camera)
struct CameraTopBarView: View {
    let isRecordEngaged: Bool
    let frameRateLabel: String
    let bitrateLabel: String
    let antiFlicker50Hz: Bool
    let activeShutterLabel: String
    let wbMode: WhiteBalanceModeSetting
    let activeKelvinLabel: String
    let showSettingsPanel: Bool
    let settingsPanelTab: ProPanelTab
    let recordingTimer: RecordingTimerModel
    let telemetry: CameraTelemetryModel
    let audioMeter: AudioMeterModel
    let onTapExposure: () -> Void
    let onTapWhiteBalance: () -> Void
    let onTapAudioPicker: () -> Void

    var body: some View {
        if isRecordEngaged {
            // Recording Pure State: 1-meter readable large REC timer + enlarged L/R live mic meter
            HStack(spacing: 10) {
                RecordingTimerPillView(
                    timer: recordingTimer,
                    telemetry: telemetry
                )
                Spacer(minLength: 6)
                AudioMeterBadgeView(
                    meter: audioMeter,
                    isRecording: true,
                    onTapPicker: {}
                )
            }
        } else {
            // Standby Single Compact Row: Camera Quality + WB + Live L/R Audio Meter
            HStack(spacing: 6) {
                Button(action: onTapExposure) {
                    StandbyQualityPillContent(
                        frameRateLabel: frameRateLabel,
                        bitrateLabel: bitrateLabel,
                        antiFlicker50Hz: antiFlicker50Hz,
                        activeShutterLabel: activeShutterLabel,
                        telemetry: telemetry,
                        isHighlighted: showSettingsPanel && settingsPanelTab == .exposure
                    )
                }
                .buttonStyle(.plain)

                Button(action: onTapWhiteBalance) {
                    HStack(spacing: 3) {
                        Image(systemName: "thermometer.sun.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(wbMode == .auto ? .white.opacity(0.82) : AppleNativeTheme.cameraYellow)
                        Text(activeKelvinLabel)
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(wbMode == .auto ? .white.opacity(0.94) : AppleNativeTheme.cameraYellow)
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .liquidGlassCapsule(
                        isHighlighted: showSettingsPanel && settingsPanelTab == .whiteBalance,
                        highlightColor: AppleNativeTheme.cameraYellow
                    )
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                AudioMeterBadgeView(
                    meter: audioMeter,
                    isRecording: false,
                    onTapPicker: onTapAudioPicker
                )
            }
        }
    }
}

private struct StandbyQualityPillContent: View {
    let frameRateLabel: String
    let bitrateLabel: String
    let antiFlicker50Hz: Bool
    let activeShutterLabel: String
    @ObservedObject var telemetry: CameraTelemetryModel
    let isHighlighted: Bool

    private var compactShutterText: String {
        telemetry.isAutoShutter ? "自动" : activeShutterLabel
    }

    var body: some View {
        HStack(spacing: 4.5) {
            Text(frameRateLabel)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundColor(.white)
            Text("·")
                .foregroundColor(.white.opacity(0.38))
            Text(bitrateLabel)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(.white.opacity(0.86))
            Text("·")
                .foregroundColor(.white.opacity(0.38))
            Text(compactShutterText)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundColor(antiFlicker50Hz ? AppleNativeTheme.cameraYellow : .white.opacity(0.88))
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .liquidGlassCapsule(
            isHighlighted: isHighlighted,
            highlightColor: AppleNativeTheme.cameraYellow
        )
    }
}

// MARK: - Isolated Recording Timer Pill (Only THIS view & Tally Border subscribe to 1Hz RecordingTimerModel!)
struct RecordingTimerPillView: View {
    @ObservedObject var timer: RecordingTimerModel
    @ObservedObject var telemetry: CameraTelemetryModel

    private var dotBright: Bool {
        timer.recordingSeconds % 2 == 0
    }

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(Color.red)
                .frame(width: 10, height: 10)
                .opacity(dotBright ? 1.0 : 0.35)
                .animation(.easeInOut(duration: 0.22), value: dotBright)

            Text(timer.formattedDuration)
                .font(.system(size: 15, weight: .heavy, design: .monospaced))
                .foregroundColor(.white)

            if telemetry.isThermalWarning {
                Image(systemName: "thermometer.high")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.orange)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(
            Capsule(style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(Capsule(style: .continuous).fill(Color.red.opacity(0.32)))
        )
        .clipShape(Capsule(style: .continuous))
        .overlay(Capsule(style: .continuous).strokeBorder(Color.red.opacity(0.82), lineWidth: 1.1))
    }
}

// MARK: - Isolated 2.5pt 1Hz Stepped Red Tally Border (Avoids Continuous 120Hz ProMotion Compositing)
struct RecordingTallyBorderView: View {
    let isRecording: Bool
    let timer: RecordingTimerModel

    var body: some View {
        if isRecording {
            RecordingTallyBorderActiveView(timer: timer)
        }
    }
}

private struct RecordingTallyBorderActiveView: View {
    @ObservedObject var timer: RecordingTimerModel

    private var isBright: Bool {
        timer.recordingSeconds % 2 == 0
    }

    var body: some View {
        RoundedRectangle(cornerRadius: 0)
            .strokeBorder(Color.red.opacity(isBright ? 0.92 : 0.48), lineWidth: 2.5)
            .animation(.easeInOut(duration: 0.25), value: isBright)
            .allowsHitTesting(false)
    }
}
