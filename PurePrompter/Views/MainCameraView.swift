import SwiftUI
import Photos

private struct PendingFailedSave: Equatable {
    let url: URL
    let duration: TimeInterval
    let errorMessage: String
}

/// PurePrompter v2.0 Main Camera Workspace.
/// Strictly isolates all high-frequency states (`recordingStatus`, `audioMeter`, `levelMotionManager.hudState`,
/// `voiceFollowEngine.state`) into dedicated leaf subviews so `MainCameraView.body` performs ZERO 1Hz redraws during recording (Iron Rule #7).
struct MainCameraView: View {
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var settings = CameraSettings()
    @StateObject private var scriptStore = ScriptStore()
    @StateObject private var cameraManager = CameraManager()
    @StateObject private var photoManager = PhotoLibraryManager()
    @StateObject private var voiceFollowEngine = VoiceFollowEngine()
    @StateObject private var levelMotionManager = CameraLevelMotionManager()
    @StateObject private var prompterRuntime = PrompterRuntimeState()
    @StateObject private var hardwareSync = CameraHardwareSyncCoordinator()

    @State private var prompterTotalHeight: CGFloat = 260
    @State private var isPrompterHiddenForFraming: Bool = false
    @State private var showScriptsSheet = false
    @State private var showSettingsPanel = false
    @State private var settingsPanelTab: ProPanelTab = .whiteBalance
    @State private var showLastClipPlayer = false
    @State private var showAudioInputPicker = false

    @State private var toastMessage: String?
    @State private var toastIsError: Bool = false
    @State private var toastGeneration: Int = 0
    @State private var lastRecordTapTime: Date = .distantPast
    @State private var pendingFailedSave: PendingFailedSave?
    @State private var isRetryingSave: Bool = false
    @State private var isRecoveringClipID: UUID? = nil
    @State private var hasTriggeredSequentialPhotosAuth: Bool = false
    @State private var showPhotosDeniedAlert: Bool = false
    @State private var showLimitedPhotosDeleteAlert: Bool = false
    @State private var showNoAudioWarningAlert: Bool = false
    @State private var showExternalMicNoSignalAlert: Bool = false
    @State private var externalMicNoSignalName: String = "外接麦克风"

    /// Strictly honors user habit: teleprompter is front-camera only (never shown on rear lenses),
    /// and can be 1-tap hidden while inspecting actor framing.
    private var isPrompterVisible: Bool {
        settings.selectedLens.isFront
            && !isPrompterHiddenForFraming
            && (!showSettingsPanel || settingsPanelTab == .prompter)
    }

    /// Shows a tiny corner restore pill when the user hid the prompter to check framing.
    private var showRestorePrompterPill: Bool {
        settings.selectedLens.isFront
            && isPrompterHiddenForFraming
            && (!showSettingsPanel || settingsPanelTab == .prompter)
    }

    private var isRecordEngaged: Bool {
        cameraManager.isRecording || cameraManager.isStartingRecording
    }

    private var currentScriptOrderBadge: String? {
        guard !scriptStore.scripts.isEmpty,
              let idx = scriptStore.currentIndex(of: scriptStore.activeScript?.id) else {
            return nil
        }
        return String(format: "#%02d/%d", idx + 1, scriptStore.scripts.count)
    }

    var body: some View {
        GeometryReader { screenProxy in
            let screenH = screenProxy.size.height
            let safeTop = screenProxy.safeAreaInsets.top
            let safeBottom = screenProxy.safeAreaInsets.bottom

            ZStack {
                // 1. Full-screen Native 4K Camera Preview with Tap-Focus, Long-Press AE/AF Lock, EV Pan & Pinch Zoom
                IsolatedPreviewSurfaceView(
                    cameraManager: cameraManager,
                    status: cameraManager.recordingStatus,
                    settings: settings,
                    isRecording: isRecordEngaged
                )
                .ignoresSafeArea()

                // 1.25 Pure Preview-Only Composition Aids (Rule-of-Thirds Grid & Douyin/Xiaohongshu Safe Area)
                CompositionOverlayView(
                    showGrid: settings.showGrid,
                    safetyGuideMode: settings.safetyGuideMode
                )
                .ignoresSafeArea()

                // 1.5 Isolated Pro Dual-Axis Electronic Spirit Level HUD (dynamically avoids real teleprompter height & bottom dock)
                CameraLevelHUDView(
                    motion: levelMotionManager,
                    isRecording: isRecordEngaged,
                    isEnabled: settings.showSpiritLevel && cameraManager.isSessionRunning && !showSettingsPanel
                )
                .offset(y: computedLevelHUDOffsetY(screenHeight: screenH, safeTop: safeTop, safeBottom: safeBottom))
                .animation(.easeInOut(duration: 0.2), value: isPrompterVisible)
                .ignoresSafeArea()

                // 1.75 1-Meter Readable 2pt Breathing Red Tally Border during Recording
                RecordingTallyBorderView(isRecording: isRecordEngaged)
                    .ignoresSafeArea()

                // 2. Main Interactive Overlay Stack
                VStack(spacing: 0) {
                    // Top Status Bar (Strict fixed 32pt height matching v1.5.2 — ZERO vertical jump when pressing Record!)
                    topBarContainer
                        .frame(height: 32)
                        .padding(.top, 4)
                        .padding(.horizontal, 12)

                    // Isolated Strong Alert Banner when External Mic (e.g. DJI Mic RX) has no audio fluctuation
                    ExternalMicNoSignalBannerView(meter: cameraManager.audioMeter)

                    // Startup Crash/Interruption Recovery Banner (standby only)
                    if !isRecordEngaged, let firstRecovery = cameraManager.pendingRecoveryClips.first {
                        pendingRecoveryBanner(
                            clip: firstRecovery,
                            totalCount: cameraManager.pendingRecoveryClips.count
                        )
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    // Middle Preview & Teleprompter Area
                    // Keeps TeleprompterOverlayView mounted across lens switches & framing-hide so scroll position is never lost.
                    let maxPrompterOffsetY = max(
                        0,
                        screenH - safeTop - safeBottom - 36 - CGFloat(settings.prompterHeight) - 180
                    )
                    ZStack(alignment: .topLeading) {
                        TeleprompterOverlayView(
                            script: scriptStore.activeScript,
                            scriptOrderBadge: currentScriptOrderBadge,
                            isCurrentScriptDone: scriptStore.activeScript?.isDone ?? false,
                            settings: settings,
                            runtimeState: prompterRuntime,
                            voiceFollowEngine: voiceFollowEngine,
                            isRecording: isRecordEngaged,
                            maxVerticalOffset: maxPrompterOffsetY,
                            onOpenScriptList: { showScriptsSheet = true },
                            onPreviousScript: {
                                if let prev = scriptStore.selectPreviousScript() {
                                    voiceFollowEngine.loadScript(prev)
                                }
                            },
                            onNextScript: {
                                if let next = scriptStore.selectNextScript() {
                                    voiceFollowEngine.loadScript(next)
                                }
                            },
                            onToggleVoiceFollow: {
                                let nextEnabled = !voiceFollowEngine.state.isEnabled
                                if nextEnabled {
                                    settings.staticPrompterOnRecord = false
                                    prompterRuntime.isAutoScrolling = false
                                    prompterRuntime.isPausedByUser = false
                                    voiceFollowEngine.setPaused(false)
                                }
                                voiceFollowEngine.setEnabled(nextEnabled, script: scriptStore.activeScript)
                            },
                            onHidePrompter: {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    isPrompterHiddenForFraming = true
                                    prompterRuntime.pauseAll()
                                }
                            },
                            onTotalHeightChange: { height in
                                if abs(prompterTotalHeight - height) > 1.0 {
                                    prompterTotalHeight = height
                                }
                            }
                        )
                        .padding(.top, 6)
                        .opacity(isPrompterVisible ? 1 : 0)
                        .allowsHitTesting(isPrompterVisible)
                        .animation(.easeInOut(duration: 0.18), value: isPrompterVisible)

                        // Tiny corner restore pill when prompter is hidden for framing check (never blocks actor face!)
                        if showRestorePrompterPill {
                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    isPrompterHiddenForFraming = false
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "eye.fill")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundColor(.yellow)
                                    Text("显示提词")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(.white)
                                }
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .background(Color.black.opacity(isRecordEngaged ? 0.45 : 0.62))
                                .clipShape(Capsule())
                                .overlay(Capsule().stroke(Color.yellow.opacity(0.55), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 8)
                            .padding(.leading, 12)
                            .transition(.opacity)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                    // Interactive Camera Startup & Diagnostics Card (auto-hides once preview is live)
                    if !cameraManager.isSessionRunning && cameraManager.permissionError == nil {
                        cameraStartupDiagnosticsCard
                            .padding(.horizontal, 16)
                            .padding(.bottom, 12)
                    }

                    // Floating Toast Message
                    if let toastMessage {
                        Text(toastMessage)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(toastIsError ? Color.red.opacity(0.92) : Color.black.opacity(0.8))
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.2), lineWidth: 1))
                            .padding(.bottom, 10)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

                    // Failed Photo Save Retry Banner
                    if !isRecordEngaged, let failed = pendingFailedSave {
                        failedSaveRetryBar(failed)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 10)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

                    // Bottom-Corner Telemetry Strip (Remaining recording time pinned to bottom-right in standby & recording; zero battery icon; active non-default badges at bottom-left)
                    BottomCornerTelemetryView(
                        status: cameraManager.recordingStatus,
                        isRecording: isRecordEngaged,
                        showGrid: settings.showGrid,
                        safetyGuideMode: settings.safetyGuideMode,
                        onTapUnlockAEAF: {
                            cameraManager.unlockFocusAndExposure()
                            showToast("已解除 AE/AF 锁定", isError: false)
                        },
                        onTapEV: {
                            toggleSettingsTab(.exposure)
                        },
                        onTapComposition: {
                            toggleSettingsTab(.composition)
                        }
                    )
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)

                    if showSettingsPanel && !isRecordEngaged {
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
                        // Standby Quick Review Pill (auto-hides during framing inspection when prompter is hidden!)
                        if !isRecordEngaged && !isPrompterHiddenForFraming, let clip = photoManager.lastClip {
                            lastClipReviewPill(clip: clip)
                                .padding(.horizontal, 14)
                                .padding(.bottom, 10)
                        }

                        // Physical Lens Switcher Capsule (dynamically shows real telephoto zoom factor)
                        if !isRecordEngaged && cameraManager.isSessionRunning {
                            LensSwitcherBarView(
                                availableLenses: cameraManager.availableLenses,
                                selectedLens: settings.selectedLens,
                                status: cameraManager.recordingStatus,
                                onSelectLens: { lens in
                                    switchToLens(lens)
                                }
                            )
                            .padding(.bottom, 12)
                        }

                        // Bottom Shutter & Recording Dock
                        bottomControlBar
                            .padding(.horizontal, 20)
                            .padding(.bottom, max(12, safeBottom > 0 ? 14 : 20))
                    }
                }

                // 3. Camera / Mic Permission Error Overlay
                if let error = cameraManager.permissionError {
                    permissionErrorOverlay(error)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            ScriptImportBus.shared.attach(store: scriptStore)
            hardwareSync.bind(settings: settings, cameraManager: cameraManager)
            setupRecordingCallbacks()
            cameraManager.refreshDiagnostics()
            cameraManager.scanPendingRecoveryClips()
            levelMotionManager.start(isRecording: isRecordEngaged, enabled: settings.showSpiritLevel)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                cameraManager.start(with: settings, forcePrompt: false)
            }
        }
        .onChange(of: isRecordEngaged) { _, engaged in
            levelMotionManager.updateState(isRecording: engaged, enabled: settings.showSpiritLevel)
            if engaged && showSettingsPanel {
                withAnimation(.easeInOut(duration: 0.16)) {
                    showSettingsPanel = false
                }
            }
        }
        .onChange(of: settings.showSpiritLevel) { _, enabled in
            levelMotionManager.updateState(isRecording: isRecordEngaged, enabled: enabled)
        }
        .onChange(of: isPrompterVisible) { _, visible in
            if !visible {
                prompterRuntime.isAutoScrolling = false
                if voiceFollowEngine.state.isEnabled {
                    voiceFollowEngine.setEnabled(false, script: scriptStore.activeScript)
                }
            }
        }
        .onChange(of: scriptStore.activeScript?.id) { _, _ in
            voiceFollowEngine.loadScript(scriptStore.activeScript)
        }
        .onChange(of: scriptStore.activeScript?.content) { _, _ in
            voiceFollowEngine.loadScript(scriptStore.activeScript)
        }
        .onReceive(ScriptImportBus.shared.$latestResult.compactMap { $0 }) { result in
            if let firstID = result.firstImportedID {
                scriptStore.selectedScriptID = firstID
                voiceFollowEngine.loadScript(scriptStore.activeScript)
            }
            showToast("✓ \(result.summary)", isError: false)
        }
        .onReceive(ScriptImportBus.shared.$latestError.compactMap { $0 }) { errMsg in
            showToast(errMsg, isError: true)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                cameraManager.handleEnterForeground(with: settings)
                levelMotionManager.start(isRecording: isRecordEngaged, enabled: settings.showSpiritLevel)
            } else if newPhase == .background {
                prompterRuntime.pauseAll()
                voiceFollowEngine.setEnabled(false, script: scriptStore.activeScript)
                levelMotionManager.stop()
                cameraManager.handleEnterBackground()
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            prompterRuntime.pauseAll()
            voiceFollowEngine.setEnabled(false, script: scriptStore.activeScript)
            levelMotionManager.stop()
            hardwareSync.unbind()
            cameraManager.stop()
        }
        .sheet(isPresented: $showScriptsSheet) {
            ScriptListView(
                store: scriptStore,
                selectedScriptID: $scriptStore.selectedScriptID,
                onSelect: { selected in
                    voiceFollowEngine.loadScript(selected)
                }
            )
        }
        .sheet(isPresented: $showAudioInputPicker) {
            AudioInputPickerSheet(
                meter: cameraManager.audioMeter,
                allowBluetoothAuto: settings.allowBluetoothHFPAuto,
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
                    scriptTitle: scriptStore.activeScript?.title,
                    fetchAsset: { await photoManager.fetchLastClipAVAsset() },
                    onEnterPlayback: {
                        prompterRuntime.pauseAll()
                        voiceFollowEngine.setEnabled(false, script: scriptStore.activeScript)
                        levelMotionManager.stop()
                        cameraManager.enterPlaybackMode()
                    },
                    onExitPlayback: {
                        cameraManager.exitPlaybackMode()
                        levelMotionManager.start(isRecording: isRecordEngaged, enabled: settings.showSpiritLevel)
                    },
                    onDelete: { await performDeleteLastClip() }
                )
            }
        }
        .alert("未开启相册权限", isPresented: $showPhotosDeniedAlert) {
            Button("去系统设置开启") { openSystemSettings() }
            Button("稍后再说", role: .cancel) {}
        } message: {
            Text("录完视频将无法自动存入系统相册。建议前往「设置 → 原感提词 → 照片」开启完全访问，防止素材无法保存。")
        }
        .alert("相册权限受限，无法删除该视频", isPresented: $showLimitedPhotosDeleteAlert) {
            Button("去系统设置修改") { openSystemSettings() }
            Button("知道了", role: .cancel) {}
        } message: {
            Text("当前相册为「有限访问」权限，App 无权读取或删除刚刚保存的视频。请前往「设置 → 原感提词 → 照片」将权限改为「完全访问」。")
        }
        .alert("当前没有声音，录出来是无声视频", isPresented: $showNoAudioWarningAlert) {
            Button("去设置开启") {
                prompterRuntime.isAutoScrolling = false
                openSystemSettings()
            }
            Button("仍然录制") {
                beginRecordingTake()
            }
            Button("取消", role: .cancel) {
                prompterRuntime.isAutoScrolling = false
            }
        } message: {
            Text("未检测到可用的麦克风音频输入（可能未开启麦克风权限）。建议前往「设置 → 原感提词」开启麦克风后再拍，避免录出无声素材。")
        }
        .alert("外接麦没有声音波动！", isPresented: $showExternalMicNoSignalAlert) {
            Button("先去检查", role: .cancel) {
                prompterRuntime.isAutoScrolling = false
            }
            Button("仍然录制") {
                cameraManager.audioMeter.isNoSignalAlertDismissed = true
                beginRecordingTake()
            }
        } message: {
            Text("检测到已连接「\(externalMicNoSignalName)」，但电平持续无波动。请检查演员是否已佩戴麦克风、发射器是否开机或误触静音，避免录出无声素材。")
        }
    }

    // MARK: - Dynamic Spirit Level Avoidance
    private func computedLevelHUDOffsetY(screenHeight: CGFloat, safeTop: CGFloat, safeBottom: CGFloat) -> CGFloat {
        guard isPrompterVisible else { return 0 }
        let userOffsetY = CGFloat(settings.prompterOffsetY)
        // If user dragged the prompter into the lower half, move the spirit level cleanly into the clear upper area
        if userOffsetY > 140 {
            let clearTopCenter = safeTop + 38 + (userOffsetY * 0.5)
            return min(max(clearTopCenter - (screenHeight * 0.5), -screenHeight * 0.28), -36)
        }
        let topBarEstimate: CGFloat = 36
        let topOccupiedEnd = safeTop + topBarEstimate + userOffsetY + prompterTotalHeight + 10
        let bottomReserved: CGFloat = safeBottom + (isRecordEngaged ? 138 : (photoManager.lastClip != nil ? 234 : 180))
        let freeBottom = max(topOccupiedEnd + 64, screenHeight - bottomReserved)
        let targetCenterY = (topOccupiedEnd + freeBottom) * 0.5
        let rawOffset = targetCenterY - (screenHeight * 0.5)
        // Clamp so HUD stays gracefully within viewfinder bounds
        return min(max(rawOffset, 40), screenHeight * 0.28)
    }

    // MARK: - Top Bar (Single Slim Row — Keeps Teleprompter Directly Under Front Camera)
    @ViewBuilder
    private var topBarContainer: some View {
        if isRecordEngaged {
            // Recording Pure State: 1-meter readable large REC timer + enlarged L/R live mic meter
            HStack(spacing: 10) {
                RecordingTimerPillView(status: cameraManager.recordingStatus)
                Spacer(minLength: 6)
                AudioMeterBadgeView(
                    meter: cameraManager.audioMeter,
                    isRecording: true,
                    onTapPicker: {}
                )
            }
        } else {
            // Standby Single Compact Row: Camera Quality + WB + Live L/R Audio Meter
            HStack(spacing: 6) {
                // Pill 1: Resolution / Bitrate / Shutter -> Quality Tab
                Button {
                    toggleSettingsTab(.exposure)
                } label: {
                    HStack(spacing: 4) {
                        Text(settings.frameRate.label)
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                        Text("·")
                            .foregroundColor(.white.opacity(0.4))
                        Text(settings.bitratePreset.label)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white.opacity(0.85))
                        Text("·")
                            .foregroundColor(.white.opacity(0.4))
                        Text(compactShutterText)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundColor(settings.antiFlicker50Hz ? .yellow : .white.opacity(0.85))
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(
                        (showSettingsPanel && settingsPanelTab == .exposure)
                        ? Color.yellow.opacity(0.28)
                        : Color.black.opacity(0.58)
                    )
                    .clipShape(Capsule())
                    .overlay(
                        Capsule().stroke(
                            (showSettingsPanel && settingsPanelTab == .exposure)
                            ? Color.yellow.opacity(0.85)
                            : Color.white.opacity(0.16),
                            lineWidth: 1
                        )
                    )
                }
                .buttonStyle(.plain)

                // Pill 2: White Balance Kelvin -> WB Tab
                Button {
                    toggleSettingsTab(.whiteBalance)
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
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .background(
                        (showSettingsPanel && settingsPanelTab == .whiteBalance)
                        ? Color.orange.opacity(0.28)
                        : Color.black.opacity(0.58)
                    )
                    .clipShape(Capsule())
                    .overlay(
                        Capsule().stroke(
                            (showSettingsPanel && settingsPanelTab == .whiteBalance)
                            ? Color.orange.opacity(0.85)
                            : Color.white.opacity(0.16),
                            lineWidth: 1
                        )
                    )
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                AudioMeterBadgeView(
                    meter: cameraManager.audioMeter,
                    isRecording: false,
                    onTapPicker: {
                        cameraManager.refreshAvailableAudioInputs()
                        showAudioInputPicker = true
                    }
                )
            }
        }
    }

    private var compactShutterText: String {
        cameraManager.activeShutterLabel == "自动快门" ? "自动" : cameraManager.activeShutterLabel
    }

    private func toggleSettingsTab(_ tab: ProPanelTab) {
        guard !isRecordEngaged else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            if showSettingsPanel && settingsPanelTab == tab {
                showSettingsPanel = false
            } else {
                settingsPanelTab = tab
                showSettingsPanel = true
            }
        }
    }

    // MARK: - Pending Crash Recovery Banner
    private func pendingRecoveryBanner(clip: PendingRecoveryClip, totalCount: Int) -> some View {
        let isBusy = (isRecoveringClipID == clip.id)
        return HStack(spacing: 8) {
            Image(systemName: "film.stack.fill")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(.yellow)

            VStack(alignment: .leading, spacing: 1) {
                Text(totalCount > 1 ? "发现 \(totalCount) 条中断未入库素材" : "发现 1 条中断未入库素材")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.white)
                Text("体积约 \(clip.formattedSize)，可一键抢救导入相册")
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.82))
            }

            Spacer(minLength: 4)

            Button {
                guard !isBusy else { return }
                cameraManager.discardPendingClip(clip)
                showToast("已清理中断残留片段", isError: false)
            } label: {
                Text("忽略")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.9))
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(Color.white.opacity(0.16))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isBusy)

            Button {
                guard !isBusy else { return }
                isRecoveringClipID = clip.id
                cameraManager.recoverPendingClip(clip, photoLibrary: photoManager) { success in
                    isRecoveringClipID = nil
                    if success {
                        showToast("✓ 断片已抢救导入系统相册", isError: false)
                    } else {
                        showToast("导入失败，请检查相册完全访问权限后重试", isError: true)
                    }
                }
            } label: {
                Text(isBusy ? "导入中..." : "导入相册")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 11)
                    .frame(height: 30)
                    .background(Color.yellow)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isBusy)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.28))
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.yellow.opacity(0.65), lineWidth: 1)
        )
    }

    // MARK: - Camera Startup Diagnostics Card
    private var cameraStartupDiagnosticsCard: some View {
        VStack(spacing: 10) {
            Text(cameraManager.startupStatusText ?? "\(settings.selectedLens.statusTag(telephotoZoomDisplay: cameraManager.recordingStatus.telephotoZoomDisplay))相机待启动")
                .font(.subheadline.bold())
                .foregroundColor(.yellow)

            VStack(alignment: .leading, spacing: 4) {
                Text("相机权限：\(cameraManager.videoAuthSummary)　麦克风：\(cameraManager.audioAuthSummary)")
                Text("当前镜头：\(cameraManager.detectedCameraSummary)")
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
    }

    // MARK: - Permission Error Overlay
    private func permissionErrorOverlay(_ error: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill")
                .font(.system(size: 42))
                .foregroundColor(.yellow)
            Text(error)
                .font(.headline)
                .multilineTextAlignment(.center)
                .foregroundColor(.white)
            Button("前往系统设置") {
                openSystemSettings()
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

    // MARK: - Failed Save Retry Bar
    private func failedSaveRetryBar(_ failed: PendingFailedSave) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("相册保存失败（素材已保留）")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white)
                Text(failed.errorMessage)
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.85))
                    .lineLimit(2)
            }

            Spacer(minLength: 4)

            Button {
                openSystemSettings()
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

    // MARK: - Safe Quick Review Last Clip Pill (All Deletions Happen Safely Inside LastClipPlayerView!)
    private func lastClipReviewPill(clip: RecordedClipInfo) -> some View {
        Button {
            showLastClipPlayer = true
        } label: {
            HStack(spacing: 10) {
                if let thumb = clip.thumbnail {
                    Image(uiImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 36, height: 36)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            Image(systemName: "play.fill")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(.white)
                                .shadow(radius: 2)
                        )
                } else {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
                        .foregroundColor(.yellow)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text("已存相册 · 点击精准复盘 / 过稿 / 删废片")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    Text("刚拍时长 \(formatDuration(clip.duration))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.white.opacity(0.75))
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white.opacity(0.7))
            }
            .padding(.horizontal, 12)
            .frame(height: 50)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.black.opacity(0.68))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.white.opacity(0.2), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Bottom Main Shutter Dock
    private var bottomControlBar: some View {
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
                    .buttonStyle(.plain)
                } else {
                    Button {
                        switchToLens(.front)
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
                    .buttonStyle(.plain)
                }
            } else if settings.selectedLens.isFront {
                // Recording Pure State Left: Manual Reset-to-Top (only resets when actor intentionally taps)
                Button {
                    prompterRuntime.triggerResetToTop()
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
                    .background(Color.black.opacity(0.62))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.18), lineWidth: 1))
                }
                .buttonStyle(.plain)
            } else {
                Color.clear.frame(width: 68, height: 58)
            }

            Spacer()

            // Center Big Record / Stop Button (Zero countdown — instant response + generous 92x92 hit area!)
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
                .frame(width: 92, height: 92)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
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
                .buttonStyle(.plain)
            } else if settings.selectedLens.isFront {
                // Recording Pure State Right: Unified Pause/Resume (controls active Voice Follow OR Auto-Scroll cleanly!)
                RecordingUnifiedPauseButton(
                    runtimeState: prompterRuntime,
                    voiceState: voiceFollowEngine.state,
                    onTogglePause: {
                        toggleUnifiedPrompterPause()
                    }
                )
            } else {
                Color.clear.frame(width: 68, height: 58)
            }
        }
    }

    // MARK: - Actions
    private func switchToLens(_ lens: CameraLensOption) {
        guard settings.selectedLens != lens else { return }
        let previousLens = settings.selectedLens
        if !isRecordEngaged {
            triggerStandbyHaptic(.light)
        }
        withAnimation(.easeInOut(duration: 0.18)) {
            settings.selectedLens = lens
            if !lens.isFront {
                prompterRuntime.isAutoScrolling = false
            }
        }
        cameraManager.switchLens(to: lens, from: previousLens, settings: settings) { rollbackLens in
            withAnimation(.easeInOut(duration: 0.18)) {
                settings.selectedLens = rollbackLens
            }
            showToast("镜头切换失败，已保持原镜头", isError: true)
        }
    }

    private func toggleUnifiedPrompterPause() {
        if voiceFollowEngine.state.isEnabled {
            let nextPaused = !voiceFollowEngine.state.isPaused
            voiceFollowEngine.setPaused(nextPaused)
            prompterRuntime.isPausedByUser = nextPaused
            prompterRuntime.isAutoScrolling = false
        } else {
            if prompterRuntime.isAutoScrolling {
                prompterRuntime.pauseAll()
            } else {
                prompterRuntime.resumeAutoScroll()
            }
        }
    }

    private func handleRecordButtonTap() {
        guard !cameraManager.isStartingRecording else { return }

        let now = Date()
        guard now.timeIntervalSince(lastRecordTapTime) >= 0.35 else { return }
        lastRecordTapTime = now

        if cameraManager.isRecording {
            // Iron Rule #8: strictly NO haptic motor burst while recording is stopping/finalizing audio!
            prompterRuntime.isAutoScrolling = false
            prompterRuntime.isPausedByUser = false
            voiceFollowEngine.setPaused(false)
            cameraManager.stopRecording()
            return
        }

        guard cameraManager.isSessionRunning else {
            showToast("相机正在启动中，请稍候...", isError: true)
            cameraManager.start(with: settings)
            return
        }

        cameraManager.isStartingRecording = true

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
                prompterRuntime.isAutoScrolling = false
                showNoAudioWarningAlert = true
            case .externalMicNoSignal(let micName):
                cameraManager.isStartingRecording = false
                prompterRuntime.isAutoScrolling = false
                externalMicNoSignalName = micName
                // Standby warning haptic (not recording yet)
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
        // Strictly NO countdown — instant take start!
        if settings.selectedLens.isFront {
            // Respect user's jump-cut habit: only reset to top if explicitly enabled (default false)
            if settings.autoResetOnNewTake {
                prompterRuntime.triggerResetToTop()
                voiceFollowEngine.resetToTop()
            }
            if settings.staticPrompterOnRecord {
                // Short-script static mode: keep teleprompter completely still during recording
                prompterRuntime.pauseAll()
                voiceFollowEngine.setPaused(true)
            } else {
                prompterRuntime.isPausedByUser = false
                if voiceFollowEngine.state.isEnabled {
                    voiceFollowEngine.setPaused(false)
                    prompterRuntime.isAutoScrolling = false
                } else {
                    prompterRuntime.resumeAutoScroll()
                }
            }
        }
        cameraManager.startRecording(settings: settings)
    }

    private func triggerStandbyHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        guard !isRecordEngaged else { return }
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.impactOccurred()
    }

    private func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    private func setupRecordingCallbacks() {
        let runtime = prompterRuntime
        let engine = voiceFollowEngine
        let hasTriggeredPhotosBinding = $hasTriggeredSequentialPhotosAuth
        let showPhotosDeniedBinding = $showPhotosDeniedAlert
        let retryingSaveBinding = $isRetryingSave
        let failedSaveBinding = $pendingFailedSave
        let toastMessageBinding = $toastMessage
        let toastIsErrorBinding = $toastIsError
        let toastGenBinding = $toastGeneration

        cameraManager.onCameraAndMicPermissionsReady = { [weak photoManager] in
            guard !hasTriggeredPhotosBinding.wrappedValue else { return }
            hasTriggeredPhotosBinding.wrappedValue = true
            Task {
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

        engine.loadScript(scriptStore.activeScript)

        cameraManager.onAudioSampleBufferForSpeech = { sampleBuffer in
            engine.appendAudioSampleBuffer(sampleBuffer)
        }
        cameraManager.onAudioRouteSwitched = {
            engine.handleAudioRouteChanged()
        }
        cameraManager.onSessionInterrupted = {
            DispatchQueue.main.async {
                runtime.pauseAll()
            }
        }
        cameraManager.onRecordingFinished = { [weak cameraManager, weak photoManager] fileURL, duration, wasInterrupted in
            guard let photoManager else {
                cameraManager?.notifyBackgroundSaveCompleted()
                return
            }
            let resolutionLabel = cameraManager?.activeResolutionLabel ?? "4K SDR"
            Self.saveRecordedClipToPhotos(
                cameraManager: cameraManager,
                photoManager: photoManager,
                fileURL: fileURL,
                duration: duration,
                wasInterrupted: wasInterrupted,
                resolutionLabel: resolutionLabel,
                isRetryingSave: retryingSaveBinding,
                pendingFailedSave: failedSaveBinding,
                toastMessage: toastMessageBinding,
                toastIsError: toastIsErrorBinding,
                toastGeneration: toastGenBinding
            )
        }
        cameraManager.onRecordingError = { [weak cameraManager] msg in
            let work = {
                cameraManager?.isStartingRecording = false
                runtime.isAutoScrolling = false
                Self.presentToast(
                    msg,
                    isError: true,
                    toastMessage: toastMessageBinding,
                    toastIsError: toastIsErrorBinding,
                    toastGeneration: toastGenBinding
                )
            }
            if Thread.isMainThread {
                work()
            } else {
                DispatchQueue.main.async(execute: work)
            }
        }
        cameraManager.onLowDiskSpaceWarning = { msg in
            let work = {
                Self.presentToast(
                    msg,
                    isError: true,
                    toastMessage: toastMessageBinding,
                    toastIsError: toastIsErrorBinding,
                    toastGeneration: toastGenBinding
                )
            }
            if Thread.isMainThread {
                work()
            } else {
                DispatchQueue.main.async(execute: work)
            }
        }
        scriptStore.onStorageError = { msg in
            Self.presentToast(
                msg,
                isError: true,
                toastMessage: toastMessageBinding,
                toastIsError: toastIsErrorBinding,
                toastGeneration: toastGenBinding
            )
        }
        if let existingScriptErr = scriptStore.storageErrorMessage {
            Self.presentToast(
                existingScriptErr,
                isError: true,
                toastMessage: toastMessageBinding,
                toastIsError: toastIsErrorBinding,
                toastGeneration: toastGenBinding
            )
        }
    }

    private func saveRecordedClipToPhotos(fileURL: URL, duration: TimeInterval, wasInterrupted: Bool) {
        Self.saveRecordedClipToPhotos(
            cameraManager: cameraManager,
            photoManager: photoManager,
            fileURL: fileURL,
            duration: duration,
            wasInterrupted: wasInterrupted,
            resolutionLabel: cameraManager.activeResolutionLabel,
            isRetryingSave: $isRetryingSave,
            pendingFailedSave: $pendingFailedSave,
            toastMessage: $toastMessage,
            toastIsError: $toastIsError,
            toastGeneration: $toastGeneration
        )
    }

    private static func saveRecordedClipToPhotos(
        cameraManager: CameraManager?,
        photoManager: PhotoLibraryManager,
        fileURL: URL,
        duration: TimeInterval,
        wasInterrupted: Bool,
        resolutionLabel: String,
        isRetryingSave: Binding<Bool>,
        pendingFailedSave: Binding<PendingFailedSave?>,
        toastMessage: Binding<String?>,
        toastIsError: Binding<Bool>,
        toastGeneration: Binding<Int>
    ) {
        Task {
            defer {
                cameraManager?.notifyBackgroundSaveCompleted()
            }
            do {
                _ = try await photoManager.saveVideoToPhotos(fileURL: fileURL, duration: duration)
                await MainActor.run {
                    isRetryingSave.wrappedValue = false
                    if pendingFailedSave.wrappedValue?.url == fileURL {
                        pendingFailedSave.wrappedValue = nil
                    }
                    let prefix = wasInterrupted ? "✓ 因中断已自动保存至相册" : "✓ 已自动存进系统相册"
                    Self.presentToast(
                        "\(prefix)（\(resolutionLabel)）",
                        isError: false,
                        toastMessage: toastMessage,
                        toastIsError: toastIsError,
                        toastGeneration: toastGeneration
                    )
                }
            } catch {
                await MainActor.run {
                    isRetryingSave.wrappedValue = false
                    pendingFailedSave.wrappedValue = PendingFailedSave(
                        url: fileURL,
                        duration: duration,
                        errorMessage: error.localizedDescription
                    )
                    Self.presentToast(
                        error.localizedDescription,
                        isError: true,
                        toastMessage: toastMessage,
                        toastIsError: toastIsError,
                        toastGeneration: toastGeneration
                    )
                }
            }
        }
    }

    /// Returns `true` ONLY when the video was genuinely deleted from Photos.
    /// Respects user habit: deleting a bad take NEVER auto-resets teleprompter to top.
    private func performDeleteLastClip() async -> Bool {
        let result = await photoManager.deleteLastClip()
        return await MainActor.run {
            switch result {
            case .deleted:
                showToast("🗑 已从相册删除废片，随时重拍", isError: false)
                return true
            case .cancelledOrFailed:
                showToast("已取消删除", isError: false)
                return false
            case .limitedAccessBlocked:
                showLimitedPhotosDeleteAlert = true
                return false
            }
        }
    }

    private func showToast(_ text: String, isError: Bool) {
        Self.presentToast(
            text,
            isError: isError,
            toastMessage: $toastMessage,
            toastIsError: $toastIsError,
            toastGeneration: $toastGeneration
        )
    }

    private static func presentToast(
        _ text: String,
        isError: Bool,
        toastMessage: Binding<String?>,
        toastIsError: Binding<Bool>,
        toastGeneration: Binding<Int>
    ) {
        toastGeneration.wrappedValue += 1
        let gen = toastGeneration.wrappedValue
        withAnimation {
            toastMessage.wrappedValue = text
            toastIsError.wrappedValue = isError
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
            guard toastGeneration.wrappedValue == gen else { return }
            withAnimation {
                toastMessage.wrappedValue = nil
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

// MARK: - Isolated Preview Surface (keeps AE/AF & EV updates out of MainCameraView)
private struct IsolatedPreviewSurfaceView: View {
    let cameraManager: CameraManager
    @ObservedObject var status: RecordingStatusModel
    @ObservedObject var settings: CameraSettings
    let isRecording: Bool

    var body: some View {
        CameraPreviewView(
            session: cameraManager.session,
            isSessionRunning: cameraManager.isSessionRunning,
            isRecording: isRecording,
            isRearLens: !settings.selectedLens.isFront,
            isAEAFLocked: status.isAEAFLocked,
            currentEVBias: settings.exposureBias,
            lensChangeToken: settings.selectedLens,
            onPreviewLayerReady: { layer in
                cameraManager.attachPreviewLayer(layer)
            },
            onTapToFocus: { devicePoint in
                if status.isAEAFLocked {
                    cameraManager.unlockFocusAndExposure()
                }
                return cameraManager.focusAndExpose(at: devicePoint)
            },
            onLongPressToLock: { devicePoint in
                cameraManager.lockFocusAndExposure(at: devicePoint)
            },
            onAdjustEV: { ev in
                settings.exposureBias = ev
                cameraManager.setEVBias(ev)
            },
            onQueryCurrentZoom: {
                cameraManager.currentZoomFactor()
            },
            onPinchZoom: { factor in
                cameraManager.setPinchZoom(factor: factor)
            }
        )
    }
}

// MARK: - Isolated 2pt Breathing Red Tally Border (1-Meter Readability)
private struct RecordingTallyBorderView: View {
    let isRecording: Bool
    @State private var isBright = true

    var body: some View {
        if isRecording {
            RoundedRectangle(cornerRadius: 0)
                .strokeBorder(Color.red.opacity(isBright ? 0.92 : 0.45), lineWidth: 2.5)
                .allowsHitTesting(false)
                .onAppear {
                    isBright = true
                    withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                        isBright = false
                    }
                }
                .onDisappear {
                    isBright = true
                }
        }
    }
}

// MARK: - Isolated Recording Timer Pill (Only THIS view redraws at 1Hz!)
private struct RecordingTimerPillView: View {
    @ObservedObject var status: RecordingStatusModel
    @State private var dotPulse = true

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(Color.red)
                .frame(width: 10, height: 10)
                .opacity(dotPulse ? 1.0 : 0.35)

            Text(status.formattedDuration)
                .font(.system(size: 15, weight: .heavy, design: .monospaced))
                .foregroundColor(.white)

            if status.isThermalWarning {
                Image(systemName: "thermometer.high")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.orange)
            }
        }
        .padding(.horizontal, 11)
        .frame(height: 30)
        .background(Color.black.opacity(0.72))
        .clipShape(Capsule())
        .overlay(Capsule().stroke(Color.red.opacity(0.75), lineWidth: 1.4))
        .onAppear {
            dotPulse = true
            withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                dotPulse = false
            }
        }
        .onDisappear {
            dotPulse = true
        }
    }
}

// MARK: - Isolated Bottom-Corner Telemetry Strip (Remaining Time at Bottom-Right, Active Badges at Bottom-Left, Zero Battery Icon)
private struct BottomCornerTelemetryView: View {
    @ObservedObject var status: RecordingStatusModel
    let isRecording: Bool
    let showGrid: Bool
    let safetyGuideMode: SafetyGuideMode
    let onTapUnlockAEAF: () -> Void
    let onTapEV: () -> Void
    let onTapComposition: () -> Void

    private var hasLeftBadges: Bool {
        if status.isAEAFLocked || status.isThermalWarning {
            return true
        }
        if !isRecording && (abs(status.currentEVOffset) >= 0.05 || safetyGuideMode != .none || showGrid) {
            return true
        }
        return false
    }

    var body: some View {
        if hasLeftBadges || status.hasStorageEstimate {
            HStack(spacing: 6) {
                // Bottom-Left: Active Non-Default Status Badges (zero space when inactive)
                HStack(spacing: 5) {
                    if status.isAEAFLocked {
                        if isRecording {
                            aeafBadgeLabel
                        } else {
                            Button(action: onTapUnlockAEAF) {
                                aeafBadgeLabel
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if !isRecording && abs(status.currentEVOffset) >= 0.05 {
                        Button(action: onTapEV) {
                            Text(String(format: "EV%+.1f", status.currentEVOffset))
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundColor(.yellow)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3.5)
                                .background(Color.black.opacity(0.54))
                                .clipShape(Capsule())
                                .overlay(Capsule().stroke(Color.yellow.opacity(0.6), lineWidth: 0.9))
                        }
                        .buttonStyle(.plain)
                    }

                    if !isRecording && (safetyGuideMode != .none || showGrid) {
                        Button(action: onTapComposition) {
                            HStack(spacing: 3) {
                                Image(systemName: "grid")
                                    .font(.system(size: 9, weight: .semibold))
                                Text(safetyGuideMode != .none ? safetyGuideMode.label : "网格")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundColor(.white.opacity(0.9))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(Color.black.opacity(0.5))
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.8))
                        }
                        .buttonStyle(.plain)
                    }

                    if status.isThermalWarning {
                        HStack(spacing: 3) {
                            Image(systemName: "thermometer.high")
                                .font(.system(size: 10, weight: .bold))
                            Text(status.thermalState == .critical ? "严重过热" : "机身偏热")
                                .font(.system(size: 10, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(status.thermalState == .critical ? Color.red.opacity(0.9) : Color.orange.opacity(0.85))
                        .clipShape(Capsule())
                        .allowsHitTesting(false)
                    }
                }

                Spacer(minLength: 4)

                // Bottom-Right: Always-Visible Remaining Recording Time (both standby and recording!)
                if status.hasStorageEstimate {
                    HStack(spacing: 3.5) {
                        Image(systemName: "internaldrive")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(formatRemainingTime(status.remainingMinutes))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    }
                    .foregroundColor(status.isLowStorage ? .orange : .white.opacity(0.9))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(status.isLowStorage ? Color.orange.opacity(0.24) : Color.black.opacity(0.54))
                    .clipShape(Capsule())
                    .overlay(
                        Capsule().stroke(
                            status.isLowStorage ? Color.orange.opacity(0.75) : Color.white.opacity(0.16),
                            lineWidth: 0.9
                        )
                    )
                    .allowsHitTesting(false)
                }
            }
        }
    }

    private var aeafBadgeLabel: some View {
        HStack(spacing: 3) {
            Image(systemName: "lock.fill")
                .font(.system(size: 9, weight: .bold))
            Text("AE/AF锁")
                .font(.system(size: 10, weight: .heavy))
        }
        .foregroundColor(.black)
        .padding(.horizontal, 7)
        .padding(.vertical, 3.5)
        .background(Color.yellow)
        .clipShape(Capsule())
    }

    private func formatRemainingTime(_ mins: Int) -> String {
        let clamped = max(0, mins)
        if clamped >= 60 {
            let h = clamped / 60
            let m = clamped % 60
            return m == 0 ? "剩 \(h)h" : "剩 \(h)h\(m)m"
        }
        return "剩 \(clamped)m"
    }
}

// MARK: - Isolated Dynamic Physical Lens Switcher Bar
private struct LensSwitcherBarView: View {
    let availableLenses: [CameraLensOption]
    let selectedLens: CameraLensOption
    @ObservedObject var status: RecordingStatusModel
    let onSelectLens: (CameraLensOption) -> Void

    var body: some View {
        HStack(spacing: 4) {
            ForEach(availableLenses) { lens in
                let isSelected = (selectedLens == lens)
                Button {
                    onSelectLens(lens)
                } label: {
                    HStack(spacing: 3) {
                        if lens.isFront {
                            Image(systemName: "person.crop.rectangle")
                                .font(.system(size: 11, weight: .bold))
                        }
                        Text(lens.shortLabel(telephotoZoomDisplay: status.telephotoZoomDisplay))
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                    }
                    .padding(.horizontal, lens.isFront ? 11 : 10)
                    .frame(height: 34)
                    .background(isSelected ? Color.yellow : Color.clear)
                    .foregroundColor(isSelected ? .black : .white.opacity(0.92))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                if lens.isFront && availableLenses.count > 1 {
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
}

// MARK: - Isolated Recording Unified Pause/Resume Button (Controls Voice Follow OR Auto-Scroll!)
private struct RecordingUnifiedPauseButton: View {
    @ObservedObject var runtimeState: PrompterRuntimeState
    @ObservedObject var voiceState: VoiceFollowState
    let onTogglePause: () -> Void

    private var isPausedNow: Bool {
        if voiceState.isEnabled {
            return voiceState.isPaused
        }
        return !runtimeState.isAutoScrolling
    }

    var body: some View {
        Button(action: onTogglePause) {
            VStack(spacing: 4) {
                Image(systemName: isPausedNow ? "play.fill" : "pause.fill")
                    .font(.system(size: 20, weight: .bold))
                Text(isPausedNow ? "继续" : "暂停")
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(isPausedNow ? .black : .white)
            .frame(width: 68, height: 58)
            .background(isPausedNow ? Color.yellow : Color.black.opacity(0.62))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(isPausedNow ? Color.yellow : Color.white.opacity(0.18), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Isolated Upgraded L/R Stereo Audio Meter Capsule (1-Meter Readable During Recording!)
struct AudioMeterBadgeView: View {
    @ObservedObject var meter: AudioMeterModel
    let isRecording: Bool
    let onTapPicker: () -> Void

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

    private var anyClipping: Bool {
        meter.isClipping || meter.leftClipping || meter.rightClipping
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
            HStack(spacing: isRecording ? 7 : 5) {
                Image(systemName: activeIconName)
                    .font(.system(size: isRecording ? 14 : 12, weight: .bold))
                    .foregroundColor(accentColor)

                Text(isExternalWarning ? "无波动" : meter.micName)
                    .font(.system(size: isRecording ? 12 : 11, weight: isExternalWarning ? .heavy : .semibold))
                    .foregroundColor(isExternalWarning ? .white : (meter.isExternalMic ? accentColor : .white.opacity(0.92)))
                    .lineLimit(1)
                    .frame(maxWidth: isRecording ? 84 : 64, alignment: .leading)

                // L/R Dual-Channel Level Bars (enlarged & high-contrast during recording for 1-meter visibility)
                if meter.isStereo {
                    VStack(spacing: isRecording ? 3 : 2) {
                        channelBarRow(
                            label: "L",
                            level: meter.leftLevel,
                            peak: meter.leftPeak,
                            clipping: meter.leftClipping
                        )
                        channelBarRow(
                            label: "R",
                            level: meter.rightLevel,
                            peak: meter.rightPeak,
                            clipping: meter.rightClipping
                        )
                    }
                } else {
                    monoSegmentedBar
                }

                // Hide misleading dropdown arrow during recording (pure non-interactive state)
                if !isRecording {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.white.opacity(0.65))
                }
            }
            .padding(.horizontal, isRecording ? 10 : 9)
            .frame(height: 30)
            .background(isExternalWarning ? Color.red.opacity(0.9) : Color.black.opacity(isRecording ? 0.72 : 0.58))
            .clipShape(Capsule())
            .overlay(
                Capsule().stroke(
                    isExternalWarning
                    ? Color.yellow.opacity(0.95)
                    : (anyClipping ? Color.red : (meter.isExternalMic ? accentColor.opacity(0.7) : Color.white.opacity(0.18))),
                    lineWidth: (isExternalWarning || anyClipping) ? 1.6 : 1.1
                )
            )
        }
        .buttonStyle(.plain)
        .allowsHitTesting(!isRecording)
    }

    private func channelBarRow(label: String, level: Float, peak: Float, clipping: Bool) -> some View {
        let segCount = isRecording ? 10 : 8
        let filled = Int((min(max(level, 0), 1) * Float(segCount)).rounded())
        let peakIdx = min(segCount - 1, max(0, Int((min(max(peak, 0), 1) * Float(segCount)).rounded()) - 1))
        let showPeak = peak > 0.06

        return HStack(spacing: isRecording ? 2 : 1.5) {
            Text(label)
                .font(.system(size: isRecording ? 8 : 7, weight: .heavy, design: .monospaced))
                .foregroundColor(clipping ? .red : .white.opacity(0.75))
                .frame(width: 8, alignment: .leading)

            ForEach(0..<segCount, id: \.self) { idx in
                let isActive = idx < filled
                let isPeakHold = showPeak && idx == peakIdx
                RoundedRectangle(cornerRadius: 1.2)
                    .fill(barColor(index: idx, total: segCount, active: isActive || isPeakHold, clipping: clipping))
                    .frame(width: isRecording ? 4.4 : 3.2, height: isRecording ? 6.5 : 5.0)
            }
        }
    }

    private var monoSegmentedBar: some View {
        let segCount = isRecording ? 12 : 10
        let activeCount: Int
        if meter.level > 0.001 {
            activeCount = Int((min(max(meter.level, 0), 1) * Float(segCount)).rounded())
        } else {
            activeCount = min(segCount, Int(round(Double(meter.activeSegments) * Double(segCount) / 10.0)))
        }
        let peakVal = max(meter.leftPeak, meter.rightPeak)
        let peakIdx = min(segCount - 1, max(0, Int((min(max(peakVal, 0), 1) * Float(segCount)).rounded()) - 1))
        let showPeak = peakVal > 0.06

        return HStack(spacing: isRecording ? 2.2 : 1.8) {
            ForEach(0..<segCount, id: \.self) { idx in
                let active = idx < activeCount
                let isPeak = showPeak && idx == peakIdx
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(barColor(index: idx, total: segCount, active: active || isPeak, clipping: anyClipping))
                    .frame(width: isRecording ? 4.4 : 3.2, height: isRecording ? 16 : 12)
            }
        }
    }

    private func barColor(index: Int, total: Int, active: Bool, clipping: Bool) -> Color {
        guard active else { return Color.white.opacity(0.18) }
        let ratio = Double(index + 1) / Double(max(1, total))
        if ratio >= 0.85 || clipping { return .red }
        if ratio >= 0.65 { return .yellow }
        return .green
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
                            Text((meter.activeSegments > 0 || meter.level > 0.02)
                                 ? (meter.isStereo ? "双声道 L/R 正常波动" : "检测到正常声音波动")
                                 : "暂无明显电平波动，可试说一句检查")
                                .font(.system(size: 11))
                                .foregroundColor((meter.activeSegments > 0 || meter.level > 0.02) ? .green : .secondary)
                        }

                        Spacer()

                        if meter.isStereo {
                            VStack(spacing: 3) {
                                miniStereoRow(label: "L", level: meter.leftLevel, clip: meter.leftClipping)
                                miniStereoRow(label: "R", level: meter.rightLevel, clip: meter.rightClipping)
                            }
                        } else {
                            HStack(spacing: 2.5) {
                                ForEach(0..<10, id: \.self) { idx in
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(idx < meter.activeSegments ? (idx >= 8 ? Color.red : (idx >= 6 ? Color.yellow : Color.green)) : Color.white.opacity(0.18))
                                        .frame(width: 4, height: 16)
                                }
                            }
                        }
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

    private func miniStereoRow(label: String, level: Float, clip: Bool) -> some View {
        let filled = Int((min(max(level, 0), 1) * 10.0).rounded())
        return HStack(spacing: 2) {
            Text(label)
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(clip ? .red : .secondary)
                .frame(width: 10, alignment: .leading)
            ForEach(0..<10, id: \.self) { idx in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(idx < filled ? (idx >= 8 || clip ? Color.red : (idx >= 6 ? Color.yellow : Color.green)) : Color.white.opacity(0.18))
                    .frame(width: 4, height: 7)
            }
        }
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
