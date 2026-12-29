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
        if hasLeftBadges {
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
                                .foregroundColor(AppleNativeTheme.cameraYellow)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .liquidGlassCapsule(
                                    isHighlighted: true,
                                    highlightColor: AppleNativeTheme.cameraYellow
                                )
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
                            .foregroundColor(.white.opacity(0.92))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .liquidGlassCapsule()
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
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(telemetry.thermalState == .critical ? Color.red.opacity(0.9) : Color.orange.opacity(0.85))
                        .clipShape(Capsule())
                        .allowsHitTesting(false)
                    }
                }

                Spacer(minLength: 4)
            }
        }
    }

    private var aeafBadgeLabel: some View {
        HStack(spacing: 3) {
            Image(systemName: "lock.fill")
                .font(.system(size: 9, weight: .bold))
            Text(isRecording ? "AE/AF锁" : "AE/AF锁 ×")
                .font(.system(size: 10, weight: .heavy))
        }
        .foregroundColor(.black)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(AppleNativeTheme.cameraYellow)
        .clipShape(Capsule())
    }
}

// MARK: - Isolated Compact Remaining Storage Pill (Swapped down next to Lens Switcher Bar per UI-02!)
struct RemainingStoragePillView: View {
    @ObservedObject var telemetry: CameraTelemetryModel

    var body: some View {
        if telemetry.hasStorageEstimate {
            HStack(spacing: 4) {
                Image(systemName: "internaldrive")
                    .font(.system(size: 9.5, weight: .semibold))
                    .opacity(0.82)
                Text(TimecodeFormatter.formatRemainingMinutes(telemetry.remainingMinutes))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
            }
            .foregroundColor(telemetry.isLowStorage ? .orange : .white.opacity(0.88))
            .padding(.horizontal, 9)
            .frame(height: 36)
            .liquidGlassCapsule(
                tint: telemetry.isLowStorage ? Color.orange.opacity(0.24) : Color.black.opacity(0.26),
                isHighlighted: telemetry.isLowStorage,
                highlightColor: .orange
            )
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Isolated Dynamic Physical Lens Switcher Bar (Apple Camera Circular Focal Dots on Liquid Glass Track)
struct LensSwitcherBarView: View {
    let availableLenses: [CameraLensOption]
    let selectedLens: CameraLensOption
    @ObservedObject var telemetry: CameraTelemetryModel
    let onSelectLens: (CameraLensOption) -> Void

    var body: some View {
        HStack(spacing: 5) {
            ForEach(availableLenses) { lens in
                let isSelected = (selectedLens == lens)
                Button {
                    onSelectLens(lens)
                } label: {
                    if lens.isFront {
                        HStack(spacing: 3) {
                            Image(systemName: "person.crop.circle")
                                .font(.system(size: 12, weight: .semibold))
                            Text("前置")
                                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(
                            Capsule(style: .continuous)
                                .fill(isSelected ? Color.black.opacity(0.55) : Color.clear)
                        )
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(isSelected ? AppleNativeTheme.cameraYellow.opacity(0.75) : Color.clear, lineWidth: 1)
                        )
                        .foregroundColor(isSelected ? AppleNativeTheme.cameraYellow : .white.opacity(0.9))
                    } else {
                        let badgeText = isSelected
                            ? lens.activeZoomBadgeLabel(
                                deviceZoomFactor: telemetry.currentDeviceZoomFactor,
                                telephotoZoomDisplay: telemetry.telephotoZoomDisplay,
                                telephotoBaseFactor: telemetry.telephotoBaseFactor
                            )
                            : lens.shortLabel(telephotoZoomDisplay: telemetry.telephotoZoomDisplay)
                        Text(badgeText)
                            .font(.system(size: isSelected ? 12 : 10.5, weight: isSelected ? .heavy : .semibold, design: .rounded))
                            .monospacedDigit()
                            .lineLimit(1)
                            .padding(.horizontal, isSelected ? 5 : 0)
                            .frame(minWidth: isSelected ? 34 : 28, minHeight: isSelected ? 34 : 28)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(isSelected ? Color.black.opacity(0.65) : Color.black.opacity(0.24))
                            )
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(
                                        isSelected ? AppleNativeTheme.cameraYellow.opacity(0.85) : Color.white.opacity(0.12),
                                        lineWidth: isSelected ? 1.15 : 0.6
                                    )
                            )
                            .foregroundColor(isSelected ? AppleNativeTheme.cameraYellow : .white.opacity(0.92))
                    }
                }
                .buttonStyle(.plain)
                .animation(.spring(response: 0.24, dampingFraction: 0.8), value: isSelected)

                if lens.isFront && availableLenses.count > 1 {
                    Rectangle()
                        .fill(Color.white.opacity(0.22))
                        .frame(width: 0.8, height: 16)
                        .padding(.horizontal, 2)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .liquidGlassCapsule(tint: Color.black.opacity(0.26))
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

// MARK: - Lightweight Camera Startup / Runtime Error Banner (Shown ONLY on genuine failure; never a startup diagnostics card)
struct CameraRuntimeErrorBannerView: View {
    let message: String
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(.yellow)

            Text(message)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(2)

            Spacer(minLength: 4)

            Button(action: onRetry) {
                Text("重试")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(Color.yellow)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white.opacity(0.85))
                    .frame(width: 26, height: 26)
                    .background(Color.white.opacity(0.16))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.84))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.white.opacity(0.24), lineWidth: 1)
        )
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

// MARK: - Symmetrical Left Wing: Media Library / Latest Clip Capsule (126x42pt — Pairs 1:1 with Right Hide-Prompter Wing!)
struct MediaLibraryWingButton: View {
    let latestClip: RecordedClipInfo?
    let isFreshHighlight: Bool
    let onTap: () -> Void

    private static let opticalGreen = Color(red: 48.0 / 255.0, green: 209.0 / 255.0, blue: 88.0 / 255.0)
    static let wingWidth: CGFloat = 126
    static let wingHeight: CGFloat = 42

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                ZStack {
                    if let thumb = latestClip?.thumbnail {
                        Image(uiImage: thumb)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Color.white.opacity(0.14)
                        Image(systemName: "film.stack")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(AppleNativeTheme.cameraYellow)
                    }
                }
                .frame(width: 34, height: 34)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.8))

                VStack(alignment: .leading, spacing: 1) {
                    Text(isFreshHighlight ? "刚存相册" : "成片库")
                        .font(.system(size: 12.5, weight: .bold, design: .rounded))
                        .foregroundColor(isFreshHighlight ? AppleNativeTheme.cameraYellow : .white)
                        .lineLimit(1)

                    if let clip = latestClip {
                        Text("\(GalleryDurationFormatter.formatCompact(clip.duration)) ›")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundColor(Self.opticalGreen)
                            .lineLimit(1)
                    } else {
                        Text("浏览 ›")
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundColor(.white.opacity(0.7))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.leading, 4)
            .padding(.trailing, 10)
            .frame(width: Self.wingWidth, height: Self.wingHeight)
            .liquidGlassCapsule(
                tint: Color.black.opacity(0.30),
                isHighlighted: isFreshHighlight,
                highlightColor: AppleNativeTheme.cameraYellow
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Symmetrical Right Wing: Large Easy-to-Tap Hide/Show Teleprompter Capsule (126x42pt — Pairs 1:1 with Left Wing!)
struct PrompterVisibilityWingButton: View {
    let isPrompterHidden: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 6) {
                Image(systemName: isPrompterHidden ? "eye.fill" : "eye.slash.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(AppleNativeTheme.cameraYellow)
                Text(isPrompterHidden ? "显示提词" : "隐藏提词")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundColor(isPrompterHidden ? AppleNativeTheme.cameraYellow : .white)
                    .lineLimit(1)
            }
            .frame(
                width: MediaLibraryWingButton.wingWidth,
                height: MediaLibraryWingButton.wingHeight
            )
            .liquidGlassCapsule(
                tint: Color.black.opacity(0.30),
                isHighlighted: isPrompterHidden,
                highlightColor: AppleNativeTheme.cameraYellow
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
