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
        static let sideButtonWidth: CGFloat = 68
        static let sideButtonHeight: CGFloat = 58
        static let sideButtonCornerRadius: CGFloat = 14
        static let recordHitTargetSize: CGFloat = 92
        static let recordOuterRingSize: CGFloat = 80
        static let recordInnerCircleSize: CGFloat = 64
        static let recordStopSquareSize: CGFloat = 34
    }

    var body: some View {
        HStack(alignment: .center) {
            // Left Button
            if !isRecordEngaged {
                if isFrontLens {
                    Button(action: onOpenScripts) {
                        VStack(spacing: 4) {
                            Image(systemName: "text.book.closed.fill")
                                .font(.system(size: 22))
                            Text("脚本")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(width: Constants.sideButtonWidth, height: Constants.sideButtonHeight)
                        .background(Color.black.opacity(0.55))
                        .clipShape(RoundedRectangle(cornerRadius: Constants.sideButtonCornerRadius))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button(action: onSwitchToFront) {
                        VStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.2.circlepath.camera.fill")
                                .font(.system(size: 20))
                            Text("回前置")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(width: Constants.sideButtonWidth, height: Constants.sideButtonHeight)
                        .background(Color.black.opacity(0.55))
                        .clipShape(RoundedRectangle(cornerRadius: Constants.sideButtonCornerRadius))
                    }
                    .buttonStyle(.plain)
                }
            } else if isFrontLens {
                // Recording Pure State Left: Manual Reset-to-Top (only resets when actor intentionally taps)
                Button(action: onResetPrompterToTop) {
                    VStack(spacing: 4) {
                        Image(systemName: "arrow.up.to.line")
                            .font(.system(size: 20, weight: .bold))
                        Text("词回顶")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .frame(width: Constants.sideButtonWidth, height: Constants.sideButtonHeight)
                    .background(Color.black.opacity(0.62))
                    .clipShape(RoundedRectangle(cornerRadius: Constants.sideButtonCornerRadius))
                    .overlay(
                        RoundedRectangle(cornerRadius: Constants.sideButtonCornerRadius)
                            .stroke(Color.white.opacity(0.18), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            } else {
                Color.clear.frame(width: Constants.sideButtonWidth, height: Constants.sideButtonHeight)
            }

            Spacer()

            // Center Big Record / Stop Button (Zero countdown — instant response + generous 92x92 hit area!)
            Button(action: onTapRecord) {
                ZStack {
                    Circle()
                        .stroke(Color.white, lineWidth: 4.5)
                        .frame(width: Constants.recordOuterRingSize, height: Constants.recordOuterRingSize)

                    if isRecordEngaged {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.red)
                            .frame(width: Constants.recordStopSquareSize, height: Constants.recordStopSquareSize)
                            .opacity(isStartingRecording ? 0.72 : 1.0)
                    } else {
                        Circle()
                            .fill(Color.red)
                            .frame(width: Constants.recordInnerCircleSize, height: Constants.recordInnerCircleSize)
                    }
                }
                .frame(width: Constants.recordHitTargetSize, height: Constants.recordHitTargetSize)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isStartingRecording)

            Spacer()

            // Right Button
            if !isRecordEngaged {
                Button(action: onOpenSettings) {
                    VStack(spacing: 4) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 22))
                        Text("参数")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .frame(width: Constants.sideButtonWidth, height: Constants.sideButtonHeight)
                    .background(Color.black.opacity(0.55))
                    .clipShape(RoundedRectangle(cornerRadius: Constants.sideButtonCornerRadius))
                }
                .buttonStyle(.plain)
            } else if isFrontLens {
                RecordingUnifiedPauseButton(
                    runtimeState: prompterRuntime,
                    voiceState: voiceState,
                    onTogglePause: onToggleUnifiedPause
                )
            } else {
                Color.clear.frame(width: Constants.sideButtonWidth, height: Constants.sideButtonHeight)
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
