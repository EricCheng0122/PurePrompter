import SwiftUI

enum ProPanelTab: String, CaseIterable, Identifiable {
    case whiteBalance = "色温"
    case exposure = "画质"
    case composition = "构图"
    case prompter = "提词"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .whiteBalance: return "thermometer.sun.fill"
        case .exposure: return "camera.aperture"
        case .composition: return "grid"
        case .prompter: return "text.alignleft"
        }
    }
}

/// Compact frosted bottom cinema control drawer.
/// Pure UI view: reads and writes `CameraSettings` only.
/// All hardware synchronization is handled cleanly by `CameraHardwareSyncCoordinator`.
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
        VStack(spacing: 11) {
            // Subtle drag handle to swipe-down close
            Capsule()
                .fill(Color.white.opacity(0.32))
                .frame(width: 36, height: 4)
                .padding(.top, 2)

            // Header: Tabs + Gear + Done
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    ForEach(ProPanelTab.allCases) { tab in
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                selectedTab = tab
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: tab.icon)
                                    .font(.system(size: 10, weight: .semibold))
                                Text(tab.rawValue)
                                    .font(.system(size: 12, weight: .bold))
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 32)
                            .background(selectedTab == tab ? Color.yellow : Color.white.opacity(0.09))
                            .foregroundColor(selectedTab == tab ? .black : .white.opacity(0.88))
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer(minLength: 2)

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
                .buttonStyle(.plain)

                Button(action: onClose) {
                    Text("完成")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .background(Color.white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            Divider()
                .background(Color.white.opacity(0.14))

            // Tab Content
            Group {
                switch selectedTab {
                case .whiteBalance:
                    whiteBalanceControls
                case .exposure:
                    exposureAndQualityControls
                case .composition:
                    compositionControls
                case .prompter:
                    prompterStyleControls
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 18)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(Color.black.opacity(0.66))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(Color.white.opacity(0.16), lineWidth: 1)
                )
        )
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
        .gesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    if value.translation.height > 48 {
                        onClose()
                    }
                }
        )
        .sheet(isPresented: $showPreferencesSheet) {
            PreferencesSheet(settings: settings)
        }
    }

    // MARK: - Tab 1: White Balance / Fixed Kelvin
    private var whiteBalanceControls: some View {
        VStack(spacing: 11) {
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
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 8) {
                ForEach(kelvinPresets, id: \.value) { preset in
                    let isSelected = settings.wbMode != .auto && Int(settings.wbKelvin) == Int(preset.value)
                    Button {
                        settings.wbKelvin = preset.value
                        if settings.wbMode != .manualKelvin {
                            settings.wbMode = .manualKelvin
                        }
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
                    .buttonStyle(.plain)
                }
            }

            VStack(spacing: 5) {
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
                    Slider(
                        value: Binding(
                            get: { settings.wbKelvin },
                            set: { newVal in
                                settings.wbKelvin = newVal
                                if settings.wbMode == .auto && !cameraManager.isSyncingLockedWhiteBalanceFromHardware {
                                    settings.wbMode = .manualKelvin
                                }
                            }
                        ),
                        in: 3000...7500,
                        step: 50
                    )
                    .tint(.orange)
                    Text("冷")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.cyan)
                }
            }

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
                Slider(
                    value: Binding(
                        get: { settings.wbTint },
                        set: { newVal in
                            settings.wbTint = newVal
                            if settings.wbMode == .auto && !cameraManager.isSyncingLockedWhiteBalanceFromHardware {
                                settings.wbMode = .manualKelvin
                            }
                        }
                    ),
                    in: -40...40,
                    step: 1
                )
                .tint(.pink)
            }
        }
    }

    // MARK: - Tab 2: Exposure, 25/30/50/60fps, Bitrate & Rear Stabilization
    private var exposureAndQualityControls: some View {
        VStack(spacing: 10) {
            // Resolution & Frame Rate (includes 4K 25fps for native 1/50s 50Hz shutter)
            HStack(spacing: 5) {
                ForEach(VideoFrameRate.allCases) { fps in
                    Button {
                        settings.frameRate = fps
                    } label: {
                        Text(fps.label)
                            .font(.system(size: 11, weight: .bold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity)
                            .frame(height: 34)
                            .background(settings.frameRate == fps ? Color.yellow : Color.white.opacity(0.1))
                            .foregroundColor(settings.frameRate == fps ? .black : .white)
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                    }
                    .buttonStyle(.plain)
                }
            }

            // Bitrate Preset Row (with estimated MB/min)
            HStack(spacing: 6) {
                Text("码率")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.72))
                    .frame(width: 28, alignment: .leading)

                ForEach(VideoBitratePreset.allCases) { preset in
                    let isSelected = settings.bitratePreset == preset
                    let mbPerMin = Int(preset.estimatedMBPerMinute(for: settings.frameRate).rounded())
                    Button {
                        settings.bitratePreset = preset
                    } label: {
                        VStack(spacing: 1) {
                            Text("\(preset.label) \(preset.mbpsLabel(for: settings.frameRate))")
                                .font(.system(size: 11, weight: .bold))
                            Text("≈\(mbPerMin)MB/分")
                                .font(.system(size: 9, design: .monospaced))
                                .opacity(0.8)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(isSelected ? Color.yellow.opacity(0.28) : Color.white.opacity(0.08))
                        .foregroundColor(isSelected ? .yellow : .white.opacity(0.88))
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9)
                                .stroke(isSelected ? Color.yellow.opacity(0.8) : Color.clear, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            // 50Hz Anti-Flicker + Lock ISO
            HStack(spacing: 8) {
                Button {
                    settings.antiFlicker50Hz.toggle()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("50Hz 防闪烁")
                                .font(.system(size: 12, weight: .bold))
                            Spacer()
                            Image(systemName: settings.antiFlicker50Hz ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(settings.antiFlicker50Hz ? .yellow : .white.opacity(0.45))
                        }
                        Text(settings.antiFlicker50Hz
                             ? "锁定快门 1/\(settings.frameRate.antiFlickerShutterDenominator)s"
                             : "当前：自动快门")
                            .font(.system(size: 10))
                            .foregroundColor(.white.opacity(0.75))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(settings.antiFlicker50Hz ? Color.yellow.opacity(0.2) : Color.white.opacity(0.08))
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11)
                            .stroke(settings.antiFlicker50Hz ? Color.yellow.opacity(0.7) : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)

                Button {
                    if settings.antiFlicker50Hz {
                        settings.lockISO.toggle()
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("锁 ISO")
                                .font(.system(size: 12, weight: .bold))
                            Spacer()
                            Image(systemName: settings.lockISO ? "lock.fill" : "lock.open")
                                .foregroundColor(settings.lockISO ? .orange : .white.opacity(0.45))
                        }
                        Text(cameraManager.activeISOLabel)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.white.opacity(0.75))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(settings.lockISO ? Color.orange.opacity(0.22) : Color.white.opacity(0.08))
                    .foregroundColor(settings.antiFlicker50Hz ? .white : .white.opacity(0.4))
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11)
                            .stroke(settings.lockISO ? Color.orange.opacity(0.7) : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!settings.antiFlicker50Hz)
            }

            if cameraManager.antiFlickerOverexposureWarning && settings.antiFlicker50Hz {
                HStack(spacing: 6) {
                    Image(systemName: "sun.max.trianglebadge.exclamationmark.fill")
                        .font(.system(size: 12))
                        .foregroundColor(.orange)
                    Text("光线较强，1/\(settings.frameRate.antiFlickerShutterDenominator)s 下 ISO 已触底，可能偏亮")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.orange)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            // Rear Stabilization Selector (quick access for rear B-roll shooting)
            HStack(spacing: 6) {
                Text("后置防抖")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.72))
                    .frame(width: 50, alignment: .leading)

                ForEach(RearStabilizationMode.allCases) { mode in
                    let isSelected = settings.rearStabilization == mode
                    Button {
                        settings.rearStabilization = mode
                    } label: {
                        Text(mode.label)
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 30)
                            .background(isSelected ? Color.yellow : Color.white.opacity(0.1))
                            .foregroundColor(isSelected ? .black : .white)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }

            // Exposure Bias (EV) Slider
            let isEVSliderDisabled = settings.antiFlicker50Hz && settings.lockISO
            VStack(spacing: 4) {
                HStack {
                    Text(isEVSliderDisabled ? "画面亮度（已锁 ISO，暂不可调）" : "画面亮度（曝光补偿 EV）")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white.opacity(0.8))
                    Spacer()
                    Text(String(format: "%+.1f EV", settings.exposureBias))
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundColor(.yellow)
                    if abs(settings.exposureBias) > 0.01 {
                        Button("归零") {
                            settings.exposureBias = 0.0
                        }
                        .font(.system(size: 11, weight: .bold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.16))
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

    // MARK: - Tab 3: Composition Guides, Spirit Level & Orientation Lock
    private var compositionControls: some View {
        VStack(spacing: 11) {
            // Platform Safety Area Selector (Preview Only)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("平台安全区参考框（仅预览，不录进成片）")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white.opacity(0.8))
                    Spacer()
                }

                HStack(spacing: 8) {
                    ForEach(SafetyGuideMode.allCases) { mode in
                        let isSelected = settings.safetyGuideMode == mode
                        Button {
                            settings.safetyGuideMode = mode
                        } label: {
                            Text(mode.label)
                                .font(.system(size: 12, weight: .bold))
                                .frame(maxWidth: .infinity)
                                .frame(height: 34)
                                .background(isSelected ? Color.yellow : Color.white.opacity(0.1))
                                .foregroundColor(isSelected ? .black : .white)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Toggle(isOn: $settings.showGrid) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("三分构图网格")
                        .font(.system(size: 13, weight: .medium))
                    Text("经典九宫格辅助人像与产品构图")
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.6))
                }
            }
            .tint(.yellow)

            Toggle(isOn: $settings.showSpiritLevel) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("双轴电子水平仪")
                        .font(.system(size: 13, weight: .medium))
                    Text("待机微震调平，录影自动静默淡化")
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.6))
                }
            }
            .tint(.yellow)

            Toggle(isOn: $settings.lockPortraitOrientation) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("锁定竖屏采集方向")
                        .font(.system(size: 13, weight: .medium))
                    Text("开启（推荐）：防三脚架微倾把竖屏拍成横屏")
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.6))
                }
            }
            .tint(.yellow)
        }
    }

    // MARK: - Tab 4: Teleprompter Layout & Eye-Line Column Width
    private var prompterStyleControls: some View {
        VStack(spacing: 10) {
            // Eye-Line Narrow Column Width (55% ... 100%)
            VStack(spacing: 4) {
                HStack {
                    Text("视线列宽（居中贴近镜头）")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.82))
                    Spacer()
                    Text("\(Int((settings.prompterWidthRatio * 100).rounded()))%")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundColor(.yellow)
                }
                Slider(value: $settings.prompterWidthRatio, in: 0.55...1.0, step: 0.05)
                    .tint(.yellow)
            }

            VStack(spacing: 4) {
                HStack {
                    Text("提词框黑底透明度")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.8))
                    Spacer()
                    Text("\(Int((settings.overlayOpacity * 100).rounded()))%")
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
                    .buttonStyle(.plain)
                }
            }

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

// MARK: - Dedicated Preferences Sheet (Low-Frequency Shooting, Audio & Assist Toggles)
struct PreferencesSheet: View {
    @ObservedObject var settings: CameraSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("构图与方向") {
                    Toggle(isOn: $settings.lockPortraitOrientation) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("锁定竖屏采集方向")
                                .font(.system(size: 15, weight: .medium))
                            Text("开启（推荐）：锁定设备竖屏基准角，防机位微倾拍出横屏成片")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .tint(.yellow)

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

                    Toggle(isOn: $settings.showGrid) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("三分构图网格")
                                .font(.system(size: 15, weight: .medium))
                            Text("纯预览参考线，不会录进成片")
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

                    Picker("后置视频防抖", selection: $settings.rearStabilization) {
                        ForEach(RearStabilizationMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }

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
                    Toggle(isOn: $settings.allowBluetoothHFPAuto) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("允许蓝牙耳机自动切麦")
                                .font(.system(size: 15, weight: .medium))
                            Text("关闭（推荐）：防止蓝牙耳机静默接管导致 16kHz 电话音质；仍可在顶部收音面板手动切换蓝牙麦")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .tint(.yellow)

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
