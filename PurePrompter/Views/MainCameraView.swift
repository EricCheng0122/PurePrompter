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
    @StateObject private var clipLibraryStore = ClipLibraryStore()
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
            let viewfinder = CameraViewfinderGeometry.compute(
                screenSize: screenProxy.size,
                safeTop: safeTop,
                safeBottom: safeBottom
            )
            let levelHUDInput = LevelHUDLayoutCalculator.Input(
                screenHeight: screenH,
                safeTop: safeTop,
                safeBottom: safeBottom,
                isPrompterVisible: isPrompterVisible,
                prompterOffsetY: CGFloat(settings.prompterOffsetY),
                prompterTotalHeight: prompterTotalHeight,
                isRecording: isRecordEngaged,
                hasLastClip: true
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
                hasLastClip: true,
                showSettingsPanel: showSettingsPanel
            )

            ZStack(alignment: .top) {
                Color.black.ignoresSafeArea()

                // 1. True 9:16 Recorded Viewfinder Stage (UI-01: Aligned cleanly below 28pt Liquid Glass top bar!)
                ZStack {
                    IsolatedPreviewSurfaceView(
                        cameraManager: cameraManager,
                        telemetry: cameraManager.telemetryModel,
                        settings: settings,
                        isRecording: isRecordEngaged,
                        isInteractionDisabled: showSettingsPanel,
                        bottomExclusionHeight: previewBottomExclusion
                    )

                    CompositionOverlayView(
                        showGrid: settings.showGrid,
                        safetyGuideMode: settings.safetyGuideMode
                    )

                    RecordingTallyBorderView(
                        isRecording: isRecordEngaged,
                        timer: cameraManager.recordingTimer,
                        cornerRadius: viewfinder.cornerRadius
                    )
                }
                .frame(width: viewfinder.width, height: viewfinder.height)
                .clipShape(RoundedRectangle(cornerRadius: viewfinder.cornerRadius, style: .continuous))
                .padding(.top, viewfinder.topOffset)
                .ignoresSafeArea()

                // 1.5 Isolated Pro Dual-Axis Electronic Spirit Level HUD (dynamically avoids real teleprompter height & bottom dock)
                CameraLevelHUDView(
                    hudModel: levelMotionManager.hudModel,
                    isRecording: isRecordEngaged,
                    isEnabled: settings.showSpiritLevel && cameraManager.isSessionRunning && !showSettingsPanel
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .offset(y: levelOffsetY)
                .animation(.easeInOut(duration: 0.2), value: levelOffsetY)
                .ignoresSafeArea()

                // 2. Main Interactive Overlay Stack
                VStack(spacing: 0) {
                    // Top Status Bar (Strict fixed 32pt container height — ZERO vertical jump when pressing Record!)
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
                    .padding(.horizontal, 10)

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
                                    photoManager: photoManager,
                                    clipLibraryStore: clipLibraryStore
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

                        // UI-07: Tap anywhere on the preview space above the Pro Settings Drawer to dismiss it immediately
                        if showSettingsPanel && !isRecordEngaged {
                            Color.black.opacity(0.001)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        showSettingsPanel = false
                                    }
                                }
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
                                    photoManager: photoManager,
                                    clipLibraryStore: clipLibraryStore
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
                        // UI-02 (Revisions #3 & #4): Strictly Symmetrical 126x42pt Twin Liquid Glass Wings!
                        // Left Wing = Media Library / Filmstrip Quick Review | Right Wing = Large Easy-to-Tap Hide/Show Teleprompter
                        if !isRecordEngaged {
                            HStack(alignment: .center) {
                                MediaLibraryWingButton(
                                    latestClip: photoManager.lastClip,
                                    isFreshHighlight: viewModel.isFreshClipHighlighted
                                ) {
                                    if let clip = photoManager.lastClip {
                                        viewModel.mediaHubLaunch = .player(initialClipID: clip.id, fallbackClip: clip)
                                    } else {
                                        viewModel.mediaHubLaunch = .grid(initialScope: .systemVideos)
                                    }
                                }

                                Spacer(minLength: 8)

                                if showPrompterVisibilityTogglePill {
                                    PrompterVisibilityWingButton(
                                        isPrompterHidden: isPrompterHiddenForFraming
                                    ) {
                                        viewModel.triggerStandbyHaptic(.light, isRecordEngaged: false)
                                        withAnimation(.easeInOut(duration: 0.18)) {
                                            isPrompterHiddenForFraming.toggle()
                                            if isPrompterHiddenForFraming {
                                                prompterRuntime.pauseAll()
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.bottom, 8)
                        }

                        // UI-02 (Revision #4 Swapped): Physical Lens Switcher Bar + Compact Remaining Storage Pill on the Right!
                        HStack(alignment: .center, spacing: 6) {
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
                            }

                            Spacer(minLength: 0)

                            RemainingStoragePillView(telemetry: cameraManager.telemetryModel)
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)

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
                clipLibraryStore: clipLibraryStore,
                settings: settings,
                prompterRuntime: prompterRuntime,
                voiceFollowEngine: voiceFollowEngine
            )
            cameraManager.refreshDiagnostics()
            cameraManager.scanPendingRecoveryClips()
            levelMotionManager.start(isRecording: isRecordEngaged, enabled: settings.showSpiritLevel)
            viewModel.scheduleCameraStartup(cameraManager: cameraManager, settings: settings)
            Task {
                await photoManager.hydrateLatestClipIfAuthorized(from: clipLibraryStore)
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
            viewModel.showToast("✓ \(result.summary)", isError: false)
        }
        .onReceive(ScriptImportBus.shared.$latestError.compactMap { $0 }) { errMsg in
            viewModel.showToast(errMsg, isError: true)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                // CODE-03: Single idempotent foreground entry — eliminates duplicate synchronous `cameraManager.start()` double flash
                if viewModel.mediaHubLaunch == nil && viewModel.presentingClip == nil {
                    cameraManager.handleEnterForeground(with: settings)
                }
                levelMotionManager.start(isRecording: isRecordEngaged, enabled: settings.showSpiritLevel)
            } else if newPhase == .background {
                viewModel.cancelPendingTasks()
                prompterRuntime.pauseAll()
                voiceFollowEngine.setEnabled(false, script: scriptStore.activeScript)
                levelMotionManager.stop()
                scriptStore.flushPendingSaves()
                clipLibraryStore.flushPendingSaves()
                cameraManager.handleEnterBackground()
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            prompterRuntime.pauseAll()
            voiceFollowEngine.setEnabled(false, script: scriptStore.activeScript)
            levelMotionManager.stop()
            scriptStore.flushPendingSaves()
            clipLibraryStore.flushPendingSaves()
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
        .fullScreenCover(item: $viewModel.mediaHubLaunch) { launchMode in
            HurricaneMediaHubView(
                launchMode: launchMode,
                photoManager: photoManager,
                clipStore: clipLibraryStore,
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
                onOpenSystemSettings: {
                    viewModel.openSystemSettings()
                },
                onShowLimitedDeleteAlert: {
                    viewModel.showLimitedPhotosDeleteAlert = true
                }
            )
        }
        .fullScreenCover(item: $viewModel.presentingClip) { clip in
            LastClipPlayerView(
                clip: clip,
                scriptTitle: scriptStore.activeScript?.title,
                fetchAsset: { await photoManager.fetchAVAsset(for: clip) },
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
                onDelete: { await viewModel.performDeleteClip(clip, photoManager: photoManager, clipLibraryStore: clipLibraryStore) }
            )
        }
        .alert("未开启相册权限", isPresented: $viewModel.showPhotosDeniedAlert) {
            Button("去系统设置开启") { viewModel.openSystemSettings() }
            Button("稍后再说", role: .cancel) {}
        } message: {
            Text("录完视频将无法自动存入系统相册。建议前往「设置 → 原感相机 → 照片」开启完全访问，防止素材无法保存。")
        }
        .alert("相册权限受限，无法删除该视频", isPresented: $viewModel.showLimitedPhotosDeleteAlert) {
            Button("去系统设置修改") { viewModel.openSystemSettings() }
            Button("知道了", role: .cancel) {}
        } message: {
            Text("当前相册为「有限访问」权限，App 无权读取或删除该视频。请前往「设置 → 原感相机 → 照片」将权限改为「完全访问」。")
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
            Text("未检测到可用的麦克风音频输入（可能未开启麦克风权限）。建议前往「设置 → 原感相机」开启麦克风后再拍，避免录出无声素材。")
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
