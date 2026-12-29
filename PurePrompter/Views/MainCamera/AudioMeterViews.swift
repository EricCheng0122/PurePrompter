import SwiftUI

// MARK: - Single-Canvas Segmented Audio Meter (Zero Per-Segment SwiftUI View Diff)
struct SegmentedAudioMeterView: View {
    let levels: AudioMeterLevels
    let isRecording: Bool
    var compact: Bool = false

    private enum Constants {
        static let peakVisibleThreshold: Float = 0.06
        static let redThresholdRatio: Double = 0.85
        static let yellowThresholdRatio: Double = 0.65
    }

    private var stereoSegmentCount: Int {
        compact ? 8 : (isRecording ? 10 : 6)
    }

    private var monoSegmentCount: Int {
        compact ? 8 : (isRecording ? 12 : 8)
    }

    private var segWidth: CGFloat {
        compact ? 3.8 : (isRecording ? 4.4 : 3.2)
    }

    private var segSpacing: CGFloat {
        compact ? 1.8 : (isRecording ? 2.0 : 1.5)
    }

    private var stereoSegHeight: CGFloat {
        compact ? 7.0 : (isRecording ? 6.5 : 5.0)
    }

    private var stereoRowSpacing: CGFloat {
        compact ? 3.0 : (isRecording ? 3.0 : 2.0)
    }

    private var monoSegHeight: CGFloat {
        compact ? 16.0 : (isRecording ? 16.0 : 12.0)
    }

    private var labelWidth: CGFloat {
        compact ? 10.0 : 8.0
    }

    private var canvasWidth: CGFloat {
        if levels.isStereo {
            let count = CGFloat(stereoSegmentCount)
            return labelWidth + 2 + count * segWidth + max(0, count - 1) * segSpacing
        } else {
            let count = CGFloat(monoSegmentCount)
            let monoSpacing = compact ? 2.5 : (isRecording ? 2.2 : 1.8)
            return count * segWidth + max(0, count - 1) * monoSpacing
        }
    }

    private var canvasHeight: CGFloat {
        if levels.isStereo {
            return stereoSegHeight * 2 + stereoRowSpacing
        }
        return monoSegHeight
    }

    private var anyClipping: Bool {
        levels.isClipping || levels.leftClipping || levels.rightClipping
    }

    var body: some View {
        Canvas { context, size in
            if levels.isStereo {
                drawStereoRow(
                    context: &context,
                    label: "L",
                    yOffset: 0,
                    level: levels.leftLevel,
                    peak: levels.leftPeak,
                    clipping: levels.leftClipping
                )
                drawStereoRow(
                    context: &context,
                    label: "R",
                    yOffset: stereoSegHeight + stereoRowSpacing,
                    level: levels.rightLevel,
                    peak: levels.rightPeak,
                    clipping: levels.rightClipping
                )
            } else {
                drawMonoRow(context: &context, height: size.height)
            }
        }
        .frame(width: canvasWidth, height: canvasHeight)
        .accessibilityHidden(true)
    }

    private func drawStereoRow(
        context: inout GraphicsContext,
        label: String,
        yOffset: CGFloat,
        level: Float,
        peak: Float,
        clipping: Bool
    ) {
        let labelFontSize: CGFloat = compact ? 9 : (isRecording ? 8 : 7)
        let labelText = Text(label)
            .font(.system(size: labelFontSize, weight: .heavy, design: .monospaced))
            .foregroundColor(clipping ? .red : .white.opacity(0.75))
        context.draw(
            labelText,
            at: CGPoint(x: labelWidth * 0.45, y: yOffset + stereoSegHeight * 0.5),
            anchor: .center
        )

        let segCount = stereoSegmentCount
        let filled = Int((min(max(level, 0), 1) * Float(segCount)).rounded())
        let peakIdx = min(segCount - 1, max(0, Int((min(max(peak, 0), 1) * Float(segCount)).rounded()) - 1))
        let showPeak = !compact && peak > Constants.peakVisibleThreshold
        let startX = labelWidth + 2

        for idx in 0..<segCount {
            let isActive = idx < filled || (showPeak && idx == peakIdx)
            let x = startX + CGFloat(idx) * (segWidth + segSpacing)
            let rect = CGRect(x: x, y: yOffset, width: segWidth, height: stereoSegHeight)
            let path = RoundedRectangle(cornerRadius: 1.2).path(in: rect)
            context.fill(path, with: .color(segmentColor(index: idx, total: segCount, active: isActive, clipping: clipping)))
        }
    }

    private func drawMonoRow(context: inout GraphicsContext, height: CGFloat) {
        let segCount = monoSegmentCount
        let activeCount: Int
        if levels.level > 0.001 {
            activeCount = Int((min(max(levels.level, 0), 1) * Float(segCount)).rounded())
        } else {
            activeCount = min(segCount, Int(round(Double(levels.activeSegments) * Double(segCount) / 10.0)))
        }
        let peakVal = max(levels.leftPeak, levels.rightPeak)
        let peakIdx = min(segCount - 1, max(0, Int((min(max(peakVal, 0), 1) * Float(segCount)).rounded()) - 1))
        let showPeak = !compact && peakVal > Constants.peakVisibleThreshold
        let monoSpacing: CGFloat = compact ? 2.5 : (isRecording ? 2.2 : 1.8)

        for idx in 0..<segCount {
            let isActive = idx < activeCount || (showPeak && idx == peakIdx)
            let x = CGFloat(idx) * (segWidth + monoSpacing)
            let rect = CGRect(x: x, y: 0, width: segWidth, height: height)
            let path = RoundedRectangle(cornerRadius: 1.5).path(in: rect)
            context.fill(path, with: .color(segmentColor(index: idx, total: segCount, active: isActive, clipping: anyClipping)))
        }
    }

    private func segmentColor(index: Int, total: Int, active: Bool, clipping: Bool) -> Color {
        guard active else { return Color.white.opacity(0.18) }
        let ratio = Double(index + 1) / Double(max(1, total))
        if ratio >= Constants.redThresholdRatio || clipping {
            return Color(red: 1.0, green: 59.0 / 255.0, blue: 48.0 / 255.0)
        }
        if ratio >= Constants.yellowThresholdRatio {
            return AppleNativeTheme.cameraYellow
        }
        return Color(red: 48.0 / 255.0, green: 209.0 / 255.0, blue: 88.0 / 255.0)
    }
}

/// Isolated high-frequency leaf bridge (CODE-05): ONLY this Canvas wrapper subscribes to 8-12Hz `AudioLevelStreamModel`!
struct LiveSegmentedAudioMeterView: View {
    @ObservedObject var levelStream: AudioLevelStreamModel
    let isRecording: Bool
    var compact: Bool = false

    var body: some View {
        SegmentedAudioMeterView(
            levels: levelStream.levels,
            isRecording: isRecording,
            compact: compact
        )
    }
}

// MARK: - Isolated Upgraded L/R Stereo Audio Meter Capsule (28pt Liquid Glass in Standby, 1-Meter Readable in Recording!)
struct AudioMeterBadgeView: View {
    @ObservedObject var meter: AudioMeterModel
    let isRecording: Bool
    let onTapPicker: () -> Void

    private static let opticalGreen = Color(red: 48.0 / 255.0, green: 209.0 / 255.0, blue: 88.0 / 255.0)
    private static let voiceIceCyan = Color(red: 100.0 / 255.0, green: 210.0 / 255.0, blue: 1.0)
    private static let recAlertRed = Color(red: 1.0, green: 59.0 / 255.0, blue: 48.0 / 255.0)

    private var isExternalWarning: Bool {
        meter.isExternalMic && meter.isExternalMicNoSignal
    }

    private var accentColor: Color {
        if isExternalWarning { return AppleNativeTheme.cameraYellow }
        switch meter.micKind {
        case .usbExternal: return Self.opticalGreen
        case .bluetooth: return Self.voiceIceCyan
        case .builtIn: return .white
        }
    }

    private var activeIconName: String {
        if isExternalWarning { return "mic.slash.fill" }
        switch meter.micKind {
        case .usbExternal: return "mic.badge.plus"
        case .bluetooth: return "headphones"
        case .builtIn: return "mic.fill"
        }
    }

    var body: some View {
        Button {
            guard !isRecording else { return }
            if isExternalWarning && meter.isNoSignalAlertDismissed {
                withAnimation(.easeInOut(duration: 0.2)) {
                    meter.isNoSignalAlertDismissed = false
                }
            }
            onTapPicker()
        } label: {
            HStack(spacing: isRecording ? 6 : 4) {
                Image(systemName: activeIconName)
                    .font(.system(size: isRecording ? 13 : 10.5, weight: .bold))
                    .foregroundColor(accentColor)

                Text(isExternalWarning ? "无波动" : meter.micName)
                    .font(.system(size: isRecording ? 11.5 : 10.5, weight: isExternalWarning ? .heavy : .semibold, design: .rounded))
                    .foregroundColor(isExternalWarning ? .white : (meter.isExternalMic ? accentColor : .white.opacity(0.92)))
                    .lineLimit(1)
                    .frame(maxWidth: isRecording ? 76 : 46, alignment: .leading)

                LiveSegmentedAudioMeterView(
                    levelStream: meter.levelStream,
                    isRecording: isRecording
                )

                // Hide misleading dropdown arrow during recording (pure non-interactive state)
                if !isRecording {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(.white.opacity(0.6))
                }
            }
            .padding(.horizontal, isRecording ? 10 : 8)
            .frame(height: isRecording ? 30 : 28)
            .liquidGlassCapsule(
                tint: isExternalWarning
                    ? Self.recAlertRed.opacity(0.84)
                    : Color.black.opacity(isRecording ? 0.44 : 0.28),
                isHighlighted: isExternalWarning || meter.isClippingActive,
                highlightColor: isExternalWarning ? AppleNativeTheme.cameraYellow : Self.recAlertRed
            )
        }
        .buttonStyle(.plain)
        .allowsHitTesting(!isRecording)
    }
}

// MARK: - Audio Input Device Picker Sheet
struct AudioInputPickerSheet: View {
    @ObservedObject var meter: AudioMeterModel
    let allowBluetoothAuto: Bool
    @Environment(\.dismiss) private var dismiss
    let onSelectInput: (String?, String) -> Void
    let onRefresh: () -> Void

    var body: some View {
        NavigationStack {
            List {
                // Live L/R level preview inside picker
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: meter.micKind == .bluetooth ? "headphones" : (meter.micKind == .usbExternal ? "mic.badge.plus" : "mic.fill"))
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(meter.micKind == .usbExternal ? .green : (meter.micKind == .bluetooth ? .cyan : .white))

                        VStack(alignment: .leading, spacing: 2) {
                            Text("当前拾音：\(meter.micName)")
                                .font(.system(size: 14, weight: .bold))
                            let hasSignal = meter.meterState.activeSegments > 0 || meter.meterState.level > 0.02
                            Text(hasSignal
                                 ? (meter.meterState.isStereo ? "双声道 L/R 正常波动" : "检测到正常声音波动")
                                 : "暂无明显电平波动，可试说一句检查")
                                .font(.system(size: 11))
                                .foregroundColor(hasSignal ? .green : .secondary)
                        }

                        Spacer()

                        LiveSegmentedAudioMeterView(
                            levelStream: meter.levelStream,
                            isRecording: false,
                            compact: true
                        )
                    }
                    .padding(.vertical, 4)
                }

                Section("拾音模式") {
                    Button {
                        let summary = allowBluetoothAuto
                            ? "自动优先（USB 麦 > 蓝牙 > 机内麦）"
                            : "自动优先（USB 麦 > 机内麦）"
                        onSelectInput(nil, summary)
                        dismiss()
                    } label: {
                        HStack {
                            Image(systemName: "wand.and.stars")
                                .foregroundColor(.yellow)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("自动优先切换")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundColor(.primary)
                                Text(allowBluetoothAuto
                                     ? "插上大疆等 USB 麦优先，其次蓝牙耳机，最后机内麦"
                                     : "默认防蓝牙抢麦：优先 USB 外接麦，其次机内麦（仍可在下方手动点选蓝牙）")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if meter.preferredInputUID == nil {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.yellow)
                            }
                        }
                    }
                }

                Section("当前可用拾音设备（点击手动指定）") {
                    if meter.availableInputs.isEmpty {
                        Text("未检测到可用麦克风，请点击右上角「刷新」")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(meter.availableInputs) { option in
                            let isActiveNow = (meter.activeInputUID == option.uid)
                            let isManuallyLocked = (meter.preferredInputUID == option.uid)
                            Button {
                                onSelectInput(option.uid, option.name)
                                dismiss()
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: option.systemIcon)
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundColor(option.kind == .usbExternal ? .green : (option.kind == .bluetooth ? .cyan : .white))
                                        .frame(width: 24)

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(option.name)
                                                .font(.system(size: 15, weight: .semibold))
                                                .foregroundColor(.primary)
                                            if isActiveNow {
                                                Text("使用中")
                                                    .font(.system(size: 10, weight: .bold))
                                                    .foregroundColor(.black)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color.green)
                                                    .clipShape(Capsule())
                                            }
                                        }
                                        Text(option.kindLabel)
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                    }

                                    Spacer()

                                    if isManuallyLocked || (meter.preferredInputUID == nil && isActiveNow) {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundColor(option.kind == .bluetooth ? .cyan : .green)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("选择拾音设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("刷新") { onRefresh() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .bold()
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Isolated Strong Alert Banner for External Mic No-Signal
struct ExternalMicNoSignalBannerView: View {
    @ObservedObject var meter: AudioMeterModel
    @State private var isPulsing = false

    private var shouldShow: Bool {
        meter.isExternalMic && meter.isExternalMicNoSignal && !meter.isNoSignalAlertDismissed
    }

    var body: some View {
        if shouldShow {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(.yellow)
                    .scaleEffect(isPulsing ? 1.12 : 0.96)

                VStack(alignment: .leading, spacing: 2) {
                    Text("外接麦无声音波动！")
                        .font(.system(size: 14, weight: .heavy))
                        .foregroundColor(.white)
                    Text("已连「\(meter.micName)」，请检查演员是否带麦、发射器是否开机或静音")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.92))
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        meter.isNoSignalAlertDismissed = true
                    }
                } label: {
                    Text("忽略")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(Color.black.opacity(0.32))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.red.opacity(isPulsing ? 0.94 : 0.80))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.yellow.opacity(isPulsing ? 0.95 : 0.45), lineWidth: 1.8)
            )
            .shadow(color: Color.red.opacity(0.45), radius: 8, y: 3)
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .transition(.move(edge: .top).combined(with: .opacity))
            .onAppear {
                isPulsing = false
                withAnimation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true)) {
                    isPulsing = true
                }
            }
            .onDisappear {
                isPulsing = false
            }
        }
    }
}

#Preview("Segmented Audio Meter") {
    VStack(spacing: 16) {
        SegmentedAudioMeterView(
            levels: AudioMeterLevels(
                leftLevel: 0.72,
                rightLevel: 0.55,
                leftPeak: 0.85,
                rightPeak: 0.68,
                isStereo: true,
                leftClipping: false,
                rightClipping: false,
                activeSegments: 7,
                isClipping: false
            ),
            isRecording: true
        )
        SegmentedAudioMeterView(
            levels: AudioMeterLevels(
                leftLevel: 0.48,
                rightLevel: 0.48,
                leftPeak: 0.62,
                rightPeak: 0.62,
                isStereo: false,
                leftClipping: false,
                rightClipping: false,
                activeSegments: 5,
                isClipping: false
            ),
            isRecording: false
        )
    }
    .padding()
    .background(Color.black)
}
