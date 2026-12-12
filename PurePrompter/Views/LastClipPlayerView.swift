import SwiftUI
import AVKit

struct LastClipPlayerView: View {
    let clip: RecordedClipInfo
    let fetchAsset: () async -> AVAsset?
    let onDelete: () async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var isDeleting = false

    var body: some View {
        VStack(spacing: 0) {
            // Top bar placed cleanly above VideoPlayer so close button never overlaps player mute/controls
            HStack {
                Text("刚刚拍摄的成片")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white.opacity(0.9))
                Spacer()
                Button {
                    player?.pause()
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 38, height: 38)
                        .background(Color.white.opacity(0.16))
                        .clipShape(Circle())
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 8)

            // VideoPlayer occupies its own dedicated middle region so the native scrub bar sits cleanly above the bottom buttons
            ZStack {
                Color.black
                if let player {
                    VideoPlayer(player: player)
                } else {
                    ProgressView("加载刚刚拍摄的视频...")
                        .tint(.white)
                        .foregroundColor(.white)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Dedicated bottom action dock completely separated from the VideoPlayer progress bar
            HStack(spacing: 14) {
                Button {
                    guard !isDeleting else { return }
                    isDeleting = true
                    player?.pause()
                    Task {
                        await onDelete()
                        await MainActor.run {
                            isDeleting = false
                            dismiss()
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "trash.fill")
                        Text(isDeleting ? "删除中..." : "删除这条废片")
                            .fontWeight(.bold)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(Color.red)
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                }

                Button {
                    player?.pause()
                    dismiss()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                        Text("保留并继续拍")
                            .fontWeight(.bold)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(Color.white)
                    .foregroundColor(.black)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task {
            if let asset = await fetchAsset() {
                let item = AVPlayerItem(asset: asset)
                let avPlayer = AVPlayer(playerItem: item)
                self.player = avPlayer
                avPlayer.play()
            }
        }
        .onDisappear {
            player?.pause()
        }
    }
}
