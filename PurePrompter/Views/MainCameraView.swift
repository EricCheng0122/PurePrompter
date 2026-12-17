import SwiftUI
import Photos

private struct PendingFailedSave: Equatable {
    let url: URL
    let duration: TimeInterval
    let errorMessage: String
}

struct MainCameraView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var settings = CameraSettings()
    @StateObject private var scriptStore = ScriptStore()
    @StateObject private var cameraManager = CameraManager()
    @StateObject private var photoManager = PhotoLibraryManager()
    @State private var voiceFollowEngine = VoiceFollowEngine()
    @State private var levelMotionManager = CameraLevelMotionManager()

    @State private var isPrompterScrolling = false
    @State private var prompterResetToken = 0
    @State private var showScriptsSheet = false
    @State private var showSettingsPanel = false
    @State private var settingsPanelTab: ProPanelTab = .whiteBalance
    @State private var showLastClipPlayer = false
    @State private var showAudioInputPicker = false
    @State private var estimatedRemainingMinutes: Int? = nil

    @State private var toastMessage: String?
    @State private var toastIsError: Bool = false
    @State private var lastRecordTapTime: Date = .distantPast
    @State private var pendingFailedSave: PendingFailedSave?
    @State private var isRetryingSave: Bool = false
    @State private var hasTriggeredSequentialPhotosAuth: Bool = false
    @State private var showPhotosDeniedAlert: Bool = false
    @State private var showLimitedPhotosDeleteAlert: Bool = false
    @State private var showNoAudioWarningAlert: Bool = false
    @State private var showExternalMicNoSignalAlert: Bool = false
    @State private var externalMicNoSignalName: String = "外接麦克风"

    private var isPrompterVisible: Bool {
        settings.selectedLens.isFront && (!showSettingsPanel || settingsPanelTab == .prompter)
    }

    private var isRecordEngaged: Bool {
        cameraManager.isRecording || cameraManager.isStartingRecording
    }

    var body: some View {
        ZStack {
            // 1. Full-screen Native 4K Camera Preview
            CameraPreviewView(
                session: cameraManager.session,
                isSessionRunning: cameraManager.isSessionRunning,
                onPreviewLayerReady: { layer in
                    cameraManager.attachPreviewLayer(layer)
                },
                onTapToFocus: { devicePoint in
                    cameraManager.focus(at: devicePoint)
                }
            )
            .ignoresSafeArea()

            // 1.5 Isolated Pro Dual-Axis Electronic Spirit Level HUD (120fps Canvas, zero MainCameraView redraws!)
            // Shifts cleanly below teleprompter controls in front mode; returns to exact screen center in rear mode.
            CameraLevelHUDView(
                motion: levelMotionManager,
                isRecording: isRecordEngaged,
                isEnabled: settings.showSpiritLevel && cameraManager.isSessionRunning
            )
            .offset(y: isPrompterVisible ? min(175, CGFloat(settings.prompterHeight) * 0.45 + 48) : 0)
            .animation(.easeInOut(duration: 0.22), value: isPrompterVisible)
            .ignoresSafeArea()

            // 2. Main Overlay Stack
            VStack(spacing: 0) {
                topStatusBar
                    .padding(.top, 4)
                    .padding(.horizontal, 12)

                // Isolated Strong Alert Banner when External Mic (e.g. DJI Mic RX) has no audio fluctuation
                ExternalMicNoSignalBannerView(meter: cameraManager.audioMeter)

                // Middle preview area: keeps TeleprompterOverlayView mounted across lens switches & settings drawer
                // so scroll progress is preserved (hidden via opacity + allowsHitTesting and paused automatically).
                ZStack(alignment: .top) {
                    // Tapping open preview area closes the floating Pro Settings Drawer cleanly
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showSettingsPanel = false
                            }
                        }
                        .allowsHitTesting(showSettingsPanel)

                    TeleprompterOverlayView(
                        settings: settings,
                        voiceState: voiceFollowEngine.state,
                        script: scriptStore.activeScript,
                        isScrolling: $isPrompterScrolling,
                        resetToken: $prompterResetToken,
                        isRecording: cameraManager.isRecording,
                        onOpenScripts: { showScriptsSheet = true },
                        onToggleVoiceFollow: {
                            let nextEnabled = !voiceFollowEngine.state.isEnabled
                            if nextEnabled {
                                isPrompterScrolling = false
                            }
                            voiceFollowEngine.setEnabled(nextEnabled, script: scriptStore.activeScript)
                        },
                        onResetVoiceCursor: {
                            voiceFollowEngine.resetToTop()
                        },
                        onManualScrollToUTF16Offset: { offset in
                            voiceFollowEngine.syncCursorToUTF16Offset(offset)
                        }
                    )
                    .padding(.top, 6)
                    .opacity(isPrompterVisible ? 1 : 0)
                    .allowsHitTesting(isPrompterVisible)
                    .animation(.easeInOut(duration: 0.18), value: isPrompterVisible)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Interactive Camera Startup & Diagnostics Card (auto-hides as soon as 4K preview is live)
                if !cameraManager.isSessionRunning && cameraManager.permissionError == nil {
                    VStack(spacing: 10) {
                        Text(cameraManager.startupStatusText ?? "\(settings.selectedLens.statusTag)相机待启动")
                            .font(.subheadline.bold())
                            .foregroundColor(.yellow)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("相机权限：\(cameraManager.videoAuthSummary)　麦克风：\(cameraManager.audioAuthSummary)")
                            Text("当前镜头（\(settings.selectedLens.statusTag)）：\(cameraManager.detectedCameraSummary)")
                        }
                        .font(.caption.monospaced())
                        .foregroundColor(.white.opacity(0.85))

                        HStack(spacing: 10) {
                            Button {
                                cameraManager.start(with: settings, forcePrompt: true)
                            } label: {
                                Text("授权并开启相机")
                                    .font(.subheadline.bold())
                                    .foregroundColor(.black)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 44)
                                    .background(Color.yellow)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                            }

                            Button {
                                cameraManager.startSessionDirectly(with: settings)
                            } label: {
                                Text("直连相机硬件")
                                    .font(.subheadline.bold())
                                    .foregroundColor(.white)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 44)
                                    .background(Color.white.opacity(0.18))
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.35), lineWidth: 1))
                            }
                        }
                    }
                    .padding(14)
                    .background(Color.black.opacity(0.78))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.yellow.opacity(0.45), lineWidth: 1))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }

                // Floating Toast Message (Saved / Deleted / Error)
                if let toastMessage {
                    Text(toastMessage)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(toastIsError ? Color.red.opacity(0.9) : Color.black.opacity(0.78))
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.2), lineWidth: 1))
                        .padding(.bottom, 10)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                // Failed Photo Save Retry Banner (keeps temp file intact until retry succeeds)
                if !isRecordEngaged, let failed = pendingFailedSave {
                    failedSaveRetryBar(failed)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                if showSettingsPanel && !isRecordEngaged {
                    // Floating translucent Pro Control Panel with unobstructed live 4K preview above
                    CameraSettingsSheet(
                        settings: settings,
                        cameraManager: cameraManager,
                        selectedTab: $settingsPanelTab,
                        onClose: {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showSettingsPanel = false
                            }
                        }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    // Quick Review & One-Tap Delete Last Take Bar (Big thumb-friendly buttons!)
                    if !isRecordEngaged, let clip = photoManager.lastClip {
                        lastClipQuickActionBar(clip: clip)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 10)
                    }

                    // Physical Lens Switcher Capsule (Front | 0.5x · 1x · 2x · 4x)
                    if !isRecordEngaged && cameraManager.isSessionRunning {
                        lensSwitcherBar
                            .padding(.bottom, 12)
                    }

                    // Bottom Control Dock
                    bottomControlBar
                        .padding(.horizontal, 20)
                        .padding(.bottom, 22)
                }
            }

            // 3. Camera / Mic Permission Error Overlay
            if let error = cameraManager.permissionError {
                VStack(spacing: 16) {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 42))
                        .foregroundColor(.yellow)
                    Text(error)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .foregroundColor(.white)
                    Button("前往系统设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.yellow)
                    .foregroundColor(.black)
                }
                .padding(28)
                .background(Color.black.opacity(0.88))
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .padding(24)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            setupRecordingCallbacks()
            cameraManager.refreshDiagnostics()
            levelMotionManager.start(isRecording: isRecordEngaged, enabled: settings.showSpiritLevel)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                cameraManager.start(with: settings, forcePrompt: false)
            }
        }
        .onChange(of: isRecordEngaged) { _, engaged in
            levelMotionManager.updateState(isRecording: engaged, enabled: settings.showSpiritLevel)
            if engaged {
                estimatedRemainingMinutes = cameraManager.estimatedRemainingRecordingMinutes(for: settings.frameRate)
            }
        }
        .onChange(of: cameraManager.recordingSeconds) { _, secs in
            if cameraManager.isRecording && secs > 0 && secs % 15 == 0 {
                estimatedRemainingMinutes = cameraManager.estimatedRemainingRecordingMinutes(for: settings.frameRate)
            }
        }
        .onChange(of: settings.showSpiritLevel) { _, enabled in
            levelMotionManager.updateState(isRecording: isRecordEngaged, enabled: enabled)
        }
        .onChange(of: isPrompterVisible) { _, visible in
            if !visible {
                isPrompterScrolling = false
                if voiceFollowEngine.state.isEnabled {
                    voiceFollowEngine.setEnabled(false, script: scriptStore.activeScript)
                }
            }
        }
        .onChange(of: scriptStore.activeScript?.id) { _, _ in
            voiceFollowEngine.updateScript(scriptStore.activeScript)
        }
        .onChange(of: scriptStore.activeScript?.content) { _, _ in
            voiceFollowEngine.updateScript(scriptStore.activeScript)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                cameraManager.handleEnterForeground(with: settings)
                levelMotionManager.start(isRecording: isRecordEngaged, enabled: settings.showSpiritLevel)
            } else if newPhase == .background {
                isPrompterScrolling = false
                voiceFollowEngine.setEnabled(false, script: scriptStore.activeScript)
                levelMotionManager.stop()
                cameraManager.handleEnterBackground()
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            isPrompterScrolling = false
            voiceFollowEngine.setEnabled(false, script: scriptStore.activeScript)
            levelMotionManager.stop()
            cameraManager.stop()
        }
        .sheet(isPresented: $showScriptsSheet) {
            ScriptListView(store: scriptStore)
        }
        .sheet(isPresented: $showAudioInputPicker) {
            AudioInputPickerSheet(
                meter: cameraManager.audioMeter,
                onSelectInput: { uid, label in
                    cameraManager.selectAudioInput(uid: uid)
                    showToast("🎙 已切换拾音：\(label)", isError: false)
                },
                onRefresh: {
                    cameraManager.refreshAvailableAudioInputs()
                }
            )
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
        .fullScreenCover(isPresented: $showLastClipPlayer) {
            if let clip = photoManager.lastClip {
                LastClipPlayerView(
                    clip: clip,
                    fetchAsset: { await photoManager.fetchAVAssetForLastClip() },
                    onDelete: { await performDeleteLastClip() }
                )
            }
        }
        .alert("未开启相册权限", isPresented: $showPhotosDeniedAlert) {
            Button("去系统设置开启") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("稍后再说", role: .cancel) {}
        } message: {
            Text("录完视频将无法自动存入系统相册。建议前往「设置 → 原感提词 → 照片」开启完全访问，防止素材无法保存。")
        }
        .alert("相册权限受限，无法删除该视频", isPresented: $showLimitedPhotosDeleteAlert) {
            Button("去系统设置修改") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("知道了", role: .cancel) {}
        } message: {
            Text("当前相册为「有限访问」权限，App 无权读取或删除刚刚保存的视频。请前往「设置 → 原感提词 → 照片」将权限改为「完全访问」。")
        }
        .alert("当前没有声音，录出来是无声视频", isPresented: $showNoAudioWarningAlert) {
            Button("去设置开启") {
                isPrompterScrolling = false
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("仍然录制") {
                beginRecordingTake()
            }
            Button("取消", role: .cancel) {
                isPrompterScrolling = false
            }
        } message: {
            Text("未检测到可用的麦克风音频输入（可能未开启麦克风权限）。建议前往「设置 → 原感提词」开启麦克风后再拍，避免录出无声素材。")
        }
        .alert("外接麦没有声音波动！", isPresented: $showExternalMicNoSignalAlert) {
            Button("先去检查", role: .cancel) {
                isPrompterScrolling = false
            }
            Button("仍然录制") {
                cameraManager.audioMeter.isNoSignalAlertDismissed = true
                beginRecordingTake()
            }
        } message: {
            Text("检测到已连接「\(externalMicNoSignalName)」，但电平持续无波动。请检查演员是否已佩戴麦克风、发射器是否开机或误触静音，避免录出无声素材。")
        }
    }

    // MARK: - Top Pro Status (Independent Click-to-Tab Pills + Live Mic Meter)
    private var topStatusBar: some View {
        HStack(spacing: 6) {
            // Pill 1: Resolution / FPS + Shutter -> Direct jump to "光与画质" Tab
            Button {
                guard !isRecordEngaged else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    if showSettingsPanel && settingsPanelTab == .exposure {
                        showSettingsPanel = false
                    } else {
                        settingsPanelTab = .exposure
                        showSettingsPanel = true
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(settings.frameRate.label)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.white)
                    Text("·")
                        .foregroundColor(.white.opacity(0.45))
                    Text(compactShutterText)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(settings.antiFlicker50Hz ? .yellow : .white.opacity(0.85))
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    (showSettingsPanel && settingsPanelTab == .exposure && !isRecordEngaged)
                    ? Color.yellow.opacity(0.28)
                    : Color.black.opacity(0.58)
                )
                .clipShape(Capsule())
                .overlay(
                    Capsule().stroke(
                        (showSettingsPanel && settingsPanelTab == .exposure && !isRecordEngaged)
                        ? Color.yellow.opacity(0.85)
                        : Color.white.opacity(0.16),
                        lineWidth: 1
                    )
                )
            }
            .buttonStyle(.plain)

            // Pill 2: White Balance Kelvin -> Direct jump to "色温" Tab
            Button {
                guard !isRecordEngaged else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    if showSettingsPanel && settingsPanelTab == .whiteBalance {
                        showSettingsPanel = false
                    } else {
                        settingsPanelTab = .whiteBalance
                        showSettingsPanel = true
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "thermometer.sun.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(settings.wbMode == .auto ? .white.opacity(0.75) : .orange)
                    Text(cameraManager.activeKelvinLabel)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(settings.wbMode == .auto ? .white.opacity(0.9) : .orange)
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    (showSettingsPanel && settingsPanelTab == .whiteBalance && !isRecordEngaged)
                    ? Color.orange.opacity(0.28)
                    : Color.black.opacity(0.58)
                )
                .clipShape(Capsule())
                .overlay(
                    Capsule().stroke(
                        (showSettingsPanel && settingsPanelTab == .whiteBalance && !isRecordEngaged)
                        ? Color.orange.opacity(0.85)
                        : Color.white.opacity(0.16),
                        lineWidth: 1
                    )
                )
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            // Right: Isolated Live Mic Indicator + Dynamic Audio Level Bar (tap to choose USB / Bluetooth / iPhone mic!)
            AudioMeterBadgeView(meter: cameraManager.audioMeter) {
                if !isRecordEngaged {
                    cameraManager.refreshAvailableAudioInputs()
                    showAudioInputPicker = true
                }
            }
        }
    }

    private var compactShutterText: String {
        cameraManager.activeShutterLabel == "自动快门" ? "自动" : cameraManager.activeShutterLabel
    }

    // MARK: - Failed Save Retry Bar
    private func failedSaveRetryBar(_ failed: PendingFailedSave) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("相册保存失败（素材已临时保留）")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white)
                Text(failed.errorMessage)
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.85))
                    .lineLimit(2)
            }

            Spacer(minLength: 4)

            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                Text("去设置")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 36)
                    .background(Color.white.opacity(0.2))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            Button {
                guard !isRetryingSave else { return }
                isRetryingSave = true
                saveRecordedClipToPhotos(fileURL: failed.url, duration: failed.duration, wasInterrupted: false)
            } label: {
                Text(isRetryingSave ? "保存中..." : "重试保存")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(Color.yellow)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .disabled(isRetryingSave)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.red.opacity(0.88))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.25), lineWidth: 1))
    }

    // MARK: - Large Thumb-Friendly Last Clip Bar (Review + One-Tap Delete)
    private func lastClipQuickActionBar(clip: RecordedClipInfo) -> some View {
        HStack(spacing: 10) {
            // Review Last Clip Button
            Button {
                showLastClipPlayer = true
            } label: {
                HStack(spacing: 8) {
                    if let thumb = clip.thumbnail {
                        Image(uiImage: thumb)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 34, height: 34)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(
                                Image(systemName: "play.fill")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(.white)
                                    .shadow(radius: 2)
                            )
                    } else {
                        Image(systemName: "play.circle.fill")
                            .font(.title3)
                            .foregroundColor(.white)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text("已存相册 · 回看")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.white)
                        Text(formatDuration(clip.duration))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.white.opacity(0.75))
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 50)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.black.opacity(0.68))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.2), lineWidth: 1))
            }

            // Big One-Tap Delete Last Take Button
            Button {
                Task { await performDeleteLastClip() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "trash.fill")
                        .font(.system(size: 15, weight: .bold))
                    Text("删刚拍废片")
                        .font(.system(size: 14, weight: .bold))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 16)
                .frame(height: 50)
                .background(Color.red.opacity(0.88))
                .clipShape(RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    // MARK: - Sleek Native Physical Lens Switcher Bar
    private var lensSwitcherBar: some View {
        HStack(spacing: 4) {
            ForEach(cameraManager.availableLenses) { lens in
                let isSelected = (settings.selectedLens == lens)
                Button {
                    guard settings.selectedLens != lens else { return }
                    let previousLens = settings.selectedLens
                    triggerHaptic(.light)
                    withAnimation(.easeInOut(duration: 0.18)) {
                        settings.selectedLens = lens
                        if !lens.isFront {
                            isPrompterScrolling = false
                        }
                    }
                    cameraManager.switchLens(to: lens, from: previousLens, settings: settings) { rollbackLens in
                        withAnimation(.easeInOut(duration: 0.18)) {
                            settings.selectedLens = rollbackLens
                        }
                        showToast("镜头切换失败，已保持原镜头", isError: true)
                    }
                } label: {
                    HStack(spacing: 3) {
                        if lens.isFront {
                            Image(systemName: "person.crop.rectangle")
                                .font(.system(size: 11, weight: .bold))
                        }
                        Text(lens.shortLabel)
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                    }
                    .padding(.horizontal, lens.isFront ? 11 : 10)
                    .frame(height: 32)
                    .background(isSelected ? Color.yellow : Color.clear)
                    .foregroundColor(isSelected ? .black : .white.opacity(0.9))
                    .clipShape(Capsule())
                }

                // Subtle divider between Front and Rear optical lenses
                if lens.isFront && cameraManager.availableLenses.count > 1 {
                    Rectangle()
                        .fill(Color.white.opacity(0.25))
                        .frame(width: 1, height: 16)
                        .padding(.horizontal, 2)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.58))
        .clipShape(Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
    }

    // MARK: - Bottom Main Shutter Dock
    private var bottomControlBar: some View {
        VStack(spacing: 12) {
            if cameraManager.isRecording {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 9, height: 9)
                        Text(formatDuration(TimeInterval(cameraManager.recordingSeconds)))
                            .font(.system(size: 16, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                    }

                    if let remMin = estimatedRemainingMinutes {
                        Text("·")
                            .foregroundColor(.white.opacity(0.45))
                        Text(remMin >= 60 ? "余 \(remMin / 60)时\(remMin % 60)分" : "余约\(remMin)分")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundColor(remMin < 15 ? .orange : .white.opacity(0.82))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.65))
                .clipShape(Capsule())
            }

            HStack(alignment: .center) {
                // Left Button
                if !isRecordEngaged {
                    if settings.selectedLens.isFront {
                        Button {
                            showScriptsSheet = true
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: "text.book.closed.fill")
                                    .font(.system(size: 22))
                                Text("脚本")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundColor(.white)
                            .frame(width: 68, height: 58)
                            .background(Color.black.opacity(0.55))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                    } else {
                        // In Rear mode, quick 1-tap button back to Front + Teleprompter
                        Button {
                            let previousLens = settings.selectedLens
                            withAnimation(.easeInOut(duration: 0.18)) {
                                settings.selectedLens = .front
                            }
                            cameraManager.switchLens(to: .front, from: previousLens, settings: settings) { rollbackLens in
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    settings.selectedLens = rollbackLens
                                }
                                showToast("切换前置失败，已保持原镜头", isError: true)
                            }
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
                                    .font(.system(size: 20))
                                Text("回前置")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundColor(.white)
                            .frame(width: 68, height: 58)
                            .background(Color.black.opacity(0.55))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                    }
                } else if settings.selectedLens.isFront {
                    // During front recording: quick Reset-to-Top button on left
                    Button {
                        prompterResetToken += 1
                        voiceFollowEngine.resetToTop()
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "arrow.up.to.line")
                                .font(.system(size: 20, weight: .bold))
                            Text("词回顶")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(width: 68, height: 58)
                        .background(Color.black.opacity(0.55))
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                } else {
                    Color.clear.frame(width: 68, height: 58)
                }

                Spacer()

                // Center Big Record / Stop Button (immediately reflects isStartingRecording to block double-taps)
                Button {
                    handleRecordButtonTap()
                } label: {
                    ZStack {
                        Circle()
                            .stroke(Color.white, lineWidth: 4.5)
                            .frame(width: 80, height: 80)

                        if isRecordEngaged {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.red)
                                .frame(width: 34, height: 34)
                                .opacity(cameraManager.isStartingRecording ? 0.72 : 1.0)
                        } else {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 64, height: 64)
                        }
                    }
                }
                .disabled(cameraManager.isStartingRecording)

                Spacer()

                // Right Button
                if !isRecordEngaged {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showSettingsPanel = true
                        }
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 22))
                            Text("参数")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(width: 68, height: 58)
                        .background(Color.black.opacity(0.55))
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                } else if settings.selectedLens.isFront {
                    Button {
                        isPrompterScrolling.toggle()
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: isPrompterScrolling ? "pause.fill" : "play.fill")
                                .font(.system(size: 20, weight: .bold))
                            Text(isPrompterScrolling ? "停滚" : "续滚")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(isPrompterScrolling ? .black : .white)
                        .frame(width: 68, height: 58)
                        .background(isPrompterScrolling ? Color.yellow : Color.black.opacity(0.55))
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                } else {
                    Color.clear.frame(width: 68, height: 58)
                }
            }
        }
    }

    // MARK: - Actions
    private func handleRecordButtonTap() {
        // Ignore rapid taps while startRecording is still initializing
        guard !cameraManager.isStartingRecording else { return }

        // 0.35s debounce prevents accidental double-tap creating 0-second broken clips
        let now = Date()
        guard now.timeIntervalSince(lastRecordTapTime) >= 0.35 else { return }
        lastRecordTapTime = now

        if cameraManager.isRecording {
            triggerHaptic(.medium)
            isPrompterScrolling = false
            cameraManager.stopRecording()
            return
        }

        guard cameraManager.isSessionRunning else {
            showToast("相机正在启动中，请稍候...", isError: true)
            cameraManager.start(with: settings)
            return
        }

        // Enter intermediate starting state immediately so rapid taps cannot race before didStartRecordingTo
        cameraManager.isStartingRecording = true

        // Validate microphone permission, active audio connection & external mic signal before starting recording
        cameraManager.checkAudioReadyForRecording { status in
            guard !cameraManager.isRecording && cameraManager.isSessionRunning else {
                cameraManager.isStartingRecording = false
                return
            }
            switch status {
            case .ready:
                cameraManager.audioMeter.isNoSignalAlertDismissed = false
                beginRecordingTake()
            case .noAudioInput:
                cameraManager.isStartingRecording = false
                isPrompterScrolling = false
                showNoAudioWarningAlert = true
            case .externalMicNoSignal(let micName):
                cameraManager.isStartingRecording = false
                isPrompterScrolling = false
                externalMicNoSignalName = micName
                let generator = UINotificationFeedbackGenerator()
                generator.notificationOccurred(.warning)
                showExternalMicNoSignalAlert = true
            }
        }
    }

    private func beginRecordingTake() {
        guard !cameraManager.isRecording && cameraManager.isSessionRunning else {
            cameraManager.isStartingRecording = false
            return
        }
        cameraManager.isStartingRecording = true
        triggerHaptic(.medium)
        if settings.selectedLens.isFront {
            if settings.autoResetOnNewTake {
                prompterResetToken += 1
                voiceFollowEngine.resetToTop()
            }
            if !voiceFollowEngine.state.isEnabled {
                isPrompterScrolling = true
            }
        }
        cameraManager.startRecording(settings: settings)
    }

    private func triggerHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.impactOccurred()
    }

    private func setupRecordingCallbacks() {
        // Capture Bindings and weak references instead of `self` to avoid strong reference cycles with cameraManager
        let scrollingBinding = $isPrompterScrolling
        let hasTriggeredPhotosBinding = $hasTriggeredSequentialPhotosAuth
        let showPhotosDeniedBinding = $showPhotosDeniedAlert
        let retryingSaveBinding = $isRetryingSave
        let failedSaveBinding = $pendingFailedSave
        let toastMessageBinding = $toastMessage
        let toastIsErrorBinding = $toastIsError

        cameraManager.onCameraAndMicPermissionsReady = { [weak photoManager] in
            guard !hasTriggeredPhotosBinding.wrappedValue else { return }
            hasTriggeredPhotosBinding.wrappedValue = true
            Task {
                // Brief pause after camera/mic TCC completion to guarantee strictly sequential system prompts
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard let photoManager else { return }
                let status = await photoManager.requestPermissionSequentiallyIfNotDetermined()
                if status == .denied || status == .restricted {
                    await MainActor.run {
                        showPhotosDeniedBinding.wrappedValue = true
                    }
                }
            }
        }
        let engine = voiceFollowEngine
        engine.updateScript(scriptStore.activeScript)
        cameraManager.onAudioSampleBufferForSpeech = { sampleBuffer in
            engine.appendAudioSampleBuffer(sampleBuffer)
        }
        cameraManager.onAudioRouteSwitched = {
            engine.handleAudioRouteChanged()
        }
        cameraManager.onSessionInterrupted = {
            scrollingBinding.wrappedValue = false
        }
        cameraManager.onRecordingFinished = { [weak cameraManager, weak photoManager] fileURL, duration, wasInterrupted in
            guard let photoManager else { return }
            let resolutionLabel = cameraManager?.activeResolutionLabel ?? "4K SDR"
            Self.saveRecordedClipToPhotos(
                photoManager: photoManager,
                fileURL: fileURL,
                duration: duration,
                wasInterrupted: wasInterrupted,
                resolutionLabel: resolutionLabel,
                isRetryingSave: retryingSaveBinding,
                pendingFailedSave: failedSaveBinding,
                toastMessage: toastMessageBinding,
                toastIsError: toastIsErrorBinding
            )
        }
        cameraManager.onRecordingError = { [weak cameraManager] msg in
            cameraManager?.isStartingRecording = false
            scrollingBinding.wrappedValue = false
            Self.presentToast(msg, isError: true, toastMessage: toastMessageBinding, toastIsError: toastIsErrorBinding)
        }
        cameraManager.onLowDiskSpaceWarning = { msg in
            Self.presentToast(msg, isError: true, toastMessage: toastMessageBinding, toastIsError: toastIsErrorBinding)
        }
        scriptStore.onStorageError = { msg in
            Self.presentToast(msg, isError: true, toastMessage: toastMessageBinding, toastIsError: toastIsErrorBinding)
        }
        if let existingScriptErr = scriptStore.storageErrorMessage {
            Self.presentToast(existingScriptErr, isError: true, toastMessage: toastMessageBinding, toastIsError: toastIsErrorBinding)
        }
    }

    private func saveRecordedClipToPhotos(fileURL: URL, duration: TimeInterval, wasInterrupted: Bool) {
        Self.saveRecordedClipToPhotos(
            photoManager: photoManager,
            fileURL: fileURL,
            duration: duration,
            wasInterrupted: wasInterrupted,
            resolutionLabel: cameraManager.activeResolutionLabel,
            isRetryingSave: $isRetryingSave,
            pendingFailedSave: $pendingFailedSave,
            toastMessage: $toastMessage,
            toastIsError: $toastIsError
        )
    }

    private static func saveRecordedClipToPhotos(
        photoManager: PhotoLibraryManager,
        fileURL: URL,
        duration: TimeInterval,
        wasInterrupted: Bool,
        resolutionLabel: String,
        isRetryingSave: Binding<Bool>,
        pendingFailedSave: Binding<PendingFailedSave?>,
        toastMessage: Binding<String?>,
        toastIsError: Binding<Bool>
    ) {
        Task {
            do {
                _ = try await photoManager.saveVideoToPhotos(fileURL: fileURL, duration: duration)
                await MainActor.run {
                    isRetryingSave.wrappedValue = false
                    if pendingFailedSave.wrappedValue?.url == fileURL {
                        pendingFailedSave.wrappedValue = nil
                    }
                    let prefix = wasInterrupted ? "✓ 因中断已自动保存至相册" : "✓ 已自动存进系统相册"
                    Self.presentToast("\(prefix)（\(resolutionLabel)）", isError: false, toastMessage: toastMessage, toastIsError: toastIsError)
                }
            } catch {
                await MainActor.run {
                    isRetryingSave.wrappedValue = false
                    pendingFailedSave.wrappedValue = PendingFailedSave(
                        url: fileURL,
                        duration: duration,
                        errorMessage: error.localizedDescription
                    )
                    Self.presentToast(error.localizedDescription, isError: true, toastMessage: toastMessage, toastIsError: toastIsError)
                }
            }
        }
    }

    private func performDeleteLastClip() async {
        let result = await photoManager.deleteLastClip()
        await MainActor.run {
            switch result {
            case .deleted:
                showToast("🗑 已从相册删除废片", isError: false)
            case .cancelledOrFailed:
                showToast("已取消删除", isError: false)
            case .limitedAccessBlocked:
                showLimitedPhotosDeleteAlert = true
            }
        }
    }

    private func showToast(_ text: String, isError: Bool) {
        Self.presentToast(text, isError: isError, toastMessage: $toastMessage, toastIsError: $toastIsError)
    }

    private static func presentToast(
        _ text: String,
        isError: Bool,
        toastMessage: Binding<String?>,
        toastIsError: Binding<Bool>
    ) {
        withAnimation {
            toastMessage.wrappedValue = text
            toastIsError.wrappedValue = isError
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
            withAnimation {
                if toastMessage.wrappedValue == text {
                    toastMessage.wrappedValue = nil
                }
            }
        }
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}

// MARK: - Isolated Audio Meter Capsule (Only this tiny view updates with mic level!)
struct AudioMeterBadgeView: View {
    @ObservedObject var meter: AudioMeterModel
    let onTapPicker: () -> Void
    private let segmentCount = 10

    private var isExternalWarning: Bool {
        meter.isExternalMic && meter.isExternalMicNoSignal
    }

    private var accentColor: Color {
        if isExternalWarning { return .yellow }
        switch meter.micKind {
        case .usbExternal: return .green
        case .bluetooth: return .cyan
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
            if isExternalWarning && meter.isNoSignalAlertDismissed {
                withAnimation(.easeInOut(duration: 0.2)) {
                    meter.isNoSignalAlertDismissed = false
                }
            }
            onTapPicker()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: activeIconName)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(accentColor)

                Text(isExternalWarning ? "无波动" : meter.micName)
                    .font(.system(size: 11, weight: isExternalWarning ? .bold : .semibold))
                    .foregroundColor(isExternalWarning ? .white : (meter.isExternalMic ? accentColor : .white.opacity(0.9)))
                    .lineLimit(1)
                    .frame(maxWidth: 72, alignment: .leading)

                HStack(spacing: 2) {
                    ForEach(0..<segmentCount, id: \.self) { idx in
                        let active = idx < meter.activeSegments
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(segmentColor(index: idx, active: active))
                            .frame(width: 3.2, height: 12)
                    }
                }

                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.white.opacity(0.65))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(isExternalWarning ? Color.red.opacity(0.88) : Color.black.opacity(0.58))
            .clipShape(Capsule())
            .overlay(
                Capsule().stroke(
                    isExternalWarning ? Color.yellow.opacity(0.95) : (meter.isClipping ? Color.red : (meter.isExternalMic ? accentColor.opacity(0.65) : Color.white.opacity(0.18))),
                    lineWidth: isExternalWarning ? 1.5 : 1.2
                )
            )
        }
        .buttonStyle(.plain)
    }

    private func segmentColor(index: Int, active: Bool) -> Color {
        guard active else { return Color.white.opacity(0.18) }
        if index >= 8 || meter.isClipping { return .red }
        if index >= 6 { return .yellow }
        return .green
    }
}

// MARK: - Audio Input Device Picker Sheet (USB DJI Mic / Bluetooth Earbuds / iPhone Built-in)
struct AudioInputPickerSheet: View {
    @ObservedObject var meter: AudioMeterModel
    @Environment(\.dismiss) private var dismiss
    let onSelectInput: (String?, String) -> Void
    let onRefresh: () -> Void

    var body: some View {
        NavigationStack {
            List {
                // Live level preview inside picker so user can verify mic pickup immediately
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: meter.micKind == .bluetooth ? "headphones" : (meter.micKind == .usbExternal ? "mic.badge.plus" : "mic.fill"))
                            .font(.system(size: 18, weight: .bold))
                            .foregroundColor(meter.micKind == .usbExternal ? .green : (meter.micKind == .bluetooth ? .cyan : .white))

                        VStack(alignment: .leading, spacing: 2) {
                            Text("当前拾音：\(meter.micName)")
                                .font(.system(size: 14, weight: .bold))
                            Text(meter.activeSegments > 0 ? "检测到正常声音波动" : "暂无明显电平波动，可试说一句检查")
                                .font(.system(size: 11))
                                .foregroundColor(meter.activeSegments > 0 ? .green : .secondary)
                        }

                        Spacer()

                        HStack(spacing: 2.5) {
                            ForEach(0..<10, id: \.self) { idx in
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(idx < meter.activeSegments ? (idx >= 8 ? Color.red : (idx >= 6 ? Color.yellow : Color.green)) : Color.white.opacity(0.18))
                                    .frame(width: 4, height: 16)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("拾音模式") {
                    Button {
                        onSelectInput(nil, "自动优先（USB 麦 > 蓝牙耳机 > 机内麦）")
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
                                Text("插上大疆等 USB 麦自动优先，其次蓝牙耳机，最后机内麦")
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
                    Button("刷新") {
                        onRefresh()
                    }
                }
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

// MARK: - Isolated Strong Alert Banner for External Mic No-Signal (Zero MainCameraView redraws!)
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
