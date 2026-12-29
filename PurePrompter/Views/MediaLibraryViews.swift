import SwiftUI
import Photos
import PhotosUI
import AVFoundation
import UIKit

enum MediaHubLaunchMode: Identifiable, Equatable {
    case player(initialClipID: String?, fallbackClip: RecordedClipInfo?)
    case grid(initialScope: MediaLibraryScope)

    var id: String {
        switch self {
        case .player(let clipID, let fallback):
            return "player_\(clipID ?? fallback?.id ?? "latest")"
        case .grid(let scope):
            return "grid_\(scope.rawValue)"
        }
    }
}

private struct ExportSharePayload: Identifiable {
    let id = UUID()
    let urls: [URL]
}

private struct MediaShareActivitySheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Formats short thumbnail durations like `0:15`, `1:05`, or `1:02:05` matching Hurricane Camera / iOS Photos.
enum GalleryDurationFormatter {
    static func formatCompact(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = max(0, Int(seconds.rounded()))
        let hrs = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }
}

/// Cached square thumbnail cell backed by `PHCachingImageManager` with automatic request cancellation on scroll.
private struct CachedAssetThumbnailView: View {
    let localIdentifier: String
    let fallbackImage: UIImage?
    let photoManager: PhotoLibraryManager
    var targetPixelSize: CGSize = CGSize(width: 220, height: 220)

    @State private var loadedImage: UIImage?

    var body: some View {
        ZStack {
            Color(white: 0.11)

            if let img = loadedImage ?? fallbackImage {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "video.fill")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.white.opacity(0.28))
            }
        }
        .task(id: localIdentifier) {
            if loadedImage != nil {
                return
            }
            let fetched = await photoManager.requestThumbnailImage(
                forLocalIdentifier: localIdentifier,
                targetSize: targetPixelSize
            )
            if !Task.isCancelled, let fetched {
                loadedImage = fetched
            }
        }
    }
}

/// Unified Hurricane-style Media Hub (FEAT-11):
/// Combines the Fullscreen Filmstrip Video Player and the 5-Column Edge-to-Edge Media Library Grid
/// inside a single playback session so camera hardware pauses ONCE on entry and restores 1:1 optical state ONCE on exit.
struct HurricaneMediaHubView: View {
    private enum ActiveSurface: Equatable {
        case player
        case grid
    }

    let launchMode: MediaHubLaunchMode
    @ObservedObject var photoManager: PhotoLibraryManager
    @ObservedObject var clipStore: ClipLibraryStore
    let onEnterPlayback: () -> Void
    let onExitPlayback: () -> Void
    let onOpenSystemSettings: () -> Void
    let onShowLimitedDeleteAlert: () -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var playerController = ClipPlayerController()

    @State private var surface: ActiveSurface = .player
    @State private var scope: MediaLibraryScope = .currentSession
    @State private var clips: [MediaLibraryClipItem] = []
    @State private var totalAssetCount: Int = 0
    @State private var hasMoreSystemAssets: Bool = false
    @State private var systemFetchLimit: Int = 250
    @State private var isLoadingLibrary: Bool = true
    @State private var authStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)

    @State private var activeClipID: String?
    @State private var showSpecPopover: Bool = false
    @State private var isMultiSelecting: Bool = false
    @State private var selectedIDs: Set<String> = []
    @State private var isPerformingMutation: Bool = false
    @State private var isPreparingExport: Bool = false
    @State private var sharePayload: ExportSharePayload?
    @State private var hubToast: String?
    @State private var hubToastTask: Task<Void, Never>?
    @State private var playerReloadNonce: Int = 0
    @State private var isPressingFast2x: Bool = false

    private static let opticalGreen = Color(red: 48.0 / 255.0, green: 209.0 / 255.0, blue: 88.0 / 255.0)
    private static let fiveColumns: [GridItem] = Array(
        repeating: GridItem(.flexible(), spacing: 1.5),
        count: 5
    )

    private var activeClipIndex: Int? {
        guard let activeClipID else { return clips.isEmpty ? nil : 0 }
        return clips.firstIndex(where: { $0.id == activeClipID })
    }

    private var activeClip: MediaLibraryClipItem? {
        if let idx = activeClipIndex, clips.indices.contains(idx) {
            return clips[idx]
        }
        return clips.first
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch surface {
            case .player:
                filmstripPlayerSurface
                    .transition(.opacity)
            case .grid:
                fiveColumnGridSurface
                    .transition(.opacity)
            }

            if let hubToast {
                VStack {
                    Text(hubToast)
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .foregroundColor(.white)
                        .padding(.horizontal, 15)
                        .padding(.vertical, 8)
                        .liquidGlassCapsule(tint: Color.black.opacity(0.55))
                        .padding(.top, 58)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.opacity.combined(with: .move(edge: .top)))
                .zIndex(50)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            onEnterPlayback()
            bootstrapInitialState()
        }
        .onDisappear {
            hubToastTask?.cancel()
            playerController.teardown()
            onExitPlayback()
        }
        .sheet(item: $sharePayload) { payload in
            MediaShareActivitySheet(activityItems: payload.urls)
        }
    }

    // MARK: - Initialization & Data Loading

    private func bootstrapInitialState() {
        switch launchMode {
        case .player(let initialClipID, let fallback):
            surface = .player
            activeClipID = initialClipID ?? fallback?.id
            if let fallback {
                let meta = clipStore.meta(for: fallback.id)
                let seed = MediaLibraryClipItem(
                    id: fallback.id,
                    creationDate: fallback.recordedAt,
                    duration: fallback.duration,
                    pixelWidth: 2160,
                    pixelHeight: 3840,
                    isFavorite: false,
                    scriptTitle: meta?.scriptTitle,
                    resolutionBadge: meta?.resolutionLabel?.replacingOccurrences(of: " SDR", with: "") ?? "4K",
                    lensLabel: meta?.lensLabel,
                    tempFileURL: fallback.tempFileURL,
                    fallbackThumbnail: fallback.thumbnail
                )
                clips = [seed]
                totalAssetCount = 1
            }
            let hasToday = !clipStore.localIdentifiers().isEmpty || fallback != nil
            scope = hasToday ? .currentSession : .systemVideos

        case .grid(let initialScope):
            surface = .grid
            let hasToday = !clipStore.localIdentifiers().isEmpty || photoManager.lastClip != nil
            if initialScope == .currentSession && !hasToday {
                scope = !clipStore.allAppLocalIdentifiers().isEmpty ? .appLibrary : .systemVideos
            } else {
                scope = initialScope
            }
        }

        Task {
            let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if current == .notDetermined {
                _ = await photoManager.requestPermissionIfNeeded()
            }
            let updatedStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            await MainActor.run {
                authStatus = updatedStatus
            }
            await reloadClips(preserveSelection: true)
        }
    }

    private func reloadClips(preserveSelection: Bool) async {
        await MainActor.run {
            isLoadingLibrary = true
        }
        let snapshot = await photoManager.queryMediaLibrary(
            scope: scope,
            clipStore: clipStore,
            systemFetchLimit: systemFetchLimit
        )
        await MainActor.run {
            isLoadingLibrary = false
            // If launched into player for a freshly saved clip before Photos query indexes it, keep fallback item
            if snapshot.items.isEmpty,
               case .player(_, let fallback) = launchMode,
               let fallback,
               scope == .currentSession {
                let meta = clipStore.meta(for: fallback.id)
                clips = [
                    MediaLibraryClipItem(
                        id: fallback.id,
                        creationDate: fallback.recordedAt,
                        duration: fallback.duration,
                        pixelWidth: 2160,
                        pixelHeight: 3840,
                        isFavorite: false,
                        scriptTitle: meta?.scriptTitle,
                        resolutionBadge: meta?.resolutionLabel?.replacingOccurrences(of: " SDR", with: "") ?? "4K",
                        lensLabel: meta?.lensLabel,
                        tempFileURL: fallback.tempFileURL,
                        fallbackThumbnail: fallback.thumbnail
                    )
                ]
                totalAssetCount = 1
                hasMoreSystemAssets = false
            } else {
                clips = snapshot.items
                totalAssetCount = snapshot.totalAssetCount
                hasMoreSystemAssets = snapshot.hasMoreSystemAssets
            }

            if preserveSelection, let currentID = activeClipID, clips.contains(where: { $0.id == currentID }) {
                // Keep activeClipID
            } else {
                activeClipID = clips.first?.id
            }

            if surface == .player && clips.isEmpty {
                surface = .grid
                playerController.pause()
            }
        }
    }

    // MARK: - Surface 1: Hurricane Fullscreen Filmstrip Player

    private var filmstripPlayerSurface: some View {
        let current = activeClip

        return VStack(spacing: 0) {
            // Upper Full-Bleed Video Stage + Top Header + Dual-Pill Scrubber
            ZStack {
                Color.black

                if let current {
                    switch playerController.loadState {
                    case .loading:
                        ZStack {
                            if let thumb = current.fallbackThumbnail {
                                Image(uiImage: thumb)
                                    .resizable()
                                    .scaledToFit()
                                    .opacity(0.45)
                            }
                            ProgressView()
                                .scaleEffect(1.15)
                                .tint(.white)
                        }

                    case .ready:
                        if let avPlayer = playerController.player {
                            PureAVPlayerLayerView(player: avPlayer)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if showSpecPopover {
                                        withAnimation(.easeOut(duration: 0.16)) {
                                            showSpecPopover = false
                                        }
                                    } else {
                                        playerController.togglePlayPause()
                                    }
                                }
                                .onLongPressGesture(
                                    minimumDuration: 0.24,
                                    maximumDistance: 28,
                                    pressing: { pressing in
                                        if pressing {
                                            // Wait for minimumDuration completion before engaging 2x; release restores 1x
                                        } else if isPressingFast2x {
                                            isPressingFast2x = false
                                            playerController.setFastForward2x(false)
                                        }
                                    },
                                    perform: {
                                        isPressingFast2x = true
                                        playerController.setFastForward2x(true)
                                    }
                                )
                                .gesture(
                                    DragGesture(minimumDistance: 28)
                                        .onEnded { value in
                                            if value.translation.height > 78
                                                && abs(value.translation.height) > abs(value.translation.width) * 1.4 {
                                                closeHubToCamera()
                                            }
                                        }
                                )

                            if !playerController.isPlaying && !playerController.isScrubbing {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 28, weight: .bold))
                                    .foregroundColor(.white)
                                    .frame(width: 62, height: 62)
                                    .liquidGlassCircle(tint: Color.black.opacity(0.45))
                                    .allowsHitTesting(false)
                            }
                        }

                    case .failed(let errText):
                        VStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 34))
                                .foregroundColor(AppleNativeTheme.cameraYellow)
                            Text("无法读取该视频")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundColor(.white)
                            Text(errText)
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.72))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 28)
                            Button("重试加载") {
                                playerReloadNonce += 1
                            }
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 18)
                            .frame(height: 36)
                            .background(AppleNativeTheme.cameraYellow)
                            .clipShape(Capsule())
                        }
                    }
                }

                // Top Translucent Header: `< 资源库` | Date + Time/Spec | `ⓘ`
                VStack(spacing: 0) {
                    HStack(alignment: .center, spacing: 8) {
                        Button {
                            playerController.setFastForward2x(false)
                            playerController.pause()
                            showSpecPopover = false
                            withAnimation(.easeInOut(duration: 0.2)) {
                                surface = .grid
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 13, weight: .bold))
                                Text("资源库")
                                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                            }
                            .foregroundColor(.white)
                            .padding(.horizontal, 13)
                            .frame(height: 36)
                            .liquidGlassCapsule(tint: Color.black.opacity(0.38))
                        }
                        .buttonStyle(.plain)

                        Spacer(minLength: 4)

                        if let current {
                            VStack(spacing: 1.5) {
                                Text(current.formattedDateHeader)
                                    .font(.system(size: 15, weight: .bold, design: .rounded))
                                    .foregroundColor(.white)
                                Text(current.formattedTimeAndSpecSubtitle)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(.white.opacity(0.75))
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 4)

                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                showSpecPopover.toggle()
                            }
                        } label: {
                            Image(systemName: "info.circle")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(showSpecPopover ? AppleNativeTheme.cameraYellow : .white)
                                .frame(width: 36, height: 36)
                                .liquidGlassCircle(
                                    tint: Color.black.opacity(0.38),
                                    isHighlighted: showSpecPopover
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .padding(.bottom, 16)
                    .background(
                        LinearGradient(
                            colors: [Color.black.opacity(0.72), Color.black.opacity(0.28), Color.clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    if playerController.isFastForward2x {
                        HStack(spacing: 5) {
                            Image(systemName: "forward.fill")
                                .font(.system(size: 11, weight: .bold))
                            Text("2.0x 倍速快审中")
                                .font(.system(size: 12, weight: .heavy, design: .rounded))
                        }
                        .foregroundColor(.black)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(AppleNativeTheme.cameraYellow)
                        .clipShape(Capsule())
                        .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
                        .padding(.top, 4)
                    }

                    if showSpecPopover, let current {
                        HStack {
                            Spacer()
                            VStack(alignment: .leading, spacing: 4) {
                                if let scriptTitle = current.scriptTitle, !scriptTitle.isEmpty {
                                    Text(scriptTitle)
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundColor(AppleNativeTheme.cameraYellow)
                                        .lineLimit(1)
                                }
                                Text("\(current.dimensionsText) · \(current.resolutionBadge) · HEVC SDR")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundColor(.white.opacity(0.9))
                                if let lens = current.lensLabel, !lens.isEmpty {
                                    Text("拍摄焦段：\(lens) · 时长 \(TimecodeFormatter.formatClipDuration(current.duration))")
                                        .font(.system(size: 11))
                                        .foregroundColor(.white.opacity(0.75))
                                }
                                HStack(spacing: 4) {
                                    Image(systemName: "speaker.wave.2.fill")
                                        .font(.system(size: 10, weight: .bold))
                                    Text("已强制切换手机扬声器外放")
                                        .font(.system(size: 10.5, weight: .semibold))
                                }
                                .foregroundColor(Self.opticalGreen)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .liquidGlassCard(cornerRadius: 16, tint: Color.black.opacity(0.62))
                            .padding(.trailing, 14)
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing)))
                    }

                    Spacer()

                    // Hurricane Dual-Pill Scrubber Dock hovering directly above bottom frosted sheet
                    if current != nil {
                        dualPillScrubberBar
                            .padding(.horizontal, 12)
                            .padding(.bottom, 10)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            // Bottom Frosted Liquid Glass Drawer: Horizontal Centered Filmstrip + 4 Shoot-Loop Actions
            bottomFilmstripDrawer
        }
        .task(id: "\(activeClip?.id ?? "none")_\(playerReloadNonce)") {
            guard let target = activeClip else { return }
            let targetID = target.id
            let tempURL = target.tempFileURL
            await playerController.loadClipAsset(
                fetchAsset: {
                    await photoManager.fetchAVAsset(localIdentifier: targetID, tempFileURL: tempURL)
                },
                fallbackDuration: target.duration
            )
        }
    }

    private var dualPillScrubberBar: some View {
        let safeDuration = max(playerController.totalDuration, activeClip?.duration ?? 0.1, 0.05)
        let progress = min(max(playerController.currentTime / safeDuration, 0.0), 1.0)

        return HStack(spacing: 8) {
            // Left Rounded Dark Frosted Play/Pause Pill
            Button {
                playerController.togglePlayPause()
            } label: {
                Image(systemName: playerController.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(.white)
                    .frame(width: 50, height: 38)
                    .background(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .fill(.ultraThinMaterial)
                            .overlay(
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .fill(Color.black.opacity(0.46))
                            )
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
                    )
            }
            .buttonStyle(.plain)

            // Right Rounded Dark Frosted Scrubber Track Pill
            HStack(spacing: 10) {
                GeometryReader { proxy in
                    let trackW = max(1, proxy.size.width)
                    let fillW = trackW * CGFloat(progress)
                    let scrubbing = playerController.isScrubbing

                    ZStack(alignment: .leading) {
                        Color.clear
                            .frame(height: 38)
                            .contentShape(Rectangle())

                        Capsule()
                            .fill(Color.white.opacity(0.26))
                            .frame(height: scrubbing ? 6.5 : 4.5)

                        Capsule()
                            .fill(Color.white)
                            .frame(width: max(4, fillW), height: scrubbing ? 6.5 : 4.5)
                    }
                    .frame(height: 38)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let ratio = min(max(Double(value.location.x / trackW), 0.0), 1.0)
                                playerController.updateScrubbing(to: ratio * safeDuration)
                            }
                            .onEnded { value in
                                let ratio = min(max(Double(value.location.x / trackW), 0.0), 1.0)
                                playerController.finishScrubbing(at: ratio * safeDuration)
                            }
                    )
                }
                .frame(height: 38)

                Text("\(GalleryDurationFormatter.formatCompact(playerController.currentTime))/\(GalleryDurationFormatter.formatCompact(safeDuration))")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(playerController.isScrubbing ? AppleNativeTheme.cameraYellow : .white.opacity(0.82))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 14)
            .frame(height: 38)
            .background(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .fill(Color.black.opacity(0.46))
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8)
            )
        }
    }

    private var bottomFilmstripDrawer: some View {
        let current = activeClip

        return VStack(spacing: 14) {
            // Row 1: Horizontal Centered Filmstrip Carousel
            ScrollViewReader { scrollProxy in
                GeometryReader { geo in
                    let sideInset = max(24, (geo.size.width - 46) * 0.5)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 5) {
                            ForEach(clips) { item in
                                let isCurrent = (item.id == current?.id)
                                Button {
                                    guard activeClipID != item.id else { return }
                                    let gen = UISelectionFeedbackGenerator()
                                    gen.selectionChanged()
                                    withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
                                        activeClipID = item.id
                                    }
                                } label: {
                                    ZStack(alignment: .topTrailing) {
                                        CachedAssetThumbnailView(
                                            localIdentifier: item.id,
                                            fallbackImage: item.fallbackThumbnail,
                                            photoManager: photoManager,
                                            targetPixelSize: CGSize(width: 140, height: 180)
                                        )
                                        .frame(
                                            width: isCurrent ? 44 : 32,
                                            height: isCurrent ? 58 : 48
                                        )
                                        .clipShape(RoundedRectangle(cornerRadius: isCurrent ? 8 : 6, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: isCurrent ? 8 : 6, style: .continuous)
                                                .strokeBorder(
                                                    isCurrent ? Color.white : Color.white.opacity(0.14),
                                                    lineWidth: isCurrent ? 2.0 : 0.6
                                                )
                                        )
                                        .opacity(isCurrent ? 1.0 : 0.76)

                                        if item.isFavorite {
                                            Image(systemName: "star.fill")
                                                .font(.system(size: 8, weight: .bold))
                                                .foregroundColor(AppleNativeTheme.cameraYellow)
                                                .shadow(color: .black.opacity(0.7), radius: 1.5)
                                                .padding(3)
                                        }
                                    }
                                    .padding(.horizontal, isCurrent ? 6 : 0)
                                }
                                .buttonStyle(.plain)
                                .id(item.id)
                            }
                        }
                        .padding(.horizontal, sideInset)
                    }
                    .onAppear {
                        if let id = current?.id {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                scrollProxy.scrollTo(id, anchor: .center)
                            }
                        }
                    }
                    .onChange(of: current?.id) { _, nextID in
                        guard let nextID else { return }
                        withAnimation(.easeInOut(duration: 0.22)) {
                            scrollProxy.scrollTo(nextID, anchor: .center)
                        }
                    }
                }
                .frame(height: 62)
            }

            // Row 2: 4 Circular Liquid Glass Shoot-Loop Action Buttons
            HStack(spacing: 0) {
                playerActionButton(
                    icon: "trash",
                    title: isPerformingMutation ? "删除中" : "删除",
                    iconColor: .white
                ) {
                    Task { await deleteActiveClipAndAdvance() }
                }
                .disabled(isPerformingMutation || current == nil)

                playerActionButton(
                    icon: "camera",
                    title: "返回拍摄",
                    iconColor: .white
                ) {
                    closeHubToCamera()
                }

                playerActionButton(
                    icon: (current?.isFavorite == true) ? "star.fill" : "star",
                    title: (current?.isFavorite == true) ? "已标佳片" : "标为佳片",
                    iconColor: (current?.isFavorite == true) ? AppleNativeTheme.cameraYellow : .white,
                    isHighlighted: current?.isFavorite == true
                ) {
                    Task { await toggleFavoriteOnActiveClip() }
                }
                .disabled(current == nil)

                playerActionButton(
                    icon: "square.and.arrow.up",
                    title: isPreparingExport ? "准备中" : "导出",
                    iconColor: .white
                ) {
                    if let id = current?.id {
                        Task { await exportClips(ids: [id]) }
                    }
                }
                .disabled(isPreparingExport || current == nil)
            }
            .padding(.horizontal, 8)
        }
        .padding(.top, 14)
        .padding(.bottom, 16)
        .background(
            UnevenRoundedRectangle(
                topLeadingRadius: 24,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: 24,
                style: .continuous
            )
            .fill(.ultraThinMaterial)
            .overlay(
                UnevenRoundedRectangle(
                    topLeadingRadius: 24,
                    bottomLeadingRadius: 0,
                    bottomTrailingRadius: 0,
                    topTrailingRadius: 24,
                    style: .continuous
                )
                .fill(
                    LinearGradient(
                        colors: [Color.black.opacity(0.42), Color.black.opacity(0.84)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            )
            .overlay(alignment: .top) {
                Capsule()
                    .fill(Color.white.opacity(0.18))
                    .frame(height: 0.8)
                    .padding(.horizontal, 12)
            }
            .ignoresSafeArea(edges: .bottom)
        )
    }

    private func playerActionButton(
        icon: String,
        title: String,
        iconColor: Color,
        isHighlighted: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(isHighlighted ? .black : iconColor)
                    .frame(width: 42, height: 42)
                    .liquidGlassCircle(
                        tint: Color.white.opacity(0.10),
                        isHighlighted: isHighlighted,
                        highlightColor: AppleNativeTheme.cameraYellow
                    )

                Text(title)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundColor(isHighlighted ? AppleNativeTheme.cameraYellow : .white.opacity(0.88))
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Surface 2: Hurricane 5-Column Edge-to-Edge Media Library Grid

    private var fiveColumnGridSurface: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                // Top Header Bar (Exact Hurricane Screenshot 1 Layout: Down chevron | Title + Count | Select pill)
                HStack(alignment: .center) {
                    Button {
                        closeHubToCamera()
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 38, height: 38)
                            .liquidGlassCircle(tint: Color.white.opacity(0.10))
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    VStack(spacing: 1.5) {
                        Text(scope == .currentSession ? "本场实拍 (\(clipStore.todaySessionDate))" : scope.title)
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .foregroundColor(.white)
                        Text("\(totalAssetCount.formatted()) 个项目")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(.white.opacity(0.56))
                    }

                    Spacer()

                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isMultiSelecting.toggle()
                            selectedIDs.removeAll()
                        }
                    } label: {
                        Text(isMultiSelecting ? "取消" : "选择")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundColor(isMultiSelecting ? .black : .white)
                            .padding(.horizontal, 14)
                            .frame(height: 34)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(isMultiSelecting ? AppleNativeTheme.cameraYellow : Color.white.opacity(0.12))
                            )
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(isMultiSelecting ? Color.clear : Color.white.opacity(0.15), lineWidth: 0.8)
                            )
                    }
                    .buttonStyle(.plain)
                    .opacity(clips.isEmpty ? 0.35 : 1.0)
                    .disabled(clips.isEmpty && !isMultiSelecting)
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 10)
                .background(Color.black)

                if authStatus == .limited {
                    limitedAccessNoticeBar
                }

                if authStatus == .denied || authStatus == .restricted {
                    photosPermissionDeniedState
                } else if isLoadingLibrary && clips.isEmpty {
                    Spacer()
                    ProgressView("正在读取片库...")
                        .tint(.white)
                        .foregroundColor(.white.opacity(0.75))
                    Spacer()
                } else if clips.isEmpty {
                    emptyScopeView
                } else {
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVGrid(columns: Self.fiveColumns, spacing: 1.5) {
                            ForEach(Array(clips.enumerated()), id: \.element.id) { idx, item in
                                gridCell(for: item)
                                    .onAppear {
                                        if scope == .systemVideos
                                            && hasMoreSystemAssets
                                            && idx >= clips.count - 25 {
                                            loadNextSystemPage()
                                        }
                                    }
                            }
                        }
                        .padding(.bottom, 104)
                    }
                }
            }

            // Bottom Floating Frosted Liquid Glass Tab / Batch Action Capsule
            floatingBottomCapsuleBar
                .padding(.horizontal, 18)
                .padding(.bottom, 14)
        }
    }

    private func gridCell(for item: MediaLibraryClipItem) -> some View {
        let isSelected = selectedIDs.contains(item.id)

        return GeometryReader { geo in
            let side = geo.size.width
            ZStack {
                CachedAssetThumbnailView(
                    localIdentifier: item.id,
                    fallbackImage: item.fallbackThumbnail,
                    photoManager: photoManager,
                    targetPixelSize: CGSize(width: 220, height: 220)
                )
                .frame(width: side, height: side)
                .clipped()
                .scaleEffect(isMultiSelecting && isSelected ? 0.91 : 1.0)
                .opacity(isMultiSelecting && isSelected ? 0.78 : 1.0)

                // Subtle bottom readability gradient for duration label
                VStack {
                    Spacer()
                    LinearGradient(
                        colors: [Color.clear, Color.black.opacity(0.65)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 22)
                }

                // Bottom-right compact white duration label (`0:15`, `0:07`)
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(GalleryDurationFormatter.formatCompact(item.duration))
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(.white)
                            .shadow(color: .black.opacity(0.75), radius: 2, x: 0, y: 1)
                            .padding(.trailing, 4)
                            .padding(.bottom, 3)
                    }
                }

                // Top-left gold favorite star + Top-right multi-select checkmark
                VStack {
                    HStack {
                        if item.isFavorite {
                            Image(systemName: "star.fill")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(AppleNativeTheme.cameraYellow)
                                .shadow(color: .black.opacity(0.75), radius: 2)
                                .padding(4)
                        }
                        Spacer()
                        if isMultiSelecting {
                            ZStack {
                                Circle()
                                    .fill(isSelected ? Self.opticalGreen : Color.black.opacity(0.42))
                                    .frame(width: 20, height: 20)
                                Circle()
                                    .strokeBorder(isSelected ? Self.opticalGreen : Color.white.opacity(0.85), lineWidth: 1.4)
                                    .frame(width: 20, height: 20)
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10.5, weight: .heavy))
                                        .foregroundColor(.black)
                                }
                            }
                            .padding(4)
                        }
                    }
                    Spacer()
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if isMultiSelecting {
                    if selectedIDs.contains(item.id) {
                        selectedIDs.remove(item.id)
                    } else {
                        selectedIDs.insert(item.id)
                    }
                } else {
                    activeClipID = item.id
                    withAnimation(.easeInOut(duration: 0.2)) {
                        surface = .player
                    }
                }
            }
        }
        .aspectRatio(1.0, contentMode: .fit)
    }

    private var floatingBottomCapsuleBar: some View {
        Group {
            if isMultiSelecting {
                HStack {
                    Button {
                        let ids = Array(selectedIDs)
                        guard !ids.isEmpty else {
                            showHubToast("请先点击视频缩略图勾选")
                            return
                        }
                        Task { await exportClips(ids: ids) }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 13, weight: .bold))
                            Text(isPreparingExport ? "准备中..." : "导出")
                                .font(.system(size: 13, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 38)
                        .background(Color.white.opacity(0.14))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(selectedIDs.isEmpty || isPreparingExport)
                    .opacity(selectedIDs.isEmpty ? 0.45 : 1.0)

                    Spacer()

                    Text("已选 \(selectedIDs.count) 项")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(.white.opacity(0.92))

                    Spacer()

                    Button {
                        let ids = Array(selectedIDs)
                        guard !ids.isEmpty else { return }
                        Task { await batchDeleteSelectedClips(ids: ids) }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "trash.fill")
                                .font(.system(size: 13, weight: .bold))
                            Text(isPerformingMutation ? "删除中" : "删除")
                                .font(.system(size: 13, weight: .bold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 38)
                        .background(Color.red.opacity(0.85))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(selectedIDs.isEmpty || isPerformingMutation)
                    .opacity(selectedIDs.isEmpty ? 0.45 : 1.0)
                }
                .padding(.horizontal, 12)
                .frame(height: 58)
            } else {
                HStack(spacing: 4) {
                    ForEach(MediaLibraryScope.allCases) { tab in
                        let isSelected = (scope == tab)
                        Button {
                            guard scope != tab else { return }
                            scope = tab
                            systemFetchLimit = 250
                            Task { await reloadClips(preserveSelection: false) }
                        } label: {
                            VStack(spacing: 3) {
                                Image(systemName: tab.iconName)
                                    .font(.system(size: 15, weight: isSelected ? .bold : .medium))
                                Text(tab.title)
                                    .font(.system(size: 10.5, weight: isSelected ? .bold : .medium, design: .rounded))
                            }
                            .foregroundColor(isSelected ? Self.opticalGreen : .white.opacity(0.82))
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(isSelected ? Color.black.opacity(0.46) : Color.clear)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 5)
                .frame(height: 58)
            }
        }
        .background(
            Capsule(style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    Capsule(style: .continuous)
                        .fill(Color(red: 0.12, green: 0.10, blue: 0.10).opacity(0.44))
                )
        )
        .clipShape(Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(AppleNativeTheme.glassSpecularRim, lineWidth: 0.85)
        )
        .shadow(color: .black.opacity(0.5), radius: 18, x: 0, y: 8)
    }

    private var limitedAccessNoticeBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(AppleNativeTheme.cameraYellow)
            Text("当前为「有限相册访问」，仅显示已授权视频")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.white.opacity(0.85))
                .lineLimit(1)
            Spacer(minLength: 4)
            Button("选择更多") {
                presentSystemLimitedPicker()
            }
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(.black)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(AppleNativeTheme.cameraYellow)
            .clipShape(Capsule())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.08))
    }

    private var photosPermissionDeniedState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 40))
                .foregroundColor(AppleNativeTheme.cameraYellow)
            Text("尚未开启相册访问权限")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(.white)
            Text("开启「设置 → 原感相机 → 照片 → 完全访问」后，即可在此使用 5 列高密图库与胶片带快审。")
                .font(.system(size: 12.5))
                .foregroundColor(.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
            Button("前往系统设置") {
                onOpenSystemSettings()
            }
            .font(.system(size: 13.5, weight: .bold))
            .foregroundColor(.black)
            .padding(.horizontal, 20)
            .frame(height: 40)
            .background(AppleNativeTheme.cameraYellow)
            .clipShape(Capsule())
            Spacer()
        }
    }

    private var emptyScopeView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: scope.iconName)
                .font(.system(size: 38))
                .foregroundColor(.white.opacity(0.35))
            Text(scope == .currentSession ? "今日（\(clipStore.todaySessionDate)）尚未拍摄新短片" : "当前分类下暂无视频")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.white.opacity(0.85))
            if scope != .systemVideos {
                Button("查看系统相册全部视频") {
                    scope = .systemVideos
                    Task { await reloadClips(preserveSelection: false) }
                }
                .font(.system(size: 12.5, weight: .bold))
                .foregroundColor(Self.opticalGreen)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .liquidGlassCapsule()
            }
            Spacer()
        }
        .padding(.bottom, 50)
    }

    // MARK: - Actions

    private func loadNextSystemPage() {
        guard !isLoadingLibrary && hasMoreSystemAssets else { return }
        systemFetchLimit += 250
        Task { await reloadClips(preserveSelection: true) }
    }

    private func deleteActiveClipAndAdvance() async {
        guard !isPerformingMutation, let target = activeClip else { return }
        let currentIdx = activeClipIndex ?? 0
        await MainActor.run {
            isPerformingMutation = true
            playerController.pause()
        }

        let result = await photoManager.deleteClips(localIdentifiers: [target.id], clipStore: clipStore)
        await MainActor.run {
            isPerformingMutation = false
            switch result {
            case .deleted:
                clips.removeAll { $0.id == target.id }
                totalAssetCount = max(0, totalAssetCount - 1)
                if clips.isEmpty {
                    closeHubToCamera()
                } else {
                    let nextIdx = min(currentIdx, clips.count - 1)
                    activeClipID = clips[nextIdx].id
                    showHubToast("🗑 已移入最近删除，自动切至下一条")
                }
            case .cancelledOrFailed:
                break
            case .limitedAccessBlocked:
                onShowLimitedDeleteAlert()
            }
        }
    }

    private func batchDeleteSelectedClips(ids: [String]) async {
        guard !isPerformingMutation, !ids.isEmpty else { return }
        await MainActor.run {
            isPerformingMutation = true
        }
        let result = await photoManager.deleteClips(localIdentifiers: ids, clipStore: clipStore)
        await MainActor.run {
            isPerformingMutation = false
            switch result {
            case .deleted:
                let removed = Set(ids)
                clips.removeAll { removed.contains($0.id) }
                totalAssetCount = max(0, totalAssetCount - removed.count)
                selectedIDs.removeAll()
                isMultiSelecting = false
                if let currentID = activeClipID, removed.contains(currentID) {
                    activeClipID = clips.first?.id
                }
                showHubToast("🗑 已批量移入系统相册「最近删除」")
            case .cancelledOrFailed:
                break
            case .limitedAccessBlocked:
                onShowLimitedDeleteAlert()
            }
        }
    }

    private func toggleFavoriteOnActiveClip() async {
        guard let current = activeClip else { return }
        if let updatedFav = await photoManager.toggleFavorite(localIdentifier: current.id) {
            await MainActor.run {
                if let idx = clips.firstIndex(where: { $0.id == current.id }) {
                    clips[idx].isFavorite = updatedFav
                }
                showHubToast(updatedFav ? "★ 已标为保底佳片（同步系统相册收藏）" : "已取消佳片标记")
            }
        }
    }

    private func exportClips(ids: [String]) async {
        guard !isPreparingExport, !ids.isEmpty else { return }
        await MainActor.run {
            isPreparingExport = true
            playerController.pause()
        }
        let urls = await photoManager.prepareShareFileURLs(localIdentifiers: ids)
        await MainActor.run {
            isPreparingExport = false
            if urls.isEmpty {
                showHubToast("无法导出原片，请检查相册完全访问权限")
            } else {
                sharePayload = ExportSharePayload(urls: urls)
            }
        }
    }

    private func presentSystemLimitedPicker() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let rootVC = scene.windows.first(where: \.isKeyWindow)?.rootViewController else {
            onOpenSystemSettings()
            return
        }
        var topVC = rootVC
        while let presented = topVC.presentedViewController {
            topVC = presented
        }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: topVC) { _ in
            Task { await reloadClips(preserveSelection: true) }
        }
    }

    private func showHubToast(_ message: String) {
        hubToastTask?.cancel()
        withAnimation(.easeInOut(duration: 0.18)) {
            hubToast = message
        }
        hubToastTask = Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.2)) {
                    hubToast = nil
                }
            }
        }
    }

    private func closeHubToCamera() {
        playerController.setFastForward2x(false)
        playerController.teardown()
        dismiss()
    }
}
