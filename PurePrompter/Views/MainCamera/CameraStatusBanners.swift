import SwiftUI

// MARK: - Isolated Bottom-Corner Telemetry Strip (Subscribes to Low-Frequency CameraTelemetryModel Only — ZERO 1Hz Redraws!)
struct BottomCornerTelemetryView: View {
    @ObservedObject var telemetry: CameraTelemetryModel
    let isRecording: Bool
    let showGrid: Bool
    let safetyGuideMode: SafetyGuideMode
    let onTapUnlockAEAF: () -> Void
    let onTapEV: () -> Void
    let onTapComposition: () -> Void

    private var hasLeftBadges: Bool {
        if telemetry.isAEAFLocked || telemetry.isThermalWarning {
            return true
        }
        if !isRecording && (abs(telemetry.currentEVOffset) >= 0.05 || safetyGuideMode != .none || showGrid) {
            return true
        }
        return false
    }

    var body: some View {
        if hasLeftBadges || telemetry.hasStorageEstimate {
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    if telemetry.isAEAFLocked {
                        if isRecording {
                            aeafBadgeLabel
                        } else {
                            Button(action: onTapUnlockAEAF) {
                                aeafBadgeLabel
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    if !isRecording && abs(telemetry.currentEVOffset) >= 0.05 {
                        Button(action: onTapEV) {
                            Text(String(format: "EV%+.1f", telemetry.currentEVOffset))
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

                    if telemetry.isThermalWarning {
                        HStack(spacing: 3) {
                            Image(systemName: "thermometer.high")
                                .font(.system(size: 10, weight: .bold))
                            Text(telemetry.thermalState == .critical ? "严重过热" : "机身偏热")
                                .font(.system(size: 10, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(telemetry.thermalState == .critical ? Color.red.opacity(0.9) : Color.orange.opacity(0.85))
                        .clipShape(Capsule())
                        .allowsHitTesting(false)
                    }
                }

                Spacer(minLength: 4)

                // Bottom-Right: Always-Visible Remaining Recording Time (both standby and recording; zero battery icon)
                if telemetry.hasStorageEstimate {
                    HStack(spacing: 3.5) {
                        Image(systemName: "internaldrive")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(TimecodeFormatter.formatRemainingMinutes(telemetry.remainingMinutes))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    }
                    .foregroundColor(telemetry.isLowStorage ? .orange : .white.opacity(0.9))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(telemetry.isLowStorage ? Color.orange.opacity(0.24) : Color.black.opacity(0.54))
                    .clipShape(Capsule())
                    .overlay(
                        Capsule().stroke(
                            telemetry.isLowStorage ? Color.orange.opacity(0.75) : Color.white.opacity(0.16),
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
}

// MARK: - Isolated Dynamic Physical Lens Switcher Bar
struct LensSwitcherBarView: View {
    let availableLenses: [CameraLensOption]
    let selectedLens: CameraLensOption
    @ObservedObject var telemetry: CameraTelemetryModel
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
                        Text(lens.shortLabel(telephotoZoomDisplay: telemetry.telephotoZoomDisplay))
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

// MARK: - Pending Crash Recovery Banner
struct PendingRecoveryBannerView: View {
    let clip: PendingRecoveryClip
    let totalCount: Int
    let isBusy: Bool
    let onDiscard: () -> Void
    let onRecover: () -> Void

    var body: some View {
        HStack(spacing: 8) {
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

            Button(action: onDiscard) {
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

            Button(action: onRecover) {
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
}

// MARK: - Failed Save Retry Bar
struct FailedSaveRetryBarView: View {
    let failed: PendingFailedSave
    let isRetrying: Bool
    let onOpenSettings: () -> Void
    let onRetry: () -> Void

    var body: some View {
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

            Button(action: onOpenSettings) {
                Text("去设置")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .frame(height: 36)
                    .background(Color.white.opacity(0.2))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            Button(action: onRetry) {
                Text(isRetrying ? "保存中..." : "重试保存")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(Color.yellow)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .disabled(isRetrying)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.red.opacity(0.88))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.25), lineWidth: 1))
    }
}

// MARK: - Camera Startup Diagnostics Card
struct CameraStartupDiagnosticsCardView: View {
    let startupStatusText: String?
    let selectedLens: CameraLensOption
    @ObservedObject var telemetry: CameraTelemetryModel
    let videoAuthSummary: String
    let audioAuthSummary: String
    let detectedCameraSummary: String
    let onAuthorizeAndStart: () -> Void
    let onStartDirectly: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Text(startupStatusText ?? "\(selectedLens.statusTag(telephotoZoomDisplay: telemetry.telephotoZoomDisplay))相机待启动")
                .font(.subheadline.bold())
                .foregroundColor(.yellow)

            VStack(alignment: .leading, spacing: 4) {
                Text("相机权限：\(videoAuthSummary)　麦克风：\(audioAuthSummary)")
                Text("当前镜头：\(detectedCameraSummary)")
            }
            .font(.caption.monospaced())
            .foregroundColor(.white.opacity(0.85))

            HStack(spacing: 10) {
                Button(action: onAuthorizeAndStart) {
                    Text("授权并开启相机")
                        .font(.subheadline.bold())
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(Color.yellow)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }

                Button(action: onStartDirectly) {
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
}

// MARK: - Permission Error Overlay
struct PermissionErrorOverlayView: View {
    let error: String
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill")
                .font(.system(size: 42))
                .foregroundColor(.yellow)
            Text(error)
                .font(.headline)
                .multilineTextAlignment(.center)
                .foregroundColor(.white)
            Button("前往系统设置", action: onOpenSettings)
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

// MARK: - Safe Quick Review Last Clip Pill
struct LastClipReviewPillView: View {
    let clip: RecordedClipInfo
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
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
                    Text("已存相册 · 点击精准复盘 / 删废片")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    Text("刚拍时长 \(TimecodeFormatter.formatClipDuration(clip.duration))")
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
}
