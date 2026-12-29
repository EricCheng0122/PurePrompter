import SwiftUI

// MARK: - Bottom Main Shutter Dock (Preserves 92x92 Record Button Hit Area — Iron Rule #11)
struct BottomControlDockView: View {
    let isRecordEngaged: Bool
    let isStartingRecording: Bool
    let isFrontLens: Bool
    let prompterRuntime: PrompterRuntimeState
    let voiceState: VoiceFollowState
    let onOpenScripts: () -> Void
    let onSwitchToFront: () -> Void
    let onResetPrompterToTop: () -> Void
    let onTapRecord: () -> Void
    let onOpenSettings: () -> Void
    let onToggleUnifiedPause: () -> Void

    private enum Constants {
        static let sideCircleSize: CGFloat = 54
        static let sideHitSize: CGFloat = 66
        static let recordHitTargetSize: CGFloat = 92
        static let recordOuterRingSize: CGFloat = 78
        static let recordInnerCircleSize: CGFloat = 64
        static let recordStopSquareSize: CGFloat = 30
    }

    var body: some View {
        HStack(alignment: .center) {
            // Left Native Circular Liquid Glass Button
            if !isRecordEngaged {
                if isFrontLens {
                    Button(action: onOpenScripts) {
                        VStack(spacing: 2) {
                            Image(systemName: "text.book.closed.fill")
                                .font(.system(size: 19, weight: .semibold))
                            Text("脚本")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(width: Constants.sideCircleSize, height: Constants.sideCircleSize)
                        .liquidGlassCircle()
                        .frame(width: Constants.sideHitSize, height: Constants.sideHitSize)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button(action: onSwitchToFront) {
                        VStack(spacing: 2) {
                            Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
                                .font(.system(size: 18, weight: .semibold))
                            Text("前置")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(width: Constants.sideCircleSize, height: Constants.sideCircleSize)
                        .liquidGlassCircle()
                        .frame(width: Constants.sideHitSize, height: Constants.sideHitSize)
                        .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                }
            } else if isFrontLens {
                // Recording Pure State Left: Manual Reset-to-Top (only resets when actor intentionally taps)
                Button(action: onResetPrompterToTop) {
                    VStack(spacing: 2) {
                        Image(systemName: "arrow.up.to.line")
                            .font(.system(size: 18, weight: .bold))
                        Text("回顶")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .frame(width: Constants.sideCircleSize, height: Constants.sideCircleSize)
                    .liquidGlassCircle(tint: Color.black.opacity(0.42))
                    .frame(width: Constants.sideHitSize, height: Constants.sideHitSize)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
            } else {
                Color.clear.frame(width: Constants.sideHitSize, height: Constants.sideHitSize)
            }

            Spacer()

            // Center Apple Camera Signature Shutter Button (Zero countdown — instant response + generous 92x92 hit area!)
            Button(action: onTapRecord) {
                ZStack {
                    Circle()
                        .stroke(Color.white.opacity(0.95), lineWidth: 4.0)
                        .frame(width: Constants.recordOuterRingSize, height: Constants.recordOuterRingSize)
                        .shadow(color: Color.black.opacity(0.35), radius: 6, x: 0, y: 2)

                    if isRecordEngaged {
                        RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                            .fill(Color(red: 1.0, green: 59.0 / 255.0, blue: 48.0 / 255.0))
                            .frame(width: Constants.recordStopSquareSize, height: Constants.recordStopSquareSize)
                            .opacity(isStartingRecording ? 0.72 : 1.0)
                            .transition(.scale(scale: 0.85).combined(with: .opacity))
                    } else {
                        Circle()
                            .fill(Color(red: 1.0, green: 59.0 / 255.0, blue: 48.0 / 255.0))
                            .frame(width: Constants.recordInnerCircleSize, height: Constants.recordInnerCircleSize)
                            .transition(.scale(scale: 0.92).combined(with: .opacity))
                    }
                }
                .animation(.spring(response: 0.24, dampingFraction: 0.78), value: isRecordEngaged)
                .frame(width: Constants.recordHitTargetSize, height: Constants.recordHitTargetSize)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isStartingRecording)

            Spacer()

            // Right Native Circular Liquid Glass Button
            if !isRecordEngaged {
                Button(action: onOpenSettings) {
                    VStack(spacing: 2) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 19, weight: .semibold))
                        Text("参数")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .frame(width: Constants.sideCircleSize, height: Constants.sideCircleSize)
                    .liquidGlassCircle()
                    .frame(width: Constants.sideHitSize, height: Constants.sideHitSize)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
            } else if isFrontLens {
                RecordingUnifiedPauseButton(
                    runtimeState: prompterRuntime,
                    voiceState: voiceState,
                    onTogglePause: onToggleUnifiedPause
                )
            } else {
                Color.clear.frame(width: Constants.sideHitSize, height: Constants.sideHitSize)
            }
        }
    }
}

// MARK: - Isolated Recording Unified Pause/Resume Button (Controls Voice Follow OR Auto-Scroll!)
struct RecordingUnifiedPauseButton: View {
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
            VStack(spacing: 2) {
                Image(systemName: isPausedNow ? "play.fill" : "pause.fill")
                    .font(.system(size: 18, weight: .bold))
                Text(isPausedNow ? "继续" : "暂停")
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundColor(isPausedNow ? .black : .white)
            .frame(width: 54, height: 54)
            .liquidGlassCircle(
                tint: Color.black.opacity(0.42),
                isHighlighted: isPausedNow,
                highlightColor: AppleNativeTheme.cameraYellow
            )
            .frame(width: 66, height: 66)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}
