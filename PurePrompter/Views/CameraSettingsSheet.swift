import SwiftUI

enum ProPanelTab: String, CaseIterable, Identifiable {
    case whiteBalance = "色温"
    case exposure = "光与画质"
    case prompter = "提词"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .whiteBalance: return "thermometer.sun.fill"
        case .exposure: return "camera.aperture"
        case .prompter: return "text.alignleft"
        }
    }
}

/// Compact frosted bottom cinema control drawer so the upper 65%+ camera preview remains completely visible live.
struct CameraSettingsSheet: View {
    @ObservedObject var settings: CameraSettings
    @ObservedObject var cameraManager: CameraManager
    @Binding var selectedTab: ProPanelTab
    let onClose: () -> Void
    @State private var showPreferencesSheet = false

    private let kelvinPresets: [(label: String, sub: String, value: Float)] = [
        ("4200K", "暖白", 4200),
        ("5000K", "日光", 5000),
        ("5600K", "标准", 5600),
        ("6500K", "冷白", 6500)
    ]

    var body: some View {
        VStack(spacing: 12) {
            // Header: Tabs + Close Button
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    ForEach(ProPanelTab.allCases) { tab in
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                selectedTab = tab
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: tab.icon)
                                    .font(.system(size: 11, weight: .semibold))
                                Text(tab.rawValue)
                                    .font(.system(size: 12, weight: .bold))
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 32)
                            .background(selectedTab == tab ? Color.yellow : Color.white.opacity(0.09))
                            .foregroundColor(selectedTab == tab ? .black : .white.opacity(0.85))
                            .clipShape(Capsule())
                        }
                    }
                }

                Spacer(minLength: 4)

                Button {
                    showPreferencesSheet = true
                } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white.opacity(0.9))
                        .frame(width: 32, height: 32)
                        .background(Color.white.opacity(0.14))
                        .clipShape(Circle())
                }

                Button(action: onClose) {
                    Text("完成")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(Color.white)
                        .clipShape(Capsule())
                }
            }

            Divider()
                .background(Color.white.opacity(0.15))

            // Tab Content (Compact, live preview visible above!)
            Group {
                switch selectedTab {
                case .whiteBalance:
                    whiteBalanceControls
                case .exposure:
                    exposureAndQualityControls
                case .prompter:
                    prompterAndOutputControls
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 22)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(Color.black.opacity(0.62))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(Color.white.opacity(0.16), lineWidth: 1)
                )
        )
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
        // Live zero-stutter hardware callbacks
        .onChange(of: settings.wbMode) { _, _ in
            guard !cameraManager.isSyncingLockedWhiteBalanceFromHardware else { return }
            cameraManager.applyWhiteBalanceLive(settings)
        }
        .onChange(of: settings.wbKelvin) { _, _ in
            guard !cameraManager.isSyncingLockedWhiteBalanceFromHardware else { return }
            cameraManager.applyWhiteBalanceLive(settings)
        }
        .onChange(of: settings.wbTint) { _, _ in
            guard !cameraManager.isSyncingLockedWhiteBalanceFromHardware else { return }
            cameraManager.applyWhiteBalanceLive(settings)
        }
        .onChange(of: settings.antiFlicker50Hz) { _, _ in cameraManager.applyExposureLive(settings) }
        .onChange(of: settings.lockISO) { _, _ in cameraManager.applyExposureLive(settings) }
        .onChange(of: settings.exposureBias) { _, _ in cameraManager.applyExposureBiasLive(settings) }
        .onChange(of: settings.frameRate) { _, _ in cameraManager.applySettings(settings) }
        .onChange(of: settings.mirrorRecordedVideo) { _, _ in cameraManager.applyMirrorSettingOnly(settings) }
        .onChange(of: settings.frontVideoStabilization) { _, _ in cameraManager.applyMirrorSettingOnly(settings) }
        .onChange(of: settings.externalMicNoSignalAlert) { _, _ in cameraManager.updateExternalMicAlertSetting(settings) }
        .sheet(isPresented: $showPreferencesSheet) {
            PreferencesSheet(settings: settings)
        }
    }

    // MARK: - Tab 1: Live White Balance / Fixed Kelvin
    private var whiteBalanceControls: some View {
        VStack(spacing: 12) {
            // Mode row + One-tap Lock Current
            HStack(spacing: 8) {
                ForEach(WhiteBalanceModeSetting.allCases) { mode in
                    Button {
                        if mode == .lockedCurrent {
                            cameraManager.lockCurrentWhiteBalance(into: settings)
                        } else {
                            settings.wbMode = mode
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if mode == .lockedCurrent {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 11))
                            }
                            Text(mode.label)
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background(settings.wbMode == mode ? Color.orange : Color.white.opacity(0.1))
                        .foregroundColor(settings.wbMode == mode ? .black : .white)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
            }

            // 4 Quick Kelvin Presets
            HStack(spacing: 8) {
                ForEach(kelvinPresets, id: \.value) { preset in
                    let isSelected = settings.wbMode != .auto && Int(settings.wbKelvin) == Int(preset.value)
                    Button {
                        settings.wbKelvin = preset.value
                        settings.wbMode = .manualKelvin
                    } label: {
                        VStack(spacing: 1) {
                            Text(preset.label)
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                            Text(preset.sub)
                                .font(.system(size: 10))
                                .opacity(0.8)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(isSelected ? Color.orange.opacity(0.35) : Color.white.opacity(0.08))
                        .foregroundColor(isSelected ? .yellow : .white.opacity(0.9))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(isSelected ? Color.orange : Color.clear, lineWidth: 1.2)
                        )
                    }
                }
            }

            // Live Kelvin Slider with subtle warm-cool indicator
            VStack(spacing: 6) {
                HStack {
                    Text("色温 K 值（实时预览）")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white.opacity(0.8))
                    Spacer()
                    Text(settings.wbMode == .auto ? "自动" : "\(Int(settings.wbKelvin))K")
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundColor(.orange)
                }

                HStack(spacing: 8) {
                    Text("暖")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.orange)
                    Slider(value: $settings.wbKelvin, in: 3000...7500, step: 50)
                        .tint(.orange)
                        .onChange(of: settings.wbKelvin) { _, _ in
                            guard !cameraManager.isSyncingLockedWhiteBalanceFromHardware else { return }
                            if settings.wbMode == .auto {
                                settings.wbMode = .manualKelvin
                            }
                        }
                    Text("冷")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.cyan)
                }
            }

            // Live Tint Slider
            VStack(spacing: 4) {
                HStack {
                    Text("色调微调（绿 ↔ 品红）")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.75))
                    Spacer()
                    Text(String(format: "%+.0f", settings.wbTint))
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.85))
                }
                Slider(value: $settings.wbTint, in: -40...40, step: 1)
                    .tint(.pink)
                    .onChange(of: settings.wbTint) { _, _ in
                        guard !cameraManager.isSyncingLockedWhiteBalanceFromHardware else { return }
                        if settings.wbMode == .auto {
                            settings.wbMode = .manualKelvin
                        }
                    }
            }
        }
    }

    // MARK: - Tab 2: Live Exposure, 50Hz Anti-Flicker & 4K FPS
    private var exposureAndQualityControls: some View {
        VStack(spacing: 12) {
            // Resolution & Frame Rate Selector (High-bitrate IPPP HEVC SDR)
            HStack(spacing: 6) {
                ForEach(VideoFrameRate.allCases) { fps in
                    Button {
                        settings.frameRate = fps
                    } label: {
                        Text(fps.label)
                            .font(.system(size: 12, weight: .bold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 36)
                            .background(settings.frameRate == fps ? Color.yellow : Color.white.opacity(0.1))
                            .foregroundColor(settings.frameRate == fps ? .black : .white)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
            }

            // 50Hz Anti-Flicker + Lock ISO side-by-side cards
            HStack(spacing: 10) {
                Button {
                    settings.antiFlicker50Hz.toggle()
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("50Hz 防闪烁")
                                .font(.system(size: 13, weight: .bold))
                            Spacer()
                            Image(systemName: settings.antiFlicker50Hz ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(settings.antiFlicker50Hz ? .yellow : .white.opacity(0.45))
                        }
                        Text(settings.antiFlicker50Hz
                             ? "锁定快门 1/\(settings.frameRate.antiFlickerShutterDenominator)s"
                             : "当前：自动快门")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.75))
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(settings.antiFlicker50Hz ? Color.yellow.opacity(0.2) : Color.white.opacity(0.08))
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(settings.antiFlicker50Hz ? Color.yellow.opacity(0.7) : Color.clear, lineWidth: 1)
                    )
                }

                Button {
                    if settings.antiFlicker50Hz {
                        settings.lockISO.toggle()
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("锁 ISO")
                                .font(.system(size: 13, weight: .bold))
                            Spacer()
                            Image(systemName: settings.lockISO ? "lock.fill" : "lock.open")
                                .foregroundColor(settings.lockISO ? .orange : .white.opacity(0.45))
                        }
                        Text(cameraManager.activeISOLabel)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.white.opacity(0.75))
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(settings.lockISO ? Color.orange.opacity(0.22) : Color.white.opacity(0.08))
                    .foregroundColor(settings.antiFlicker50Hz ? .white : .white.opacity(0.4))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(settings.lockISO ? Color.orange.opacity(0.7) : Color.clear, lineWidth: 1)
                    )
                }
                .disabled(!settings.antiFlicker50Hz)
            }

            // Live Exposure Brightness Slider (EV) — disabled when 50Hz + Lock ISO are both active
            let isEVSliderDisabled = settings.antiFlicker50Hz && settings.lockISO
            VStack(spacing: 6) {
                HStack {
                    Text(isEVSliderDisabled ? "画面亮度（已锁 ISO，暂不可调）" : "画面亮度（曝光补偿 EV）")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white.opacity(0.8))
                    Spacer()
                    Text(String(format: "%+.1f EV", settings.exposureBias))
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundColor(.yellow)
                    if abs(settings.exposureBias) > 0.01 {
                        Button("归零") {
                            settings.exposureBias = 0.0
                        }
                        .font(.system(size: 11, weight: .bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.15))
                        .foregroundColor(.white)
                        .clipShape(Capsule())
                        .disabled(isEVSliderDisabled)
                    }
                }
                Slider(value: $settings.exposureBias, in: -2.0...2.0, step: 0.1)
                    .tint(.yellow)
                    .disabled(isEVSliderDisabled)
            }
            .opacity(isEVSliderDisabled ? 0.45 : 1.0)
        }
    }

    // MARK: - Tab 3: Live Teleprompter Style & Recorded Output Mirror
    private var prompterAndOutputControls: some View {
        VStack(spacing: 11) {
            // Background Opacity & Line Spacing (live over teleprompter!)
            VStack(spacing: 4) {
                HStack {
                    Text("提词框黑底透明度")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.8))
                    Spacer()
                    Text("\(Int(settings.overlayOpacity * 100))%")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(.yellow)
                }
                Slider(value: $settings.overlayOpacity, in: 0.15...0.85, step: 0.05)
                    .tint(.yellow)
            }

            VStack(spacing: 4) {
                HStack {
                    Text("行间距")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.8))
                    Spacer()
                    Text("\(Int(settings.lineSpacing)) pt")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                }
                Slider(value: $settings.lineSpacing, in: 4...24, step: 1)
                    .tint(.white)
            }

            // Height presets
            HStack(spacing: 8) {
                Text("框高")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.75))
                ForEach(PrompterHeightPreset.allCases) { preset in
                    let isSelected = abs(settings.prompterHeight - Double(preset.heightPoints)) < 1.0
                    Button {
                        settings.prompterHeight = Double(preset.heightPoints)
                    } label: {
                        Text(preset.label)
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 30)
                            .background(isSelected ? Color.yellow : Color.white.opacity(0.12))
                            .foregroundColor(isSelected ? .black : .white)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            }

            // Live Hook Highlight switch (directly visible on teleprompter)
            Toggle(isOn: $settings.highlightHook) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("首段钩子暖黄高亮")
                        .font(.system(size: 13, weight: .medium))
                    Text("高亮前 3 秒开场金句，方便提词抓重点")
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.6))
                }
            }
            .tint(.yellow)
        }
    }
}

// MARK: - Dedicated Preferences Sheet (Low-Frequency Shooting & Assist Toggles)
struct PreferencesSheet: View {
    @ObservedObject var settings: CameraSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("辅助构图") {
                    Toggle(isOn: $settings.showSpiritLevel) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("电子水平仪")
                                .font(.system(size: 15, weight: .medium))
                            Text("拍摄前双轴调平与轻震提醒，录制中自动静默并淡化为低存在感参考线")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .tint(.yellow)
                }

                Section("拍摄与画质偏好") {
                    Toggle(isOn: $settings.lockExposureAndWBDuringRecording) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("录制时自动锁曝光与色温")
                                .font(.system(size: 15, weight: .medium))
                            Text("防曝光呼吸、防举产品时画面忽明忽暗或偏色（推荐开启）")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .tint(.yellow)

                    Toggle(isOn: $settings.frontVideoStabilization) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("前置视频防抖")
                                .font(.system(size: 15, weight: .medium))
                            Text(settings.frontVideoStabilization ? "已开启标准防抖（画面约裁切 10%）" : "已关闭（推荐）：无裁切还原原相机最宽视角")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .tint(.yellow)

                    Toggle(isOn: $settings.mirrorRecordedVideo) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("保存成片保持镜像")
                                .font(.system(size: 15, weight: .medium))
                            Text(settings.mirrorRecordedVideo ? "开启：与自拍预览一致，瓶身文字反向" : "关闭（推荐）：成片自动翻正，包装文字为正")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .tint(.yellow)
                }

                Section("音频与提词偏好") {
                    Toggle(isOn: $settings.externalMicNoSignalAlert) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("外接麦无波动强提醒")
                                .font(.system(size: 15, weight: .medium))
                            Text("仅连大疆接收器但无电平波动时强提醒（防演员没带麦或麦没开）")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .tint(.yellow)

                    Toggle(isOn: $settings.autoResetOnNewTake) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("新片自动词回顶")
                                .font(.system(size: 15, weight: .medium))
                            Text("关闭（推荐）：保持当前滚动位置，适配分段拍短句跳切")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .tint(.yellow)
                }
            }
            .navigationTitle("偏好设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                    .bold()
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
