import SwiftUI
import AVFoundation

/// Thread-safe cleanup handle so `ClipPlayerController.deinit` can release AVPlayer observers
/// without violating Swift strict concurrency actor isolation.
private final class PlayerResourceCleanupBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var player: AVPlayer?
    private var timeObserverToken: Any?
    private var endObserver: NSObjectProtocol?

    func store(player: AVPlayer, timeObserverToken: Any?, endObserver: NSObjectProtocol?) {
        lock.lock()
        self.player = player
        self.timeObserverToken = timeObserverToken
        self.endObserver = endObserver
        lock.unlock()
    }

    func teardown() {
        lock.lock()
        let existingPlayer = player
        let token = timeObserverToken
        let obs = endObserver
        player = nil
        timeObserverToken = nil
        endObserver = nil
        lock.unlock()

        if let token, let existingPlayer {
            existingPlayer.removeTimeObserver(token)
        }
        if let obs {
            NotificationCenter.default.removeObserver(obs)
        }
        existingPlayer?.pause()
    }
}

/// Lifecycle-safe playback controller for `LastClipPlayerView`.
/// Prevents ghost playback after dismiss, observer leaks on rapid exit, and stale seek completions.
@MainActor
final class ClipPlayerController: ObservableObject {
    enum LoadState: Equatable {
        case loading
        case ready
        case failed(String)
    }

    @Published private(set) var loadState: LoadState = .loading
    @Published private(set) var player: AVPlayer?
    @Published var isPlaying: Bool = false
    @Published var isFastForward2x: Bool = false
    @Published var currentTime: Double = 0.0
    @Published private(set) var totalDuration: Double = 0.0
    @Published var isScrubbing: Bool = false
    @Published var playOverlayOpacity: Double = 0.0

    private var wasPlayingBeforeScrub: Bool = false
    private var wasPlayingBeforeFast2x: Bool = true
    private var isSeekInFlight: Bool = false
    private var pendingSeekTime: Double? = nil
    private var isTornDown: Bool = false
    private let cleanupBox = PlayerResourceCleanupBox()

    deinit {
        cleanupBox.teardown()
    }

    func loadClipAsset(
        fetchAsset: @escaping () async -> AVAsset?,
        fallbackDuration: TimeInterval
    ) async {
        isTornDown = false
        resetPlayerResources()
        loadState = .loading

        guard let asset = await fetchAsset() else {
            guard !Task.isCancelled, !isTornDown else { return }
            loadState = .failed("无法从系统相册读取刚刚拍摄的视频，请确认相册权限为「完全访问」后重试。")
            return
        }
        guard !Task.isCancelled, !isTornDown else { return }

        let loadedDuration: Double
        if let cmDuration = try? await asset.load(.duration),
           cmDuration.isNumeric,
           cmDuration.seconds.isFinite,
           cmDuration.seconds > 0 {
            loadedDuration = cmDuration.seconds
        } else {
            loadedDuration = max(fallbackDuration, 0.1)
        }
        guard !Task.isCancelled, !isTornDown else { return }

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

    private func attachObservers(to avPlayer: AVPlayer, item: AVPlayerItem) {
        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        let token = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self, weak avPlayer] time in
            Task { @MainActor [weak self, weak avPlayer] in
                guard let self, !self.isTornDown, self.player === avPlayer, !self.isScrubbing else { return }
                let sec = time.seconds
                if sec.isFinite && sec >= 0 {
                    self.currentTime = self.totalDuration > 0 ? min(sec, self.totalDuration) : sec
                }
            }
        }

        let endObs = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak avPlayer] _ in
            Task { @MainActor [weak self, weak avPlayer] in
                guard let self, !self.isTornDown, self.player === avPlayer else { return }
                self.isPlaying = false
                if self.totalDuration > 0 {
                    self.currentTime = self.totalDuration
                }
            }
        }

        cleanupBox.store(player: avPlayer, timeObserverToken: token, endObserver: endObs)
    }

    func teardown() {
        isTornDown = true
        resetPlayerResources()
    }

    private func resetPlayerResources() {
        cleanupBox.teardown()
        player = nil
        isPlaying = false
        isFastForward2x = false
        isSeekInFlight = false
        pendingSeekTime = nil
        isScrubbing = false
    }

    /// UI-09: Press-and-hold 2.0x fast review; releasing immediately restores normal 1.0x speed.
    func setFastForward2x(_ active: Bool) {
        guard !isTornDown, let activePlayer = player else {
            isFastForward2x = false
            return
        }
        if active {
            guard !isFastForward2x else { return }
            wasPlayingBeforeFast2x = isPlaying
            isFastForward2x = true
            if totalDuration > 0 && currentTime >= totalDuration - 0.1 {
                activePlayer.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                currentTime = 0
            }
            activePlayer.playImmediately(atRate: 2.0)
            isPlaying = true
        } else if isFastForward2x {
            isFastForward2x = false
            if wasPlayingBeforeFast2x {
                activePlayer.rate = 1.0
                isPlaying = true
            } else {
                activePlayer.pause()
                isPlaying = false
            }
        }
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    func togglePlayPause() {
        guard !isTornDown, let activePlayer = player else { return }
        if isPlaying {
            activePlayer.pause()
            isPlaying = false
        } else {
            if totalDuration > 0 && currentTime >= totalDuration - 0.08 {
                activePlayer.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak activePlayer] _ in
                    Task { @MainActor [weak self, weak activePlayer] in
                        guard let self, let activePlayer, !self.isTornDown, self.player === activePlayer else { return }
                        self.currentTime = 0
                        activePlayer.play()
                        self.isPlaying = true
                    }
                }
            } else {
                activePlayer.play()
                isPlaying = true
            }
            flashPlayIndicator()
        }
    }

    func updateScrubbing(to targetSeconds: Double) {
        if !isScrubbing {
            isScrubbing = true
            wasPlayingBeforeScrub = isPlaying
            player?.pause()
            isPlaying = false
        }
        currentTime = targetSeconds
        requestPreciseSeek(to: targetSeconds)
    }

    func finishScrubbing(at seconds: Double) {
        currentTime = seconds
        guard !isTornDown, let activePlayer = player else {
            isScrubbing = false
            return
        }
        pendingSeekTime = nil
        let shouldResume = wasPlayingBeforeScrub
        let cmTime = CMTime(seconds: seconds, preferredTimescale: 600)
        activePlayer.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak activePlayer] _ in
            Task { @MainActor [weak self, weak activePlayer] in
                guard let self, let activePlayer, !self.isTornDown, self.player === activePlayer else { return }
                self.isSeekInFlight = false
                self.isScrubbing = false
                if shouldResume {
                    if self.totalDuration > 0 && seconds >= self.totalDuration - 0.08 {
                        activePlayer.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak activePlayer] _ in
                            Task { @MainActor [weak self, weak activePlayer] in
                                guard let self, let activePlayer, !self.isTornDown, self.player === activePlayer else { return }
                                self.currentTime = 0
                                activePlayer.play()
                                self.isPlaying = true
                            }
                        }
                    } else {
                        activePlayer.play()
                        self.isPlaying = true
                    }
                }
            }
        }
    }

    private func requestPreciseSeek(to seconds: Double) {
        guard !isTornDown, let activePlayer = player else { return }
        if isSeekInFlight {
            pendingSeekTime = seconds
            return
        }
        isSeekInFlight = true
        let cmTime = CMTime(seconds: seconds, preferredTimescale: 600)
        activePlayer.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak activePlayer] _ in
            Task { @MainActor [weak self, weak activePlayer] in
                guard let self, let activePlayer, !self.isTornDown, self.player === activePlayer else { return }
                self.isSeekInFlight = false
                if let next = self.pendingSeekTime {
                    self.pendingSeekTime = nil
                    self.requestPreciseSeek(to: next)
                }
            }
        }
    }

    private func flashPlayIndicator() {
        playOverlayOpacity = 0.75
        withAnimation(.easeOut(duration: 0.45)) {
            playOverlayOpacity = 0.0
        }
    }
}

/// Full-screen post-take review player with:
/// - Automatic camera pause & forced iPhone speaker routing (fixes silent playback when DJI USB-C RX is connected)
/// - Frame-accurate custom high-hit-area scrubber (zero-tolerance seek with live frame preview)
/// - Two-action shoot-loop footer: Delete & Retake / Keep & Continue Shooting (Iron Rule #11)
/// - Safe deletion handling (cancelling iOS Photos delete prompt keeps the review view open)
/// - Explicit load error state with Retry & Back actions (never spins forever)
struct LastClipPlayerView: View {
    let clip: RecordedClipInfo
    let scriptTitle: String?
    let fetchAsset: () async -> AVAsset?
    let onEnterPlayback: () -> Void
    let onExitPlayback: () -> Void
    /// Returns `true` ONLY when the clip was actually deleted from Photos.
    let onDelete: () async -> Bool

    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = ClipPlayerController()
    @State private var isDeleting: Bool = false
    @State private var reloadTrigger: Int = 0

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

                switch controller.loadState {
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
                    if let player = controller.player {
                        PureAVPlayerLayerView(player: player)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                controller.togglePlayPause()
                            }

                        // Subtle center play/pause state flash
                        Image(systemName: controller.isPlaying ? "play.fill" : "pause.fill")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 72, height: 72)
                            .background(Color.black.opacity(0.5))
                            .clipShape(Circle())
                            .opacity(controller.isPlaying ? controller.playOverlayOpacity : 0.88)
                            .allowsHitTesting(false)
                            .animation(.easeOut(duration: 0.18), value: controller.isPlaying)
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
            if case .ready = controller.loadState {
                precisionScrubberBar
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 6)
            }

            // Bottom 2-Button Shoot Loop Action Dock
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
            controller.teardown()
            onExitPlayback()
        }
        .task(id: reloadTrigger) {
            await controller.loadClipAsset(fetchAsset: fetchAsset, fallbackDuration: clip.duration)
        }
    }

    // MARK: - Custom High-Hit-Area Precision Scrubber
    private var precisionScrubberBar: some View {
        let safeDuration = max(controller.totalDuration, 0.01)
        let progress = min(max(controller.currentTime / safeDuration, 0.0), 1.0)

        return VStack(spacing: 4) {
            HStack(spacing: 12) {
                // Play / Pause Button (44x44 touch target)
                Button {
                    controller.togglePlayPause()
                } label: {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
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
                    let isScrubbing = controller.isScrubbing

                    ZStack(alignment: .leading) {
                        Color.clear
                            .frame(height: 48)
                            .contentShape(Rectangle())

                        Capsule()
                            .fill(Color.white.opacity(0.24))
                            .frame(height: isScrubbing ? 7 : 5)

                        Capsule()
                            .fill(Color.yellow)
                            .frame(width: max(0, thumbX), height: isScrubbing ? 7 : 5)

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
                                let ratio = min(max(Double(value.location.x / trackWidth), 0.0), 1.0)
                                controller.updateScrubbing(to: ratio * safeDuration)
                            }
                            .onEnded { value in
                                let ratio = min(max(Double(value.location.x / trackWidth), 0.0), 1.0)
                                controller.finishScrubbing(at: ratio * safeDuration)
                            }
                    )
                }
                .frame(height: 48)
            }

            // Precise Timestamp Row
            HStack {
                Text(TimecodeFormatter.formatPreciseTime(controller.currentTime))
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(controller.isScrubbing ? .yellow : .white.opacity(0.92))
                Spacer()
                if controller.isScrubbing {
                    Text("逐帧精准预览")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.yellow.opacity(0.9))
                    Spacer()
                }
                Text(TimecodeFormatter.formatPreciseTime(controller.totalDuration))
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.62))
            }
            .padding(.leading, 56)
        }
    }

    // MARK: - Bottom 2-Button Action Dock
    private var bottomActionDock: some View {
        HStack(spacing: 10) {
            // 1. Delete & Retake (only dismisses if Photos deletion actually succeeded)
            Button {
                guard !isDeleting else { return }
                isDeleting = true
                controller.pause()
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

            // 2. Keep & Continue Shooting
            Button {
                stopPlaybackAndDismiss()
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 15, weight: .bold))
                    Text("保留并继续")
                        .font(.system(size: 13, weight: .bold))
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
        }
    }

    private func stopPlaybackAndDismiss() {
        controller.teardown()
        dismiss()
    }
}

// MARK: - Lightweight Edge-to-Edge AVPlayerLayer Container (Shared by LastClipPlayerView & HurricaneMediaHubView)
struct PureAVPlayerLayerView: UIViewRepresentable {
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

final class PlayerLayerContainerUIView: UIView {
    override class var layerClass: AnyClass {
        AVPlayerLayer.self
    }

    var playerLayer: AVPlayerLayer {
        (layer as? AVPlayerLayer) ?? AVPlayerLayer()
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

#Preview("LastClipPlayerView - Failed State") {
    LastClipPlayerView(
        clip: RecordedClipInfo(
            id: "preview-clip",
            tempFileURL: nil,
            thumbnail: nil,
            duration: 12.4,
            recordedAt: Date()
        ),
        scriptTitle: "哈药钙铁锌 · 钩子口播",
        fetchAsset: { nil },
        onEnterPlayback: {},
        onExitPlayback: {},
        onDelete: { false }
    )
}
