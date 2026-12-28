import SwiftUI
import Photos

/// PurePrompter v2.1 Main Camera Workspace.
/// Strictly isolates all high-frequency states (`recordingTimer`, `audioMeter`, `levelMotionManager.hudModel`,
/// `voiceFollowEngine.state`) and low-frequency hardware telemetry (`telemetryModel`) into dedicated leaf subviews
/// so `MainCameraView.body` performs ZERO 1Hz redraws during recording and ZERO 8Hz Auto-ISO redraws (Iron Rule #7).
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
    @StateObject private var viewModel = MainCameraViewModel()

    @State private var prompterTotalHeight: CGFloat = 260
    @State private var isPrompterHiddenForFraming: Bool = false
    @State private var showScriptsSheet = false
    @State private var showSettingsPanel = false
    @State private var settingsPanelTab: ProPanelTab = .whiteBalance
    @State private var showAudioInputPicker = false

    /// Strictly honors user habit: teleprompter is front-camera only (never shown on rear lenses),
    /// and can be 1-tap hidden while inspecting actor framing.
    private var isPrompterVisible: Bool {
        settings.selectedLens.isFront
            && !isPrompterHiddenForFraming
            && (!showSettingsPanel || settingsPanelTab == .prompter)
    }

    /// Shows a prominent thumb-zone toggle pill to hide/restore the prompter in standby only (never shown while recording).
    private var showPrompterVisibilityTogglePill: Bool {
        settings.selectedLens.isFront
            && !isRecordEngaged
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
            let levelHUDInput = LevelHUDLayoutCalculator.Input(
                screenHeight: screenH,
                safeTop: safeTop,
                safeBottom: safeBottom,
                isPrompterVisible: isPrompterVisible,
                prompterOffsetY: CGFloat(settings.prompterOffsetY),
                prompterTotalHeight: prompterTotalHeight,
                isRecording: isRecordEngaged,
                hasLastClip: photoManager.lastClip != nil
            )
            let levelOffsetY = LevelHUDLayoutCalculator.computeOffsetY(levelHUDInput)
            let maxPrompterOffsetY = LevelHUDLayoutCalculator.computeMaxPrompterOffsetY(
                screenHeight: screenH,
                safeTop: safeTop,
                safeBottom: safeBottom,
                prompterHeight: CGFloat(settings.prompterHeight)
            )
            let previewBottomExclusion = CameraPreviewLayout.computeBottomExclusion(
                isRecording: isRecordEngaged,
                hasLastClip: photoManager.lastClip != nil,
                showSettingsPanel: showSettingsPanel
            )

            ZStack {
                // 1. Full-screen Native 4K Camera Preview (subscribes to low-frequency telemetryModel — ZERO 1Hz updateUIView!)
                IsolatedPreviewSurfaceView(
                    cameraManager: cameraManager,
                    telemetry: cameraManager.telemetryModel,
                    settings: settings,
                    isRecording: isRecordEngaged,
                    isInteractionDisabled: showSettingsPanel,
                    bottomExclusionHeight: previewBottomExclusion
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
                    hudModel: levelMotionManager.hudModel,
                    isRecording: isRecordEngaged,
                    isEnabled: settings.showSpiritLevel && cameraManager.isSessionRunning && !showSettingsPanel
                )
                .offset(y: levelOffsetY)
                .animation(.easeInOut(duration: 0.2), value: levelOffsetY)
                .ignoresSafeArea()

                // 1.75 1-Meter Readable 2.5pt 1Hz Stepped Red Tally Border during Recording
                RecordingTallyBorderView(
                    isRecording: isRecordEngaged,
                    timer: cameraManager.recordingTimer
                )
                .ignoresSafeArea()

                // 2. Main Interactive Overlay Stack
                VStack(spacing: 0) {
                    // Top Status Bar (Strict fixed 32pt height — ZERO vertical jump when pressing Record!)
                    CameraTopBarView(
                        isRecordEngaged: isRecordEngaged,
                        frameRateLabel: settings.frameRate.label,
                        bitrateLabel: settings.bitratePreset.label,
                        antiFlicker50Hz: settings.antiFlicker50Hz,
                        activeShutterLabel: cameraManager.activeShutterLabel,
                        wbMode: settings.wbMode,
                        activeKelvinLabel: cameraManager.activeKelvinLabel,
                        showSettingsPanel: showSettingsPanel,
                        settingsPanelTab: settingsPanelTab,
                        recordingTimer: cameraManager.recordingTimer,
                        telemetry: cameraManager.telemetryModel,
                        audioMeter: cameraManager.audioMeter,
                        onTapExposure: { toggleSettingsTab(.exposure) },
                        onTapWhiteBalance: { toggleSettingsTab(.whiteBalance) },
                        onTapAudioPicker: {
                            cameraManager.refreshAvailableAudioInputs()
                            showAudioInputPicker = true
                        }
                    )
                    .frame(height: LevelHUDLayoutCalculator.Constants.topBarHeight)
                    .padding(.top, 4)
                    .padding(.horizontal, 12)

                    // Isolated Strong Alert Banner when External Mic (e.g. DJI Mic RX) has no audio fluctuation
                    ExternalMicNoSignalBannerView(meter: cameraManager.audioMeter)

                    // Lightweight Camera Failure / Runtime Error Banner (strictly shown ONLY on real failure/runtime error)
                    if cameraManager.permissionError == nil,
                       let cameraError = cameraManager.cameraErrorMessage,
                       !cameraError.isEmpty {
                        CameraRuntimeErrorBannerView(
                            message: cameraError,
                            onRetry: {
                                cameraManager.cameraErrorMessage = nil
                                cameraManager.start(with: settings, forcePrompt: true)
                            },
                            onDismiss: {
                                cameraManager.cameraErrorMessage = nil
                            }
                        )
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    // Startup Crash/Interruption Recovery Banner (standby only)
                    if !isRecordEngaged, let firstRecovery = cameraManager.pendingRecoveryClips.first {
                        PendingRecoveryBannerView(
                            clip: firstRecovery,
                            totalCount: cameraManager.pendingRecoveryClips.count,
                            isBusy: viewModel.isRecoveringClipID == firstRecovery.id,
                            onDiscard: {
                                guard viewModel.isRecoveringClipID != firstRecovery.id else { return }
                                cameraManager.discardPendingClip(firstRecovery)
                                viewModel.showToast("已清理中断残留片段", isError: false)
                            },
                            onRecover: {
                                viewModel.recoverPendingClip(
                                    firstRecovery,
                                    cameraManager: cameraManager,
                                    photoManager: photoManager
                                )
                            }
                        )
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    // Middle Preview & Teleprompter Area
                    // Keeps TeleprompterOverlayView mounted across lens switches & framing-hide so scroll position is never lost.
                    ZStack(alignment: .bottomTrailing) {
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
                            onTotalHeightChange: { height in
                                if abs(prompterTotalHeight - height) > 1.0 {
                                    prompterTotalHeight = height
                                }
                            }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .padding(.top, 6)
                        .opacity(isPrompterVisible ? 1 : 0)
                        .allowsHitTesting(isPrompterVisible)
                        .animation(.easeInOut(duration: 0.18), value: isPrompterVisible)

                        // Prominent thumb-zone toggle button (standby only, hidden during recording)
                        if showPrompterVisibilityTogglePill {
                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    isPrompterHiddenForFraming.toggle()
                                    if isPrompterHiddenForFraming {
                                        prompterRuntime.pauseAll()
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isPrompterHiddenForFraming ? "eye.fill" : "eye.slash.fill")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundColor(isPrompterHiddenForFraming ? .black : AppleNativeTheme.cameraYellow)
                                    Text(isPrompterHiddenForFraming ? "显示提词" : "隐藏提词")
                                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                                        .foregroundColor(isPrompterHiddenForFraming ? .black : .white)
                                }
                                .padding(.horizontal, 16)
                                .frame(height: 40)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(.ultraThinMaterial)
                                        .overlay(
                                            Capsule(style: .continuous)
                                                .fill(
                                                    isPrompterHiddenForFraming
                                                        ? AppleNativeTheme.cameraYellow
                                                        : Color.black.opacity(0.32)
                                                )
                                        )
                                )
                                .clipShape(Capsule(style: .continuous))
                                .overlay(
                                    Capsule(style: .continuous).strokeBorder(
                                        isPrompterHiddenForFraming
                                            ? LinearGradient(
                                                colors: [Color.white.opacity(0.5), AppleNativeTheme.cameraYellow.opacity(0.4)],
                                                startPoint: .topLeading,
                                                endPoint: .bottomTrailing
                                            )
                                            : AppleNativeTheme.warmGlassRim,
                                        lineWidth: 1.15
                                    )
                                )
                                .shadow(color: Color.black.opacity(0.36), radius: 10, x: 0, y: 3)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .padding(.trailing, 14)
                            .padding(.bottom, 10)
                            .transition(.opacity)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                    // Floating Toast Message (Apple Liquid Glass Capsule)
                    if let toastMessage = viewModel.toastMessage {
                        Text(toastMessage)
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundColor(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .liquidGlassCapsule(
                                tint: viewModel.toastIsError ? Color.red.opacity(0.62) : Color.black.opacity(0.42),
                                isHighlighted: viewModel.toastIsError,
                                highlightColor: .red
                            )
                            .padding(.bottom, 10)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

                    // Failed Photo Save Retry Banner
                    if !isRecordEngaged, let failed = viewModel.pendingFailedSave {
                        FailedSaveRetryBarView(
                            failed: failed,
                            isRetrying: viewModel.isRetryingSave,
                            onOpenSettings: { viewModel.openSystemSettings() },
                            onRetry: {
                                viewModel.retryFailedSave(
                                    cameraManager: cameraManager,
                                    photoManager: photoManager
                                )
                            }
                        )
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

                    // Bottom-Corner Telemetry Strip (Low-Frequency CameraTelemetryModel Only — ZERO 1Hz Redraws!)
                    BottomCornerTelemetryView(
                        telemetry: cameraManager.telemetryModel,
                        isRecording: isRecordEngaged,
                        showGrid: settings.showGrid,
                        safetyGuideMode: settings.safetyGuideMode,
                        onTapUnlockAEAF: {
                            cameraManager.unlockFocusAndExposure()
                            viewModel.showToast("已解除 AE/AF 锁定", isError: false)
                        },
                        onTapEV: { toggleSettingsTab(.exposure) },
                        onTapComposition: { toggleSettingsTab(.composition) }
                    )
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)

                    if showSettingsPanel && !isRecordEngaged {
                        CameraSettingsSheet(
                            settings: settings,
                            telemetry: cameraManager.telemetryModel,
                            selectedTab: $settingsPanelTab,
                            onLockCurrentWhiteBalance: {
                                cameraManager.lockCurrentWhiteBalance(into: settings)
                            },
                            onExportDiagnostics: {
                                try cameraManager.exportDiagnosticSummaryJSONFileURL()
                            },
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
                            LastClipReviewPillView(clip: clip) {
                                viewModel.presentingClip = clip
                            }
                            .padding(.horizontal, 14)
                            .padding(.bottom, 10)
                        }

                        // Physical Lens Switcher Capsule (dynamically shows real telephoto zoom factor)
                        if !isRecordEngaged && cameraManager.isSessionRunning {
                            LensSwitcherBarView(
                                availableLenses: cameraManager.availableLenses,
                                selectedLens: settings.selectedLens,
                                telemetry: cameraManager.telemetryModel,
                                onSelectLens: { lens in
                                    viewModel.switchToLens(
                                        lens,
                                        settings: settings,
                                        cameraManager: cameraManager,
                                        prompterRuntime: prompterRuntime,
                                        isRecordEngaged: isRecordEngaged
                                    )
                                }
                            )
                            .padding(.bottom, 12)
                        }

                        // Bottom Shutter & Recording Dock
                        BottomControlDockView(
                            isRecordEngaged: isRecordEngaged,
                            isStartingRecording: cameraManager.isStartingRecording,
                            isFrontLens: settings.selectedLens.isFront,
                            prompterRuntime: prompterRuntime,
                            voiceState: voiceFollowEngine.state,
                            onOpenScripts: { showScriptsSheet = true },
                            onSwitchToFront: {
                                viewModel.switchToLens(
                                    .front,
                                    settings: settings,
                                    cameraManager: cameraManager,
                                    prompterRuntime: prompterRuntime,
                                    isRecordEngaged: isRecordEngaged
                                )
                            },
                            onResetPrompterToTop: {
                                prompterRuntime.triggerResetToTop()
                                voiceFollowEngine.resetToTop()
                            },
                            onTapRecord: {
                                viewModel.handleRecordButtonTap(
                                    cameraManager: cameraManager,
                                    settings: settings,
                                    prompterRuntime: prompterRuntime,
                                    voiceFollowEngine: voiceFollowEngine
                                )
                            },
                            onOpenSettings: {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showSettingsPanel = true
                                }
                            },
                            onToggleUnifiedPause: {
                                viewModel.toggleUnifiedPrompterPause(
                                    prompterRuntime: prompterRuntime,
                                    voiceFollowEngine: voiceFollowEngine
                                )
                            }
                        )
                        .padding(.horizontal, 20)
                        .padding(.bottom, max(12, safeBottom > 0 ? 14 : 20))
                    }
                }

                // 3. Camera / Mic Permission Error Overlay
                if let error = cameraManager.permissionError {
                    PermissionErrorOverlayView(error: error) {
                        viewModel.openSystemSettings()
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            ScriptImportBus.shared.attach(store: scriptStore)
            hardwareSync.bind(settings: settings, cameraManager: cameraManager)
            viewModel.bindCallbacks(
                cameraManager: cameraManager,
                photoManager: photoManager,
                scriptStore: scriptStore,
                prompterRuntime: prompterRuntime,
                voiceFollowEngine: voiceFollowEngine
            )
            cameraManager.refreshDiagnostics()
            cameraManager.scanPendingRecoveryClips()
            levelMotionManager.start(isRecording: isRecordEngaged, enabled: settings.showSpiritLevel)
            viewModel.scheduleCameraStartup(cameraManager: cameraManager, settings: settings)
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
            viewModel.showToast("✓ \(result.summary)", isError: false)
        }
        .onReceive(ScriptImportBus.shared.$latestError.compactMap { $0 }) { errMsg in
            viewModel.showToast(errMsg, isError: true)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                cameraManager.handleEnterForeground(with: settings)
                if !cameraManager.isSessionRunning && viewModel.presentingClip == nil {
                    cameraManager.start(with: settings, forcePrompt: true)
                }
                levelMotionManager.start(isRecording: isRecordEngaged, enabled: settings.showSpiritLevel)
            } else if newPhase == .background {
                viewModel.cancelPendingTasks()
                prompterRuntime.pauseAll()
                voiceFollowEngine.setEnabled(false, script: scriptStore.activeScript)
                levelMotionManager.stop()
                scriptStore.flushPendingSaves()
                cameraManager.handleEnterBackground()
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            prompterRuntime.pauseAll()
            voiceFollowEngine.setEnabled(false, script: scriptStore.activeScript)
            levelMotionManager.stop()
            scriptStore.flushPendingSaves()
            viewModel.unbindCallbacks(
                cameraManager: cameraManager,
                scriptStore: scriptStore,
                photoManager: photoManager
            )
            hardwareSync.unbind()
            cameraManager.stop()
        }
        .sheet(isPresented: $showScriptsSheet) {
            ScriptListView(
                store: scriptStore,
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
                    viewModel.showToast("🎙 已切换拾音：\(label)", isError: false)
                },
                onRefresh: {
                    cameraManager.refreshAvailableAudioInputs()
                }
            )
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
        .fullScreenCover(item: $viewModel.presentingClip) { clip in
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
                onDelete: { await viewModel.performDeleteClip(clip, photoManager: photoManager) }
            )
        }
        .alert("未开启相册权限", isPresented: $viewModel.showPhotosDeniedAlert) {
            Button("去系统设置开启") { viewModel.openSystemSettings() }
            Button("稍后再说", role: .cancel) {}
        } message: {
            Text("录完视频将无法自动存入系统相册。建议前往「设置 → 原感提词 → 照片」开启完全访问，防止素材无法保存。")
        }
        .alert("相册权限受限，无法删除该视频", isPresented: $viewModel.showLimitedPhotosDeleteAlert) {
            Button("去系统设置修改") { viewModel.openSystemSettings() }
            Button("知道了", role: .cancel) {}
        } message: {
            Text("当前相册为「有限访问」权限，App 无权读取或删除刚刚保存的视频。请前往「设置 → 原感提词 → 照片」将权限改为「完全访问」。")
        }
        .alert("当前没有声音，录出来是无声视频", isPresented: $viewModel.showNoAudioWarningAlert) {
            Button("去设置开启") {
                prompterRuntime.isAutoScrolling = false
                viewModel.openSystemSettings()
            }
            Button("仍然录制") {
                viewModel.beginRecordingTake(
                    cameraManager: cameraManager,
                    settings: settings,
                    prompterRuntime: prompterRuntime,
                    voiceFollowEngine: voiceFollowEngine
                )
            }
            Button("取消", role: .cancel) {
                prompterRuntime.isAutoScrolling = false
            }
        } message: {
            Text("未检测到可用的麦克风音频输入（可能未开启麦克风权限）。建议前往「设置 → 原感提词」开启麦克风后再拍，避免录出无声素材。")
        }
        .alert("外接麦没有声音波动！", isPresented: $viewModel.showExternalMicNoSignalAlert) {
            Button("先去检查", role: .cancel) {
                prompterRuntime.isAutoScrolling = false
            }
            Button("仍然录制") {
                cameraManager.audioMeter.isNoSignalAlertDismissed = true
                viewModel.beginRecordingTake(
                    cameraManager: cameraManager,
                    settings: settings,
                    prompterRuntime: prompterRuntime,
                    voiceFollowEngine: voiceFollowEngine
                )
            }
        } message: {
            Text("检测到已连接「\(viewModel.externalMicNoSignalName)」，但电平持续无波动。请检查演员是否已佩戴麦克风、发射器是否开机或误触静音，避免录出无声素材。")
        }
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
}

// MARK: - Isolated Preview Surface (Subscribes to Low-Frequency CameraTelemetryModel Only — ZERO 1Hz updateUIView!)
private struct IsolatedPreviewSurfaceView: View {
    let cameraManager: CameraManager
    @ObservedObject var telemetry: CameraTelemetryModel
    @ObservedObject var settings: CameraSettings
    let isRecording: Bool
    let isInteractionDisabled: Bool
    let bottomExclusionHeight: CGFloat

    var body: some View {
        CameraPreviewView(
            session: cameraManager.session,
            isSessionRunning: cameraManager.isSessionRunning,
            isRecording: isRecording,
            isRearLens: !settings.selectedLens.isFront,
            isAEAFLocked: telemetry.isAEAFLocked,
            isEVAdjustDisabled: settings.antiFlicker50Hz && settings.lockISO,
            isInteractionDisabled: isInteractionDisabled,
            bottomExclusionHeight: bottomExclusionHeight,
            currentEVBias: settings.exposureBias,
            lensChangeToken: settings.selectedLens,
            onPreviewLayerReady: { layer in
                cameraManager.attachPreviewLayer(layer)
            },
            onTapToFocus: { devicePoint in
                if telemetry.isAEAFLocked {
                    cameraManager.unlockFocusAndExposure()
                }
                return cameraManager.focusAndExpose(at: devicePoint)
            },
            onLongPressToLock: { devicePoint in
                cameraManager.lockFocusAndExposure(at: devicePoint)
            },
            onAdjustEV: { ev in
                // Single source of truth: writing settings.exposureBias flows cleanly through
                // CameraHardwareSyncCoordinator (20ms throttle -> applyExposureBiasLive), eliminating duplicate hardware calls.
                settings.exposureBias = ev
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
