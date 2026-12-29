import SwiftUI
import UIKit

/// Weak proxy breaking the `CADisplayLink -> Coordinator` strong retain cycle so `Coordinator.deinit` always runs.
private final class DisplayLinkWeakProxy: NSObject {
    weak var target: SmoothPrompterTextView.Coordinator?

    init(target: SmoothPrompterTextView.Coordinator) {
        self.target = target
    }

    @objc func handleTick(_ link: CADisplayLink) {
        if let target {
            target.handleTick(link)
        } else {
            link.invalidate()
        }
    }
}

private struct PrompterStyleSignature: Equatable {
    let scriptID: UUID?
    let updatedAt: Date?
    let contentUTF16Count: Int
    let fontSize: Double
    let lineSpacing: Double
    let highlightHook: Bool
}

/// Smooth 60Hz CADisplayLink-driven teleprompter text view with:
/// - Single-source-of-truth `ScriptTextParser` rendering (hook highlight, emphasis, dimmed stage directions)
/// - First-line & active-line alignment pinned tightly inside the top eye-line reading guide band right under the front camera
/// - Character-anchored scroll preservation on font/spacing/width changes
/// - Real-time O(delta) read-text dimming (`0..<currentReadUTF16Offset`)
/// - Idle-aware `CADisplayLink` pausing to preserve ProMotion downclocking during recording
/// - Full-area finger scrubbing synced back to `VoiceFollowEngine`
struct SmoothPrompterTextView: UIViewRepresentable {
    let script: ScriptItem?
    let fontSize: Double
    let lineSpacing: Double
    let highlightHook: Bool
    let windowWidth: CGFloat
    let guideTopPadding: CGFloat
    let guideHeight: CGFloat
    let isAutoScrolling: Bool
    let isPausedByUser: Bool
    let isVoiceFollowing: Bool
    let isVoicePaused: Bool
    let voiceTargetUTF16Offset: Int
    let currentReadUTF16Offset: Int
    let voiceMatchTokenVersion: Int
    let scrollSpeed: Double // 1.0 ... 10.0 in 0.1 steps
    let resetToken: UUID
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
        // Exact v1.5.2 inset so full-width text sits right at the top and never feels cramped
        textView.textContainerInset = UIEdgeInsets(top: 18, left: 16, bottom: 180, right: 16)
        textView.textContainer.lineFragmentPadding = 0
        textView.delegate = context.coordinator

        context.coordinator.attach(textView: textView)
        return textView
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.guideTopPadding = guideTopPadding
        coordinator.guideHeight = guideHeight

        let desiredTopInset: CGFloat = 18
        let desiredBottomInset = max(140, uiView.bounds.height * 0.72)
        let insetsChanged = abs(uiView.textContainerInset.top - desiredTopInset) > 1.0
            || abs(uiView.textContainerInset.bottom - desiredBottomInset) > 10.0
        let widthChanged = abs(coordinator.lastWindowWidth - windowWidth) > 2.0

        let currentContent = script?.content ?? ""
        let styleSig = PrompterStyleSignature(
            scriptID: script?.id,
            updatedAt: script?.updatedAt,
            contentUTF16Count: currentContent.utf16.count,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            highlightHook: highlightHook
        )
        let contentOrStyleChanged = (coordinator.lastStyleSignature != styleSig)
            || (coordinator.lastScriptContent != currentContent)

        // Capture visible UTF-16 anchor BEFORE typography/width mutation so active line never jumps out of view
        let isSameScript = (coordinator.lastScriptID == script?.id && script?.id != nil)
        let savedAnchorUTF16: Int? = (isSameScript && (contentOrStyleChanged || widthChanged || insetsChanged))
            ? coordinator.visibleGuideUTF16Offset(in: uiView)
            : nil

        if insetsChanged {
            uiView.textContainerInset.top = desiredTopInset
            uiView.textContainerInset.bottom = desiredBottomInset
        }

        if contentOrStyleChanged {
            coordinator.lastStyleSignature = styleSig
            coordinator.lastScriptContent = currentContent
            let baseAttributed = buildBaseAttributedText()
            coordinator.baseAttributedText = baseAttributed
            coordinator.appliedDimmedOffset = 0
            uiView.attributedText = baseAttributed

            if coordinator.lastScriptID != script?.id {
                coordinator.lastScriptID = script?.id
                coordinator.voiceTargetOffsetY = nil
                coordinator.suppressDimmingUntilResetSynced = false
                uiView.setContentOffset(.zero, animated: false)
            }
            coordinator.wakeDisplayLinkIfNeeded()
        }

        if widthChanged {
            coordinator.lastWindowWidth = windowWidth
        }

        if let anchorUTF16 = savedAnchorUTF16, coordinator.lastScriptID == script?.id {
            uiView.layoutIfNeeded()
            coordinator.restoreAnchor(utf16Offset: anchorUTF16, in: uiView)
        }

        var didResetThisPass = false
        if let previousReset = coordinator.lastResetToken {
            if previousReset != resetToken {
                coordinator.lastResetToken = resetToken
                coordinator.voiceTargetOffsetY = nil
                coordinator.suppressDimmingUntilResetSynced = isVoiceFollowing && currentReadUTF16Offset > 0
                coordinator.applyReadDimming(upTo: 0, in: uiView)
                uiView.setContentOffset(.zero, animated: true)
                coordinator.wakeDisplayLinkIfNeeded()
                didResetThisPass = true
            }
        } else {
            coordinator.lastResetToken = resetToken
        }

        let speedChanged = abs(coordinator.scrollSpeed - scrollSpeed) > 0.001
        coordinator.scrollSpeed = scrollSpeed
        coordinator.fontSize = fontSize
        coordinator.lineSpacing = lineSpacing
        coordinator.onManualScrollToUTF16Offset = onManualScrollToUTF16Offset
        if speedChanged {
            coordinator.wakeDisplayLinkIfNeeded()
        }

        let matchVersionAdvanced = (coordinator.lastVoiceMatchVersion != voiceMatchTokenVersion)
        if currentReadUTF16Offset == 0 || matchVersionAdvanced {
            coordinator.suppressDimmingUntilResetSynced = false
        }

        // Real-time read-text dimming (0..<currentReadUTF16Offset -> ~44% opacity).
        // Skip re-applying stale non-zero offset on the reset-to-top frame while VoiceFollowEngine resets asynchronously.
        if !didResetThisPass && !coordinator.suppressDimmingUntilResetSynced {
            let desiredReadOffset = isVoiceFollowing ? currentReadUTF16Offset : 0
            coordinator.applyReadDimming(upTo: desiredReadOffset, in: uiView)
        }

        let effectiveVoiceFollow = isVoiceFollowing && !isVoicePaused && !isPausedByUser
        let effectiveAutoScroll = isAutoScrolling && !isVoiceFollowing && !isPausedByUser

        if effectiveVoiceFollow && matchVersionAdvanced {
            coordinator.lastVoiceMatchVersion = voiceMatchTokenVersion
            coordinator.updateVoiceTargetY(forUTF16Offset: voiceTargetUTF16Offset, in: uiView)
        }
        if !effectiveVoiceFollow {
            coordinator.voiceTargetOffsetY = nil
        }

        coordinator.setScrollMode(autoScroll: effectiveAutoScroll, voiceFollow: effectiveVoiceFollow)
    }

    static func dismantleUIView(_ uiView: UITextView, coordinator: Coordinator) {
        coordinator.stopDisplayLink()
    }

    private func buildBaseAttributedText() -> NSAttributedString {
        guard let script else {
            return placeholderAttributedText()
        }
        let parsed = ScriptTextParser.parse(script.content)
        guard !parsed.displayText.isEmpty else {
            return placeholderAttributedText()
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = CGFloat(lineSpacing)
        paragraph.paragraphSpacing = CGFloat(lineSpacing * 0.85)

        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.85)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = CGSize(width: 0, height: 1)

        let result = NSMutableAttributedString(string: parsed.displayText)
        let fullRange = NSRange(location: 0, length: result.length)

        let spokenFont = UIFont.systemFont(ofSize: CGFloat(fontSize), weight: .semibold)
        let hookFont = UIFont.systemFont(ofSize: CGFloat(fontSize), weight: .bold)
        let cueFont = UIFont.systemFont(ofSize: max(14.0, CGFloat(fontSize) * 0.72), weight: .medium)

        let spokenColor = UIColor.white
        let hookYellow = UIColor(red: 1.0, green: 0.86, blue: 0.15, alpha: 1.0)
        let cueColor = UIColor(red: 0.56, green: 0.80, blue: 0.86, alpha: 0.72)

        // Base attributes across entire text
        result.addAttributes([
            .font: spokenFont,
            .foregroundColor: spokenColor,
            .paragraphStyle: paragraph,
            .shadow: shadow
        ], range: fullRange)

        // Apply semantic layering per parsed segment
        for seg in parsed.segments {
            let safeRange = NSIntersectionRange(seg.utf16Range, fullRange)
            guard safeRange.length > 0 else { continue }

            switch seg.kind {
            case .spoken:
                if highlightHook, let hookRange = parsed.hookUTF16Range {
                    let overlap = NSIntersectionRange(safeRange, hookRange)
                    if overlap.length > 0 {
                        result.addAttributes([
                            .font: hookFont,
                            .foregroundColor: hookYellow
                        ], range: overlap)
                    }
                }
            case .emphasis:
                result.addAttributes([
                    .font: hookFont,
                    .foregroundColor: hookYellow
                ], range: safeRange)
            case .rolePrefix, .stageDirection:
                result.addAttributes([
                    .font: cueFont,
                    .foregroundColor: cueColor
                ], range: safeRange)
            }
        }

        return result
    }

    private func placeholderAttributedText() -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        return NSAttributedString(
            string: "点击「脚本」导入或新建口播台词",
            attributes: [
                .font: UIFont.systemFont(ofSize: 19, weight: .medium),
                .foregroundColor: UIColor.white.withAlphaComponent(0.75),
                .paragraphStyle: p
            ]
        )
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        weak var textView: UITextView?
        private var displayLink: CADisplayLink?
        private var lastTimestamp: CFTimeInterval = 0
        private var isUserDragging = false
        private var shouldAutoScroll = false
        private var isVoiceFollowing = false

        var voiceTargetOffsetY: CGFloat?
        var guideTopPadding: CGFloat = 10
        var guideHeight: CGFloat = 37
        var scrollSpeed: Double = 3.5
        var fontSize: Double = 28.0
        var lineSpacing: Double = 10.0

        fileprivate var lastStyleSignature: PrompterStyleSignature?
        var lastScriptContent: String = ""
        var lastScriptID: UUID?
        var lastWindowWidth: CGFloat = 0
        var lastResetToken: UUID? = nil
        var lastVoiceMatchVersion: Int = 0
        var suppressDimmingUntilResetSynced: Bool = false
        var baseAttributedText: NSAttributedString?
        var appliedDimmedOffset: Int = 0
        var onManualScrollToUTF16Offset: ((Int) -> Void)?

        deinit {
            stopDisplayLink()
        }

        func attach(textView: UITextView) {
            self.textView = textView
        }

        func setScrollMode(autoScroll: Bool, voiceFollow: Bool) {
            let nextAuto = autoScroll && !voiceFollow
            let modeChanged = (shouldAutoScroll != nextAuto) || (isVoiceFollowing != voiceFollow)
            shouldAutoScroll = nextAuto
            isVoiceFollowing = voiceFollow
            if shouldAutoScroll || isVoiceFollowing {
                startDisplayLinkIfNeeded()
                if modeChanged {
                    wakeDisplayLinkIfNeeded()
                }
            } else {
                stopDisplayLink()
            }
        }

        func visibleGuideUTF16Offset(in tv: UITextView) -> Int {
            let totalUTF16 = tv.attributedText?.length ?? 0
            guard totalUTF16 > 0 else { return 0 }
            let guidePoint = CGPoint(x: 20, y: max(0, tv.contentOffset.y + guideTopPadding + guideHeight * 0.5))
            guard let pos = tv.closestPosition(to: guidePoint) else { return 0 }
            let offset = tv.offset(from: tv.beginningOfDocument, to: pos)
            return min(max(0, offset), max(0, totalUTF16 - 1))
        }

        func restoreAnchor(utf16Offset: Int, in tv: UITextView) {
            let totalUTF16 = tv.attributedText?.length ?? 0
            guard totalUTF16 > 0 else { return }
            let clamped = min(max(utf16Offset, 0), max(0, totalUTF16 - 1))
            guard let pos = tv.position(from: tv.beginningOfDocument, offset: clamped) else { return }
            let caretRect = tv.caretRect(for: pos)
            guard caretRect.origin.y.isFinite else { return }
            let maxOffsetY = max(0, tv.contentSize.height - tv.bounds.height)
            let desiredY = min(max(caretRect.origin.y - guideTopPadding, 0), maxOffsetY)
            tv.setContentOffset(CGPoint(x: 0, y: desiredY), animated: false)
        }

        func updateVoiceTargetY(forUTF16Offset utf16Offset: Int, in tv: UITextView) {
            let totalUTF16 = tv.attributedText?.length ?? 0
            guard totalUTF16 > 0 else { return }
            let clamped = min(max(utf16Offset, 0), max(0, totalUTF16 - 1))
            guard let pos = tv.position(from: tv.beginningOfDocument, offset: clamped) else { return }
            let caretRect = tv.caretRect(for: pos)
            guard caretRect.origin.y.isFinite else { return }
            let maxOffsetY = max(0, tv.contentSize.height - tv.bounds.height)
            // Exact v1.5.2 Line-2 safety zone: keeps Line 1 visible above as a full-line "just-read" buffer!
            let desiredY = min(max(caretRect.origin.y - guideTopPadding, 0), maxOffsetY)
            voiceTargetOffsetY = desiredY
            wakeDisplayLinkIfNeeded()
        }

        /// O(delta) real-time dimming of spoken characters (`0..<targetOffset`) to ~44% opacity without layout jitter.
        func applyReadDimming(upTo rawOffset: Int, in tv: UITextView) {
            guard let base = baseAttributedText else { return }
            let storage = tv.textStorage
            let maxLen = min(base.length, storage.length)
            guard maxLen > 0 else {
                appliedDimmedOffset = 0
                return
            }

            let target = min(max(rawOffset, 0), maxLen)
            let previous = min(max(appliedDimmedOffset, 0), maxLen)
            guard target != previous else { return }

            storage.beginEditing()
            if target > previous {
                let deltaRange = NSRange(location: previous, length: target - previous)
                base.enumerateAttribute(.foregroundColor, in: deltaRange, options: []) { value, subrange, _ in
                    let baseColor = (value as? UIColor) ?? UIColor.white
                    let dimmed = baseColor.withAlphaComponent(baseColor.cgColor.alpha * 0.44)
                    storage.addAttribute(.foregroundColor, value: dimmed, range: subrange)
                }
            } else {
                // Backtrack (NG re-read) or reset: restore original bright color in [target..<previous]
                let restoreRange = NSRange(location: target, length: previous - target)
                base.enumerateAttribute(.foregroundColor, in: restoreRange, options: []) { value, subrange, _ in
                    let baseColor = (value as? UIColor) ?? UIColor.white
                    storage.addAttribute(.foregroundColor, value: baseColor, range: subrange)
                }
            }
            storage.endEditing()
            appliedDimmedOffset = target
        }

        private func startDisplayLinkIfNeeded() {
            guard displayLink == nil else { return }
            lastTimestamp = 0
            let proxy = DisplayLinkWeakProxy(target: self)
            let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkWeakProxy.handleTick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        func wakeDisplayLinkIfNeeded() {
            guard shouldAutoScroll || isVoiceFollowing else { return }
            if displayLink == nil {
                startDisplayLinkIfNeeded()
            } else if displayLink?.isPaused == true {
                lastTimestamp = 0
                displayLink?.isPaused = false
            }
        }

        func stopDisplayLink() {
            displayLink?.invalidate()
            displayLink = nil
            lastTimestamp = 0
        }

        func handleTick(_ link: CADisplayLink) {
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
                guard let targetY = voiceTargetOffsetY else {
                    link.isPaused = true
                    lastTimestamp = 0
                    return
                }
                let clampedTarget = min(max(targetY, 0), maxOffsetY)
                let currentY = tv.contentOffset.y
                let diff = clampedTarget - currentY
                if abs(diff) > 0.5 {
                    let alpha = min(1.0, CGFloat(dt * 5.6))
                    let rawStep = diff * alpha
                    let maxStep = CGFloat(dt * 480.0)
                    let clampedStep = min(max(rawStep, -maxStep), maxStep)
                    tv.contentOffset = CGPoint(x: tv.contentOffset.x, y: currentY + clampedStep)
                } else {
                    // Settled at voice target: pause 60Hz ticks until next speech match or drag
                    link.isPaused = true
                    lastTimestamp = 0
                }
                return
            }

            guard shouldAutoScroll else {
                link.isPaused = true
                lastTimestamp = 0
                return
            }

            let fontScale = max(0.75, fontSize / 28.0)
            let pointsPerSecond = scrollSpeed * 14.5 * fontScale

            if tv.contentOffset.y < maxOffsetY - 0.5 {
                let nextY = min(tv.contentOffset.y + CGFloat(pointsPerSecond * dt), maxOffsetY)
                tv.contentOffset = CGPoint(x: tv.contentOffset.x, y: nextY)
            } else {
                // Reached end of script: pause 60Hz ticks until user scrolls up, resets, or switches script
                link.isPaused = true
                lastTimestamp = 0
            }
        }

        // Direct finger scrubbing anywhere inside the teleprompter text
        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            isUserDragging = true
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                isUserDragging = false
                lastTimestamp = 0
                syncVoiceCursorToVisibleTop()
                wakeDisplayLinkIfNeeded()
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            isUserDragging = false
            lastTimestamp = 0
            syncVoiceCursorToVisibleTop()
            wakeDisplayLinkIfNeeded()
        }

        private func syncVoiceCursorToVisibleTop() {
            guard isVoiceFollowing, let tv = textView else { return }
            let offset = visibleGuideUTF16Offset(in: tv)
            voiceTargetOffsetY = tv.contentOffset.y
            onManualScrollToUTF16Offset?(offset)
        }
    }
}

// MARK: - Isolated High-Frequency VoiceState Leaf Subviews (Iron Rule #7)

private struct PrompterVoiceTextBridgeView: View {
    let script: ScriptItem?
    let fontSize: Double
    let lineSpacing: Double
    let highlightHook: Bool
    let windowWidth: CGFloat
    let guideTopPadding: CGFloat
    let guideHeight: CGFloat
    let isAutoScrolling: Bool
    let isPausedByUser: Bool
    let scrollSpeed: Double
    let resetToken: UUID
    @ObservedObject var voiceState: VoiceFollowState
    let onManualScrollToUTF16Offset: (Int) -> Void

    var body: some View {
        SmoothPrompterTextView(
            script: script,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            highlightHook: highlightHook,
            windowWidth: windowWidth,
            guideTopPadding: guideTopPadding,
            guideHeight: guideHeight,
            isAutoScrolling: isAutoScrolling,
            isPausedByUser: isPausedByUser,
            isVoiceFollowing: voiceState.isEnabled,
            isVoicePaused: voiceState.isPaused,
            voiceTargetUTF16Offset: voiceState.matchedUTF16Offset,
            currentReadUTF16Offset: voiceState.currentReadUTF16Offset,
            voiceMatchTokenVersion: voiceState.matchTokenVersion,
            scrollSpeed: scrollSpeed,
            resetToken: resetToken,
            onManualScrollToUTF16Offset: onManualScrollToUTF16Offset
        )
    }
}

private struct VoiceRecordingErrorPillView: View {
    @ObservedObject var voiceState: VoiceFollowState

    var body: some View {
        if let statusMsg = voiceState.statusMessage, !statusMsg.isEmpty {
            Text(statusMsg)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.yellow)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.72))
                .clipShape(Capsule())
                .allowsHitTesting(false)
        }
    }
}

private struct VoiceStandbyFeedbackPillView: View {
    @ObservedObject var voiceState: VoiceFollowState

    var body: some View {
        if voiceState.isEnabled {
            HStack(spacing: 6) {
                Image(systemName: "waveform")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.cyan)
                Text(
                    voiceState.statusMessage
                        ?? (voiceState.heardSnippet.isEmpty ? "正在听你说台词..." : "识别：\(voiceState.heardSnippet)")
                )
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(voiceState.statusMessage != nil ? .yellow : .white.opacity(0.92))
                .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.65))
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Color.cyan.opacity(0.55), lineWidth: 1))
        } else if let msg = voiceState.statusMessage ?? voiceState.authError {
            Text(msg)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.yellow)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(Color.black.opacity(0.75))
                .clipShape(Capsule())
        }
    }
}

private struct PrompterStandbyModeRowView: View {
    @ObservedObject var settings: CameraSettings
    @ObservedObject var runtimeState: PrompterRuntimeState
    @ObservedObject var voiceState: VoiceFollowState
    let voiceFollowEngine: VoiceFollowEngine
    let onToggleVoiceFollow: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Button {
                if !voiceState.isEnabled {
                    settings.staticPrompterOnRecord = false
                }
                onToggleVoiceFollow()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "waveform")
                        .font(.system(size: 12, weight: .bold))
                    Text(voiceState.isEnabled ? voiceState.statusText : "语音跟读")
                        .font(.system(size: 12, weight: .bold))
                }
                .foregroundColor(voiceState.isEnabled ? .black : .cyan)
                .padding(.horizontal, 11)
                .frame(height: 36)
                .background(voiceState.isEnabled ? Color.cyan : Color.black.opacity(0.58))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.cyan.opacity(0.6), lineWidth: 1))
            }

            Button {
                if voiceState.isEnabled {
                    onToggleVoiceFollow()
                }
                if runtimeState.isAutoScrolling && !runtimeState.isPausedByUser {
                    runtimeState.pauseAll()
                } else {
                    settings.staticPrompterOnRecord = false
                    runtimeState.resumeAutoScroll()
                }
            } label: {
                let isRunningAuto = runtimeState.isAutoScrolling && !runtimeState.isPausedByUser && !voiceState.isEnabled
                HStack(spacing: 4) {
                    Image(systemName: isRunningAuto ? "pause.fill" : "play.fill")
                        .font(.system(size: 13, weight: .bold))
                    Text(isRunningAuto ? "暂停" : "匀速")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundColor(isRunningAuto ? .black : .white)
                .padding(.horizontal, 11)
                .frame(height: 36)
                .background(isRunningAuto ? Color.yellow : Color.black.opacity(0.55))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.2), lineWidth: 1))
            }

            Button {
                let nextStatic = !settings.staticPrompterOnRecord
                settings.staticPrompterOnRecord = nextStatic
                if nextStatic {
                    runtimeState.pauseAll()
                    if voiceState.isEnabled {
                        onToggleVoiceFollow()
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: settings.staticPrompterOnRecord ? "pin.fill" : "pin")
                        .font(.system(size: 12, weight: .bold))
                    Text("不滚动")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundColor(settings.staticPrompterOnRecord ? .black : .white)
                .padding(.horizontal, 11)
                .frame(height: 36)
                .background(settings.staticPrompterOnRecord ? Color.orange : Color.black.opacity(0.55))
                .clipShape(Capsule())
                .overlay(
                    Capsule().stroke(
                        settings.staticPrompterOnRecord ? Color.orange : Color.white.opacity(0.2),
                        lineWidth: 1
                    )
                )
            }

            Button {
                runtimeState.triggerResetToTop()
                voiceFollowEngine.resetToTop()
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
                .background(
                    Capsule(style: .continuous)
                        .fill(.ultraThinMaterial)
                        .overlay(Capsule(style: .continuous).fill(Color.black.opacity(0.32)))
                )
                .clipShape(Capsule(style: .continuous))
                .overlay(Capsule(style: .continuous).strokeBorder(AppleNativeTheme.glassSpecularRim, lineWidth: 0.75))
            }
        }
    }
}

// MARK: - TeleprompterOverlayView

struct TeleprompterOverlayView: View {
    let script: ScriptItem?
    let scriptOrderBadge: String?
    let isCurrentScriptDone: Bool
    @ObservedObject var settings: CameraSettings
    @ObservedObject var runtimeState: PrompterRuntimeState
    let voiceFollowEngine: VoiceFollowEngine
    let isRecording: Bool
    let maxVerticalOffset: CGFloat
    let onOpenScriptList: () -> Void
    let onPreviousScript: () -> Void
    let onNextScript: () -> Void
    let onToggleVoiceFollow: () -> Void
    let onTotalHeightChange: ((CGFloat) -> Void)?

    @State private var dragStartHeight: Double? = nil
    @State private var liveDragHeight: Double? = nil
    @State private var dragStartOffsetY: Double? = nil
    @State private var liveDragOffsetY: Double? = nil
    @State private var containerWidth: CGFloat = 0
    @State private var lastReportedTotalHeight: CGFloat = 0

    init(
        script: ScriptItem?,
        scriptOrderBadge: String?,
        isCurrentScriptDone: Bool,
        settings: CameraSettings,
        runtimeState: PrompterRuntimeState,
        voiceFollowEngine: VoiceFollowEngine,
        isRecording: Bool,
        maxVerticalOffset: CGFloat = 320,
        onOpenScriptList: @escaping () -> Void,
        onPreviousScript: @escaping () -> Void,
        onNextScript: @escaping () -> Void,
        onToggleVoiceFollow: @escaping () -> Void,
        onTotalHeightChange: ((CGFloat) -> Void)? = nil
    ) {
        self.script = script
        self.scriptOrderBadge = scriptOrderBadge
        self.isCurrentScriptDone = isCurrentScriptDone
        self.settings = settings
        self.runtimeState = runtimeState
        self.voiceFollowEngine = voiceFollowEngine
        self.isRecording = isRecording
        self.maxVerticalOffset = maxVerticalOffset
        self.onOpenScriptList = onOpenScriptList
        self.onPreviousScript = onPreviousScript
        self.onNextScript = onNextScript
        self.onToggleVoiceFollow = onToggleVoiceFollow
        self.onTotalHeightChange = onTotalHeightChange
    }

    private var activePrompterHeight: CGFloat {
        CGFloat(liveDragHeight ?? settings.prompterHeight)
    }

    private var activeOffsetY: CGFloat {
        let raw = CGFloat(liveDragOffsetY ?? settings.prompterOffsetY)
        return min(max(raw, 0), max(0, maxVerticalOffset))
    }

    /// Full-width teleprompter container layout maximizing characters per line.
    private var activeWindowWidth: CGFloat {
        containerWidth > 100 ? max(260, containerWidth - 20) : 360
    }

    /// Line-2 reading guide band (keeps Line 1 visible above as a full-line "just-read" buffer).
    private var guideTopPadding: CGFloat {
        let approxLineH = CGFloat(settings.fontSize) * 1.28 + CGFloat(settings.lineSpacing)
        return 14 + approxLineH
    }

    private var guideHeight: CGFloat {
        max(34, CGFloat(settings.fontSize) * 1.38)
    }

    var body: some View {
        VStack(spacing: 0) {
            // 1. Full-Width Prompt Window (positioned directly below top status bar with subtle Apple glass rim)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(Color.black.opacity(settings.overlayOpacity))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(
                                isRecording
                                    ? LinearGradient(
                                        colors: [Color.white.opacity(0.14), Color.white.opacity(0.05)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                    : AppleNativeTheme.glassSpecularRim,
                                lineWidth: 0.85
                            )
                    )

                // Line-2 reading guide band (exact v1.5.2)
                HStack(spacing: 6) {
                    Image(systemName: "arrowtriangle.right.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.yellow)
                    Rectangle()
                        .fill(Color.yellow.opacity(0.14))
                        .frame(height: guideHeight)
                        .cornerRadius(6)
                }
                .padding(.horizontal, 6)
                .padding(.top, guideTopPadding)
                .allowsHitTesting(false)

                // Smooth scrollable text area isolated in leaf subview so voiceState ticks never redraw outer controls
                PrompterVoiceTextBridgeView(
                    script: script,
                    fontSize: settings.fontSize,
                    lineSpacing: settings.lineSpacing,
                    highlightHook: settings.highlightHook,
                    windowWidth: activeWindowWidth,
                    guideTopPadding: guideTopPadding,
                    guideHeight: guideHeight,
                    isAutoScrolling: runtimeState.isAutoScrolling,
                    isPausedByUser: runtimeState.isPausedByUser,
                    scrollSpeed: settings.scrollSpeed,
                    resetToken: runtimeState.resetToken,
                    voiceState: voiceFollowEngine.state,
                    onManualScrollToUTF16Offset: { offset in
                        voiceFollowEngine.syncCursorToUTF16Offset(offset)
                    }
                )
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
            .frame(height: activePrompterHeight)
            .padding(.horizontal, 10)

            // 2. Honest Voice Error/Fallback Pill during recording (isolated leaf subscription)
            if isRecording {
                VoiceRecordingErrorPillView(voiceState: voiceFollowEngine.state)
            }

            // 3. Standby Move/Resize/Hide Bar + Shoot-Queue Switcher + Precision Controls (auto-hidden in Recording Pure Mode!)
            if !isRecording {
                standbyControlsSection
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear {
                        updateContainerMetrics(size: proxy.size)
                    }
                    .onChange(of: proxy.size) { _, newSize in
                        updateContainerMetrics(size: newSize)
                    }
            }
        )
        .padding(.top, activeOffsetY)
        .animation(.easeInOut(duration: 0.18), value: isRecording)
    }

    // MARK: - Standby Compact Shoot-Queue Bar

    private var standbyShootQueueBar: some View {
        HStack(spacing: 6) {
            Button(action: onPreviousScript) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 30, height: 28)
                    .background(Color.black.opacity(0.55))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 1))
            }
            .buttonStyle(.plain)

            Button(action: onOpenScriptList) {
                HStack(spacing: 6) {
                    if isCurrentScriptDone {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 7, height: 7)
                    }

                    if let badge = scriptOrderBadge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundColor(.yellow)
                    }

                    Text(script?.title ?? "未选择口播脚本")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)

                    if let script {
                        Text("· \(script.estimatedDurationText)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundColor(.white.opacity(0.68))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background(Color.black.opacity(0.58))
                .clipShape(Capsule())
                .overlay(
                    Capsule().stroke(
                        isCurrentScriptDone ? Color.green.opacity(0.55) : Color.white.opacity(0.18),
                        lineWidth: 1
                    )
                )
            }
            .buttonStyle(.plain)

            Button(action: onNextScript) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 30, height: 28)
                    .background(Color.black.opacity(0.55))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Standby Controls (Hidden During Recording)

    private var standbyControlsSection: some View {
        VStack(spacing: 7) {
            // Move / Resize Handle Strip (left: drag to move entire prompter+controls; center: drag to resize height)
            ZStack {
                // Center resize strip (drag vertically to adjust prompter box height)
                VStack(spacing: 0) {
                    Capsule()
                        .fill(Color.white.opacity(liveDragHeight != nil ? 0.95 : 0.6))
                        .frame(width: 52, height: 5)
                }
                .frame(width: 84, height: 28)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 2, coordinateSpace: .global)
                        .onChanged { value in
                            if dragStartHeight == nil {
                                dragStartHeight = settings.prompterHeight
                            }
                            let base = dragStartHeight ?? settings.prompterHeight
                            let next = min(max(base + Double(value.translation.height), 130), 420)
                            liveDragHeight = next
                        }
                        .onEnded { value in
                            let base = dragStartHeight ?? settings.prompterHeight
                            let finalHeight = min(max(base + Double(value.translation.height), 130), 420)
                            settings.prompterHeight = finalHeight
                            dragStartHeight = nil
                            liveDragHeight = nil
                        }
                )

                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        // Drag handle to move the entire prompter & prompt controls vertically
                        HStack(spacing: 3.5) {
                            Image(systemName: "arrow.up.and.down")
                                .font(.system(size: 10.5, weight: .bold))
                            Text(liveDragOffsetY != nil ? "拖动中" : "移动")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundColor(liveDragOffsetY != nil ? .black : .white.opacity(0.92))
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                        .background(liveDragOffsetY != nil ? Color.yellow : Color.black.opacity(0.58))
                        .clipShape(Capsule())
                        .overlay(
                            Capsule().stroke(
                                liveDragOffsetY != nil ? Color.yellow : Color.white.opacity(0.2),
                                lineWidth: 1
                            )
                        )
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                                .onChanged { value in
                                    if dragStartOffsetY == nil {
                                        dragStartOffsetY = Double(activeOffsetY)
                                    }
                                    let base = dragStartOffsetY ?? Double(activeOffsetY)
                                    let upper = Double(max(0, maxVerticalOffset))
                                    liveDragOffsetY = min(max(base + Double(value.translation.height), 0), upper)
                                }
                                .onEnded { value in
                                    let base = dragStartOffsetY ?? Double(activeOffsetY)
                                    let upper = Double(max(0, maxVerticalOffset))
                                    let finalY = min(max(base + Double(value.translation.height), 0), upper)
                                    settings.prompterOffsetY = finalY
                                    dragStartOffsetY = nil
                                    liveDragOffsetY = nil
                                }
                        )

                        if activeOffsetY > 2.0 {
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    settings.prompterOffsetY = 0
                                    liveDragOffsetY = nil
                                }
                            } label: {
                                HStack(spacing: 2.5) {
                                    Image(systemName: "arrow.uturn.up")
                                        .font(.system(size: 10, weight: .bold))
                                    Text("归位")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                                .foregroundColor(.yellow)
                                .padding(.horizontal, 8)
                                .frame(height: 26)
                                .background(Color.black.opacity(0.58))
                                .clipShape(Capsule())
                                .overlay(Capsule().stroke(Color.yellow.opacity(0.5), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Spacer(minLength: 4)
                }
            }
            .padding(.top, 5)

            // Compact Shoot-Queue Switcher moved BELOW prompt window (standby only, never pushes text away from front camera!)
            standbyShootQueueBar
                .frame(maxWidth: max(activeWindowWidth, 300))

            // Live voice recognition feedback / honest error pill (isolated leaf subscription)
            VoiceStandbyFeedbackPillView(voiceState: voiceFollowEngine.state)

            // Row 1: Voice Follow + Auto Scroll Toggle + Static + Reset to Top (isolated leaf subscription)
            PrompterStandbyModeRowView(
                settings: settings,
                runtimeState: runtimeState,
                voiceState: voiceFollowEngine.state,
                voiceFollowEngine: voiceFollowEngine,
                onToggleVoiceFollow: onToggleVoiceFollow
            )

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
                .background(
                    Capsule(style: .continuous)
                        .fill(.ultraThinMaterial)
                        .overlay(Capsule(style: .continuous).fill(Color.black.opacity(0.32)))
                )
                .clipShape(Capsule(style: .continuous))
                .overlay(Capsule(style: .continuous).strokeBorder(AppleNativeTheme.glassSpecularRim, lineWidth: 0.75))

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
                .background(
                    Capsule(style: .continuous)
                        .fill(.ultraThinMaterial)
                        .overlay(Capsule(style: .continuous).fill(Color.black.opacity(0.32)))
                )
                .clipShape(Capsule(style: .continuous))
                .overlay(Capsule(style: .continuous).strokeBorder(AppleNativeTheme.glassSpecularRim, lineWidth: 0.75))
            }
        }
        .padding(.horizontal, 10)
    }

    private func updateContainerMetrics(size: CGSize) {
        if size.width > 100 && abs(containerWidth - size.width) > 1.0 {
            containerWidth = size.width
        }
        if size.height > 0 && abs(lastReportedTotalHeight - size.height) > 1.0 {
            lastReportedTotalHeight = size.height
            onTotalHeightChange?(size.height)
        }
    }
}
