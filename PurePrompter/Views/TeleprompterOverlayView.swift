import SwiftUI
import UIKit

/// Smooth 60/120Hz CADisplayLink-driven teleprompter text view with full-area finger scrubbing.
struct SmoothPrompterTextView: UIViewRepresentable {
    let script: ScriptItem?
    let fontSize: Double
    let lineSpacing: Double
    let highlightHook: Bool
    let isAutoScrolling: Bool
    let isVoiceFollowing: Bool
    let voiceTargetUTF16Offset: Int
    let voiceMatchTokenVersion: Int
    let scrollSpeed: Double // 1.0 ... 10.0 in 0.1 steps
    let resetToken: Int
    let onManualScrollToUTF16Offset: ((Int) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.backgroundColor = .clear
        textView.isEditable = false
        textView.isSelectable = false
        textView.showsVerticalScrollIndicator = true
        textView.indicatorStyle = .white
        textView.alwaysBounceVertical = true
        textView.textContainerInset = UIEdgeInsets(top: 18, left: 16, bottom: 180, right: 16)
        textView.textContainer.lineFragmentPadding = 0
        textView.delegate = context.coordinator

        context.coordinator.attach(textView: textView)
        return textView
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        let coordinator = context.coordinator

        // Rebuild attributed text only when content or typography changed (prevents jumping during scroll)
        let styleKey = "\(script?.id.uuidString ?? "none")|\(script?.content ?? "")|\(fontSize)|\(lineSpacing)|\(highlightHook)"
        if coordinator.lastStyleKey != styleKey {
            coordinator.lastStyleKey = styleKey
            let previousOffset = uiView.contentOffset
            uiView.attributedText = buildAttributedText()
            // Preserve position if only style changed on the same script; reset if script changed
            if coordinator.lastScriptID != script?.id {
                coordinator.lastScriptID = script?.id
                uiView.setContentOffset(.zero, animated: false)
            } else {
                uiView.setContentOffset(previousOffset, animated: false)
            }
        }

        if coordinator.lastResetToken != resetToken {
            coordinator.lastResetToken = resetToken
            coordinator.voiceTargetOffsetY = nil
            uiView.setContentOffset(.zero, animated: true)
        }

        // Update bottom inset dynamically based on visible height so last line can reach top reading guide
        let desiredBottomInset = max(140, uiView.bounds.height * 0.72)
        if abs(uiView.textContainerInset.bottom - desiredBottomInset) > 10 {
            uiView.textContainerInset.bottom = desiredBottomInset
        }

        coordinator.scrollSpeed = scrollSpeed
        coordinator.fontSize = fontSize
        coordinator.lineSpacing = lineSpacing
        coordinator.onManualScrollToUTF16Offset = onManualScrollToUTF16Offset

        if isVoiceFollowing && coordinator.lastVoiceMatchVersion != voiceMatchTokenVersion {
            coordinator.lastVoiceMatchVersion = voiceMatchTokenVersion
            coordinator.updateVoiceTargetY(forUTF16Offset: voiceTargetUTF16Offset, in: uiView)
        }
        if !isVoiceFollowing {
            coordinator.voiceTargetOffsetY = nil
        }

        coordinator.setScrollMode(autoScroll: isAutoScrolling, voiceFollow: isVoiceFollowing)
    }

    static func dismantleUIView(_ uiView: UITextView, coordinator: Coordinator) {
        coordinator.stopDisplayLink()
    }

    private func buildAttributedText() -> NSAttributedString {
        guard let script, !script.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let p = NSMutableParagraphStyle()
            p.alignment = .center
            return NSAttributedString(
                string: "点击左下角「脚本」粘贴或新建口播台词",
                attributes: [
                    .font: UIFont.systemFont(ofSize: 20, weight: .medium),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.75),
                    .paragraphStyle: p
                ]
            )
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = CGFloat(lineSpacing)
        paragraph.paragraphSpacing = CGFloat(lineSpacing * 0.8)

        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.85)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = CGSize(width: 0, height: 1)

        let result = NSMutableAttributedString()
        let parts = script.hookAndBody

        if highlightHook && !parts.hook.isEmpty {
            let hookAttr: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: CGFloat(fontSize), weight: .bold),
                .foregroundColor: UIColor(red: 1.0, green: 0.86, blue: 0.15, alpha: 1.0),
                .paragraphStyle: paragraph,
                .shadow: shadow
            ]
            result.append(NSAttributedString(string: parts.hook, attributes: hookAttr))

            if !parts.body.isEmpty {
                let bodyAttr: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: CGFloat(fontSize), weight: .semibold),
                    .foregroundColor: UIColor.white,
                    .paragraphStyle: paragraph,
                    .shadow: shadow
                ]
                result.append(NSAttributedString(string: parts.body, attributes: bodyAttr))
            }
        } else {
            let fullAttr: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: CGFloat(fontSize), weight: .semibold),
                .foregroundColor: UIColor.white,
                .paragraphStyle: paragraph,
                .shadow: shadow
            ]
            result.append(NSAttributedString(string: script.content, attributes: fullAttr))
        }

        return result
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        weak var textView: UITextView?
        private var displayLink: CADisplayLink?
        private var lastTimestamp: CFTimeInterval = 0
        private var isUserDragging = false
        private var shouldAutoScroll = false
        private var isVoiceFollowing = false
        var voiceTargetOffsetY: CGFloat?

        var scrollSpeed: Double = 3.5
        var fontSize: Double = 28.0
        var lineSpacing: Double = 10.0
        var lastStyleKey: String = ""
        var lastScriptID: UUID?
        var lastResetToken: Int = 0
        var lastVoiceMatchVersion: Int = 0
        var onManualScrollToUTF16Offset: ((Int) -> Void)?

        deinit {
            stopDisplayLink()
        }

        func attach(textView: UITextView) {
            self.textView = textView
        }

        func setScrollMode(autoScroll: Bool, voiceFollow: Bool) {
            shouldAutoScroll = autoScroll && !voiceFollow
            isVoiceFollowing = voiceFollow
            if shouldAutoScroll || isVoiceFollowing {
                startDisplayLinkIfNeeded()
            } else {
                stopDisplayLink()
            }
        }

        private var approxLineHeight: CGFloat {
            CGFloat(fontSize) * 1.28 + CGFloat(lineSpacing)
        }

        func updateVoiceTargetY(forUTF16Offset utf16Offset: Int, in tv: UITextView) {
            let totalUTF16 = tv.attributedText?.length ?? 0
            guard totalUTF16 > 0 else { return }
            let clamped = min(max(utf16Offset, 0), max(0, totalUTF16 - 1))
            guard let pos = tv.position(from: tv.beginningOfDocument, offset: clamped) else { return }
            let caretRect = tv.caretRect(for: pos)
            guard caretRect.origin.y.isFinite else { return }
            let maxOffsetY = max(0, tv.contentSize.height - tv.bounds.height)
            // Keep 1 full line of "just-read" safety buffer visible at Line 1 by aligning spoken line to Line 2!
            let desiredY = min(max(caretRect.origin.y - 18.0 - approxLineHeight, 0), maxOffsetY)
            voiceTargetOffsetY = desiredY
        }

        private func startDisplayLinkIfNeeded() {
            guard displayLink == nil else { return }
            lastTimestamp = 0
            let link = CADisplayLink(target: self, selector: #selector(handleTick(_:)))
            // Cap prompter scrolling to 60Hz on ProMotion displays to reduce heat & battery drain
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        func stopDisplayLink() {
            displayLink?.invalidate()
            displayLink = nil
            lastTimestamp = 0
        }

        @objc private func handleTick(_ link: CADisplayLink) {
            guard !isUserDragging, let tv = textView else {
                lastTimestamp = link.timestamp
                return
            }

            if lastTimestamp == 0 {
                lastTimestamp = link.timestamp
                return
            }

            let dt = min(link.timestamp - lastTimestamp, 0.05)
            lastTimestamp = link.timestamp

            let maxOffsetY = max(0, tv.contentSize.height - tv.bounds.height)

            if isVoiceFollowing {
                guard let targetY = voiceTargetOffsetY else { return }
                let clampedTarget = min(max(targetY, 0), maxOffsetY)
                let currentY = tv.contentOffset.y
                let diff = clampedTarget - currentY
                if abs(diff) > 0.5 {
                    // Gentle cinema easing so newly finished lines glide away smoothly instead of snapping
                    let alpha = min(1.0, CGFloat(dt * 5.2))
                    let nextY = currentY + diff * alpha
                    tv.contentOffset = CGPoint(x: tv.contentOffset.x, y: nextY)
                }
                return
            }

            guard shouldAutoScroll else { return }

            // Smooth fine-grained speed curve (1.0 ... 10.0) scaled gently with font size
            let fontScale = max(0.75, fontSize / 28.0)
            let pointsPerSecond = scrollSpeed * 14.5 * fontScale

            if tv.contentOffset.y < maxOffsetY {
                let nextY = min(tv.contentOffset.y + CGFloat(pointsPerSecond * dt), maxOffsetY)
                tv.contentOffset = CGPoint(x: tv.contentOffset.x, y: nextY)
            }
        }

        // Allow direct finger scrubbing anywhere inside the teleprompter text without fighting auto-scroll
        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            isUserDragging = true
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                isUserDragging = false
                lastTimestamp = 0
                syncVoiceCursorToVisibleTop()
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            isUserDragging = false
            lastTimestamp = 0
            syncVoiceCursorToVisibleTop()
        }

        private func syncVoiceCursorToVisibleTop() {
            guard isVoiceFollowing, let tv = textView else { return }
            let guidePoint = CGPoint(x: 24, y: max(0, tv.contentOffset.y + 24 + approxLineHeight))
            if let pos = tv.closestPosition(to: guidePoint) {
                let offset = tv.offset(from: tv.beginningOfDocument, to: pos)
                voiceTargetOffsetY = tv.contentOffset.y
                onManualScrollToUTF16Offset?(max(0, offset))
            }
        }
    }
}

struct TeleprompterOverlayView: View {
    @ObservedObject var settings: CameraSettings
    @ObservedObject var voiceState: VoiceFollowState
    let script: ScriptItem?
    @Binding var isScrolling: Bool
    @Binding var resetToken: Int
    let isRecording: Bool
    let onOpenScripts: () -> Void
    let onToggleVoiceFollow: () -> Void
    let onResetVoiceCursor: () -> Void
    let onManualScrollToUTF16Offset: (Int) -> Void

    @State private var dragStartHeight: Double?

    var body: some View {
        VStack(spacing: 0) {
            // Main Prompt Window (pinned right below front camera lens to prevent eye drift)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.black.opacity(settings.overlayOpacity))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(Color.white.opacity(0.16), lineWidth: 1)
                    )

                // Line-2 reading guide band (keeps Line 1 visible above as a full-line "just-read" safety buffer!)
                let approxLineH = CGFloat(settings.fontSize) * 1.28 + CGFloat(settings.lineSpacing)
                HStack(spacing: 6) {
                    Image(systemName: "arrowtriangle.right.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.yellow)
                    Rectangle()
                        .fill(Color.yellow.opacity(0.14))
                        .frame(height: max(34, CGFloat(settings.fontSize) * 1.38))
                        .cornerRadius(6)
                }
                .padding(.horizontal, 6)
                .padding(.top, 14 + approxLineH)
                .allowsHitTesting(false)

                // Smooth scrollable text area (full-area finger drag supported!)
                SmoothPrompterTextView(
                    script: script,
                    fontSize: settings.fontSize,
                    lineSpacing: settings.lineSpacing,
                    highlightHook: settings.highlightHook,
                    isAutoScrolling: isScrolling,
                    isVoiceFollowing: voiceState.isEnabled,
                    voiceTargetUTF16Offset: voiceState.matchedUTF16Offset,
                    voiceMatchTokenVersion: voiceState.matchTokenVersion,
                    scrollSpeed: settings.scrollSpeed,
                    resetToken: resetToken,
                    onManualScrollToUTF16Offset: onManualScrollToUTF16Offset
                )
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .frame(height: CGFloat(settings.prompterHeight))

            // Generous bottom resize drag bar + live precision speed & scroll controls
            VStack(spacing: 8) {
                // Wide easy-to-grab resize strip (replaces Jianying's tiny drag handle)
                HStack {
                    Spacer()
                    Capsule()
                        .fill(Color.white.opacity(0.55))
                        .frame(width: 48, height: 5)
                    Spacer()
                }
                .frame(height: 18)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { value in
                            if dragStartHeight == nil {
                                dragStartHeight = settings.prompterHeight
                            }
                            let base = dragStartHeight ?? settings.prompterHeight
                            let next = min(max(base + Double(value.translation.height), 130), 420)
                            settings.prompterHeight = next
                        }
                        .onEnded { _ in
                            dragStartHeight = nil
                        }
                )

                // Live voice recognition feedback pill (only shown during Beta voice-follow testing)
                if voiceState.isEnabled {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(.cyan)
                        Text(voiceState.heardSnippet.isEmpty ? "正在听你说台词..." : "识别：\(voiceState.heardSnippet)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white.opacity(0.92))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.65))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.cyan.opacity(0.55), lineWidth: 1))
                } else if let authErr = voiceState.authError {
                    Text(authErr)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.yellow)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.75))
                        .clipShape(Capsule())
                }

                // Row 1: Voice Follow + Play/Pause + Reset to Top + Quick Script Edit
                HStack(spacing: 7) {
                    Button {
                        onToggleVoiceFollow()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "waveform")
                                .font(.system(size: 12, weight: .bold))
                            Text(voiceState.isEnabled ? voiceState.statusText : "语音跟读")
                                .font(.system(size: 12, weight: .bold))
                        }
                        .foregroundColor(voiceState.isEnabled ? .black : .cyan)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(voiceState.isEnabled ? Color.cyan : Color.black.opacity(0.58))
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(Color.cyan.opacity(0.6), lineWidth: 1))
                    }

                    Button {
                        if voiceState.isEnabled {
                            onToggleVoiceFollow()
                        }
                        isScrolling.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isScrolling ? "pause.fill" : "play.fill")
                                .font(.system(size: 13, weight: .bold))
                            Text(isScrolling ? "暂停" : "匀速")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(isScrolling ? .black : .white)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(isScrolling ? Color.yellow : Color.black.opacity(0.55))
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.2), lineWidth: 1))
                    }

                    Button {
                        resetToken += 1
                        onResetVoiceCursor()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.to.line")
                                .font(.system(size: 12, weight: .bold))
                            Text("回顶")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 11)
                        .frame(height: 36)
                        .background(Color.black.opacity(0.55))
                        .clipShape(Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.2), lineWidth: 1))
                    }

                    if !isRecording {
                        Button(action: onOpenScripts) {
                            HStack(spacing: 4) {
                                Image(systemName: "square.and.pencil")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("换稿")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 11)
                            .frame(height: 36)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.2), lineWidth: 1))
                        }
                    }
                }

                // Row 2: Symmetrical Twin Adjusters (Precision 0.1x Speed + 2pt Font Size)
                HStack(spacing: 10) {
                    // Speed Pill
                    HStack(spacing: 0) {
                        Text("语速")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white.opacity(0.65))
                            .padding(.leading, 11)
                            .padding(.trailing, 2)

                        Button {
                            settings.adjustSpeed(by: -0.1)
                        } label: {
                            Image(systemName: "minus")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                                .contentShape(Rectangle())
                        }

                        Text(String(format: "%.1fx", settings.scrollSpeed))
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                            .foregroundColor(.yellow)
                            .frame(minWidth: 42)

                        Button {
                            settings.adjustSpeed(by: 0.1)
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                                .contentShape(Rectangle())
                        }
                    }
                    .background(Color.black.opacity(0.55))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.2), lineWidth: 1))

                    // Font Size Pill
                    HStack(spacing: 0) {
                        Text("字号")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white.opacity(0.65))
                            .padding(.leading, 11)
                            .padding(.trailing, 2)

                        Button {
                            settings.adjustFontSize(by: -2)
                        } label: {
                            Image(systemName: "minus")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                                .contentShape(Rectangle())
                        }

                        Text("\(Int(settings.fontSize))")
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .frame(minWidth: 28)

                        Button {
                            settings.adjustFontSize(by: 2)
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                                .contentShape(Rectangle())
                        }
                    }
                    .background(Color.black.opacity(0.55))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.2), lineWidth: 1))
                }
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 10)
    }
}
