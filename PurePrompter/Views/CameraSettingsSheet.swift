import SwiftUI

struct CameraSettingsSheet: View {
    @ObservedObject var settings: CameraSettings
    @ObservedObject var cameraManager: CameraManager
    @Environment(\.dismiss) private var dismiss

    private let kelvinPresets: [(label: String, value: Float)] = [
        ("4200K", 4200),
        ("5000K", 5000),
        ("5600K", 5600),
        ("6500K", 6500)
    ]

    var body: some View {
        NavigationStack {
            List {
                // MARK: - 1. Video Quality & 50Hz Anti-Flicker
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("视频帧率（始终直出 4K 标准 SDR，零美颜）")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        Picker("帧率", selection: $settings.frameRate) {
                            ForEach(VideoFrameRate.allCases) { fps in
                                Text(fps.label).tag(fps)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    .padding(.vertical, 4)

                    Toggle(isOn: $settings.antiFlicker50Hz) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("50Hz 室内灯光防闪烁")
                                .font(.body.weight(.medium))
                            Text("锁定快门 1/\(settings.frameRate.antiFlickerShutterDenominator)s，自动平滑调节 ISO")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    if settings.antiFlicker50Hz {
                        Toggle(isOn: $settings.lockISO) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("锁定当前 ISO（棚拍固定灯光）")
                                Text("当前 \(cameraManager.activeISOLabel)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("画面亮度（曝光补偿 EV）")
                            Spacer()
                            Text(String(format: "%+.1f EV", settings.exposureBias))
                                .font(.subheadline.monospacedDigit())
                                .foregroundColor(.yellow)
                        }
                        Slider(value: $settings.exposureBias, in: -2.0...2.0, step: 0.1)
                            .tint(.yellow)
                    }
                } header: {
                    Text("画质与防闪烁")
                }

                // MARK: - 2. Fixed White Balance (Kelvin)
                Section {
                    Picker("色温模式", selection: $settings.wbMode) {
                        ForEach(WhiteBalanceModeSetting.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    Button {
                        cameraManager.lockCurrentWhiteBalance(into: settings)
                    } label: {
                        HStack {
                            Image(systemName: "lock.fill")
                            Text("一键锁定当前画面色温")
                            Spacer()
                            Text(cameraManager.activeKelvinLabel)
                                .foregroundColor(.secondary)
                        }
                    }

                    if settings.wbMode != .auto {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("色温 K 值")
                                Spacer()
                                Text("\(Int(settings.wbKelvin))K")
                                    .font(.subheadline.monospacedDigit().bold())
                                    .foregroundColor(.yellow)
                            }
                            Slider(value: $settings.wbKelvin, in: 3000...7500, step: 50)
                                .tint(.orange)
                                .onChange(of: settings.wbKelvin) { _, _ in
                                    if settings.wbMode != .manualKelvin {
                                        settings.wbMode = .manualKelvin
                                    }
                                }

                            HStack(spacing: 8) {
                                ForEach(kelvinPresets, id: \.value) { preset in
                                    Button {
                                        settings.wbKelvin = preset.value
                                        settings.wbMode = .manualKelvin
                                    } label: {
                                        Text(preset.label)
                                            .font(.caption.weight(.semibold))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 6)
                                            .background(
                                                Int(settings.wbKelvin) == Int(preset.value)
                                                ? Color.orange.opacity(0.35)
                                                : Color.white.opacity(0.08)
                                            )
                                            .clipShape(RoundedRectangle(cornerRadius: 8))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            HStack {
                                Text("色调微调 (绿 ↔ 品红)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Spacer()
                                Text(String(format: "%+.0f", settings.wbTint))
                                    .font(.caption.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                            Slider(value: $settings.wbTint, in: -40...40, step: 1)
                                .tint(.pink)
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("固定色温（防止口播中途偏色）")
                }

                // MARK: - 3. Output Mirror & Filming Flow
                Section {
                    Toggle(isOn: $settings.mirrorRecordedVideo) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("保存成片保持镜像")
                            Text(settings.mirrorRecordedVideo
                                 ? "开启：成片与预览一致（包装文字为反向）"
                                 : "关闭（推荐）：成片自动翻正，手里拿哈药包装文字是正的")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    Picker("开拍倒计时", selection: $settings.countdownSeconds) {
                        Text("关闭").tag(0)
                        Text("3 秒").tag(3)
                        Text("5 秒").tag(5)
                    }
                    .pickerStyle(.segmented)

                    Toggle("新拍或删废片时提词自动回顶", isOn: $settings.autoResetOnNewTake)
                } header: {
                    Text("成片方向与拍摄流程")
                }

                // MARK: - 4. Teleprompter Appearance
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("滚动速度（0.1 精细调节）")
                            Spacer()
                            Text(String(format: "%.1f", settings.scrollSpeed))
                                .font(.subheadline.monospacedDigit().bold())
                                .foregroundColor(.yellow)
                        }
                        HStack(spacing: 10) {
                            Button("-0.1") { settings.adjustSpeed(by: -0.1) }
                                .buttonStyle(.bordered)
                            Slider(value: $settings.scrollSpeed, in: 1.0...10.0, step: 0.1)
                                .tint(.yellow)
                            Button("+0.1") { settings.adjustSpeed(by: 0.1) }
                                .buttonStyle(.bordered)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("字号")
                            Spacer()
                            Text("\(Int(settings.fontSize)) pt")
                                .foregroundColor(.secondary)
                        }
                        Slider(value: $settings.fontSize, in: 18...46, step: 1)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("行间距")
                            Spacer()
                            Text("\(Int(settings.lineSpacing)) pt")
                                .foregroundColor(.secondary)
                        }
                        Slider(value: $settings.lineSpacing, in: 4...24, step: 1)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("背景黑底透明度")
                            Spacer()
                            Text("\(Int(settings.overlayOpacity * 100))%")
                                .foregroundColor(.secondary)
                        }
                        Slider(value: $settings.overlayOpacity, in: 0.15...0.85, step: 0.05)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("提词框高度快捷档")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        HStack(spacing: 8) {
                            ForEach(PrompterHeightPreset.allCases) { preset in
                                Button(preset.label) {
                                    settings.prompterHeight = Double(preset.heightPoints)
                                }
                                .buttonStyle(.bordered)
                                .frame(maxWidth: .infinity)
                            }
                        }
                    }

                    Toggle(isOn: $settings.highlightHook) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("前 3 秒钩子高亮显示")
                            Text("自动把首段文字标成暖黄色")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                } header: {
                    Text("提词器样式")
                }
            }
            .navigationTitle("拍摄与提词设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        .onChange(of: settings.frameRate) { _, _ in cameraManager.applySettings(settings) }
        .onChange(of: settings.antiFlicker50Hz) { _, _ in cameraManager.applySettings(settings) }
        .onChange(of: settings.lockISO) { _, _ in cameraManager.applySettings(settings) }
        .onChange(of: settings.exposureBias) { _, _ in cameraManager.applySettings(settings) }
        .onChange(of: settings.wbMode) { _, _ in cameraManager.applySettings(settings) }
        .onChange(of: settings.wbKelvin) { _, _ in cameraManager.applySettings(settings) }
        .onChange(of: settings.wbTint) { _, _ in cameraManager.applySettings(settings) }
        .onChange(of: settings.mirrorRecordedVideo) { _, _ in cameraManager.applySettings(settings) }
    }
}
