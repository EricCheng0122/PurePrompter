import SwiftUI
import AVFoundation

/// Full-screen post-take review player with:
/// - Automatic camera pause & forced iPhone speaker routing (fixes silent playback when DJI USB-C RX is connected)
/// - Frame-accurate custom high-hit-area scrubber (zero-tolerance seek with live frame preview)
/// - Three-action shoot-loop footer: Delete & Retake / Keep & Shoot Again / Pass -> Next Script
/// - Safe deletion handling (cancelling iOS Photos delete prompt keeps the review view open)
/// - Explicit load error state with Retry & Back actions (never spins forever)
struct LastClipPlayerView: View {
    let clip: RecordedClipInfo
    let scriptTitle: String?
    let hasNextScript: Bool
    let fetchAsset: () async -> AVAsset?
    let onEnterPlayback: () -> Void
    let onExitPlayback: () -> Void
    /// Returns `true` ONLY when the clip was actually deleted from Photos.
    let onDelete: () async -> Bool
    let onPassAndNextScript: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    private enum LoadState {
        case loading
        case ready
        case failed(String)
    }

    @State private var loadState: LoadState = .loading
    @State private var player: AVPlayer?
    @State private var isPlaying: Bool = false
    @State private var currentTime: Double = 0.0
    @State private var totalDuration: Double = 0.0
    @State private var isScrubbing: Bool = false
    @State private var wasPlayingBeforeScrub: Bool = false
    @State private var isSeekInFlight: Bool = false
    @State private var pendingSeekTime: Double? = nil
    @State private var isDeleting: Bool = false
    @State private var reloadTrigger: Int = 0
    @State private var playOverlayOpacity: Double = 0.0

    @State private var timeObserverToken: Any?
    @State private var endObserver: NSObjectProtocol?

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("刚拍成片复盘")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                    if let scriptTitle, !scriptTitle.isEmpty {
                        Text(scriptTitle)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white.opacity(0.68))
                            .lineLimit(1)
                    }
                }

                Spacer()

                HStack(spacing: 5) {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.yellow)
                    Text("扬声器外放")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white.opacity(0.85))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.12))
                .clipShape(Capsule())

                Button {
                    stopPlaybackAndDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.16))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 8)

            // Full-bleed video canvas
            ZStack {
                Color.black

                switch loadState {
                case .loading:
                    VStack(spacing: 12) {
                        ProgressView()
                            .scaleEffect(1.2)
                            .tint(.white)
                        Text("正在加载刚拍的成片...")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(.white.opacity(0.85))
                    }

                case .ready:
                    if let player {
                        PureAVPlayerLayerView(player: player)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                togglePlayPause()
                            }

                        // Subtle center play/pause state flash
                        Image(systemName: isPlaying ? "play.fill" : "pause.fill")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 72, height: 72)
                            .background(Color.black.opacity(0.5))
                            .clipShape(Circle())
                            .opacity(isPlaying ? playOverlayOpacity : 0.88)
                            .allowsHitTesting(false)
                            .animation(.easeOut(duration: 0.18), value: isPlaying)
                    }

                case .failed(let message):
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 38))
                            .foregroundColor(.yellow)
                        Text("视频加载失败")
                            .font(.headline)
                            .foregroundColor(.white)
                        Text(message)
                            .font(.subheadline)
                            .foregroundColor(.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)

                        HStack(spacing: 12) {
                            Button {
                                reloadTrigger += 1
                            } label: {
                                Text("重试加载")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundColor(.black)
                                    .padding(.horizontal, 20)
                                    .frame(height: 44)
                                    .background(Color.yellow)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                            }

                            Button {
                                stopPlaybackAndDismiss()
                            } label: {
                                Text("返回拍摄")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 20)
                                    .frame(height: 44)
                                    .background(Color.white.opacity(0.16))
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                        }
                        .padding(.top, 4)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            // Precision Frame-Accurate Scrubber Dock (>= 48pt touch target)
            if case .ready = loadState {
                precisionScrubberBar
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 6)
            }

            // Bottom 3-Button Shoot Loop Action Dock
            bottomActionDock
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 16)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            onEnterPlayback()
        }
        .onDisappear {
            teardownPlayer()
            onExitPlayback()
        }
        .task(id: reloadTrigger) {
            await loadClipAsset()
        }
    }

    // MARK: - Custom High-Hit-Area Precision Scrubber
    private var precisionScrubberBar: some View {
        let safeDuration = max(totalDuration, 0.01)
        let progress = min(max(currentTime / safeDuration, 0.0), 1.0)

        return VStack(spacing: 4) {
            HStack(spacing: 12) {
                // Play / Pause Button (44x44 touch target)
                Button {
                    togglePlayPause()
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 44, height: 44)
                        .background(Color.white.opacity(0.14))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)

                // Interactive Scrubber Track (48pt vertical hit area)
                GeometryReader { proxy in
                    let trackWidth = max(1, proxy.size.width)
                    let thumbX = trackWidth * CGFloat(progress)

                    ZStack(alignment: .leading) {
                        // Generous invisible touch area
                        Color.clear
                            .frame(height: 48)
                            .contentShape(Rectangle())

                        // Background rail
                        Capsule()
                            .fill(Color.white.opacity(0.24))
                            .frame(height: isScrubbing ? 7 : 5)

                        // Active elapsed rail
                        Capsule()
                            .fill(Color.yellow)
                            .frame(width: max(0, thumbX), height: isScrubbing ? 7 : 5)

                        // Scrubbing thumb
                        Circle()
                            .fill(Color.white)
                            .frame(width: isScrubbing ? 22 : 16, height: isScrubbing ? 22 : 16)
                            .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                            .offset(x: min(max(thumbX - (isScrubbing ? 11 : 8), 0), max(0, trackWidth - (isScrubbing ? 22 : 16))))
                    }
                    .frame(height: 48)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                if !isScrubbing {
                                    isScrubbing = true
                                    wasPlayingBeforeScrub = isPlaying
                                    player?.pause()
                                    isPlaying = false
                                }
                                let ratio = min(max(Double(value.location.x / trackWidth), 0.0), 1.0)
                                let target = ratio * safeDuration
                                currentTime = target
                                requestPreciseSeek(to: target)
                            }
                            .onEnded { value in
                                let ratio = min(max(Double(value.location.x / trackWidth), 0.0), 1.0)
                                let target = ratio * safeDuration
                                currentTime = target
                                finishScrubbing(at: target)
                            }
                    )
                }
                .frame(height: 48)
            }

            // Precise Timestamp Row
            HStack {
                Text(formatPreciseTime(currentTime))
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(isScrubbing ? .yellow : .white.opacity(0.92))
                Spacer()
                if isScrubbing {
                    Text("逐帧精准预览")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.yellow.opacity(0.9))
                    Spacer()
                }
                Text(formatPreciseTime(totalDuration))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.62))
            }
            .padding(.leading, 56)
        }
    }

    // MARK: - Bottom 3-Button Action Dock
    private var bottomActionDock: some View {
        HStack(spacing: 10) {
            // 1. Delete & Retake (only dismisses if Photos deletion actually succeeded)
            Button {
                guard !isDeleting else { return }
                isDeleting = true
                player?.pause()
                isPlaying = false
                Task {
                    let deleted = await onDelete()
                    await MainActor.run {
                        isDeleting = false
                        if deleted {
                            dismiss()
                        }
                    }
                }
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: "trash.fill")
                        .font(.system(size: 15, weight: .bold))
                    Text(isDeleting ? "删除中..." : "删并重拍")
                        .font(.system(size: 12, weight: .bold))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 54)
                .background(Color.red.opacity(0.9))
                .foregroundColor(.white)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(isDeleting)

            // 2. Keep & Shoot Another Take on Current Script
            Button {
                stopPlaybackAndDismiss()
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 15, weight: .bold))
                    Text("保留再拍一条")
                        .font(.system(size: 12, weight: .bold))
                }
                .frame(maxWidth: .infinity)
                .frame(height: 54)
                .background(Color.white.opacity(0.16))
                .foregroundColor(.white)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.white.opacity(0.22), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)

            // 3. Pass Script & Advance to Next Script
            if let onPassAndNextScript {
                Button {
                    player?.pause()
                    isPlaying = false
                    onPassAndNextScript()
                    dismiss()
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: hasNextScript ? "arrow.right.circle.fill" : "checkmark.seal.fill")
                            .font(.system(size: 15, weight: .bold))
                        Text(hasNextScript ? "过稿→下一条" : "标记过稿")
                            .font(.system(size: 12, weight: .heavy))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(Color.yellow)
                    .foregroundColor(.black)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Asset Loading & Playback Controls
    @MainActor
    private func loadClipAsset() async {
        teardownPlayer()
        loadState = .loading

        guard let asset = await fetchAsset() else {
            loadState = .failed("无法从系统相册读取刚刚拍摄的视频，请确认相册权限为「完全访问」后重试。")
            return
        }

        let loadedDuration: Double
        if let cmDuration = try? await asset.load(.duration), cmDuration.isNumeric, cmDuration.seconds.isFinite, cmDuration.seconds > 0 {
            loadedDuration = cmDuration.seconds
        } else {
            loadedDuration = max(clip.duration, 0.1)
        }

        let item = AVPlayerItem(asset: asset)
        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.actionAtItemEnd = .pause

        self.player = avPlayer
        self.totalDuration = loadedDuration
        self.currentTime = 0.0
        self.loadState = .ready

        attachObservers(to: avPlayer, item: item)

        avPlayer.play()
        self.isPlaying = true
    }

    @MainActor
    private func attachObservers(to avPlayer: AVPlayer, item: AVPlayerItem) {
        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        timeObserverToken = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            guard !isScrubbing else { return }
            let sec = time.seconds
            if sec.isFinite && sec >= 0 {
                currentTime = min(sec, max(totalDuration, sec))
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            isPlaying = false
            if totalDuration > 0 {
                currentTime = totalDuration
            }
        }
    }

    @MainActor
    private func teardownPlayer() {
        if let token = timeObserverToken, let existingPlayer = player {
            existingPlayer.removeTimeObserver(token)
        }
        timeObserverToken = nil
        if let obs = endObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        endObserver = nil
        player?.pause()
        player = nil
        isPlaying = false
        isSeekInFlight = false
        pendingSeekTime = nil
    }

    private func togglePlayPause() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if totalDuration > 0 && currentTime >= totalDuration - 0.08 {
                let zero = CMTime.zero
                player.seek(to: zero, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                    DispatchQueue.main.async {
                        self.currentTime = 0
                        player.play()
                        self.isPlaying = true
                    }
                }
            } else {
                player.play()
                isPlaying = true
            }
            flashPlayIndicator()
        }
    }

    private func flashPlayIndicator() {
        playOverlayOpacity = 0.75
        withAnimation(.easeOut(duration: 0.45)) {
            playOverlayOpacity = 0.0
        }
    }

    private func requestPreciseSeek(to seconds: Double) {
        guard let player else { return }
        if isSeekInFlight {
            pendingSeekTime = seconds
            return
        }
        isSeekInFlight = true
        let cmTime = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            DispatchQueue.main.async {
                self.isSeekInFlight = false
                if let next = self.pendingSeekTime {
                    self.pendingSeekTime = nil
                    self.requestPreciseSeek(to: next)
                }
            }
        }
    }

    private func finishScrubbing(at seconds: Double) {
        guard let player else {
            isScrubbing = false
            return
        }
        pendingSeekTime = nil
        let shouldResume = wasPlayingBeforeScrub
        let cmTime = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            DispatchQueue.main.async {
                self.isSeekInFlight = false
                self.isScrubbing = false
                if shouldResume {
                    if self.totalDuration > 0 && seconds >= self.totalDuration - 0.08 {
                        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                            DispatchQueue.main.async {
                                self.currentTime = 0
                                player.play()
                                self.isPlaying = true
                            }
                        }
                    } else {
                        player.play()
                        self.isPlaying = true
                    }
                }
            }
        }
    }

    private func stopPlaybackAndDismiss() {
        player?.pause()
        isPlaying = false
        dismiss()
    }

    private func formatPreciseTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00.0" }
        let totalTenths = Int((seconds * 10.0).rounded(.down))
        let tenths = totalTenths % 10
        let totalSeconds = totalTenths / 10
        let mins = totalSeconds / 60
        let secs = totalSeconds % 60
        return String(format: "%02d:%02d.%d", mins, secs, tenths)
    }
}

// MARK: - Lightweight Edge-to-Edge AVPlayerLayer Container
private struct PureAVPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerLayerContainerUIView {
        let view = PlayerLayerContainerUIView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ uiView: PlayerLayerContainerUIView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }
}

private final class PlayerLayerContainerUIView: UIView {
    override class var layerClass: AnyClass {
        AVPlayerLayer.self
    }

    var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
