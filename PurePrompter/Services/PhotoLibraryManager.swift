import Foundation
import Photos
import AVFoundation
import UIKit

enum ClipDeleteResult: Equatable {
    case deleted
    case cancelledOrFailed
    case limitedAccessBlocked
}

struct RecordedClipInfo: Identifiable, Equatable {
    let id: String // PHAsset localIdentifier
    let tempFileURL: URL?
    let thumbnail: UIImage?
    let duration: TimeInterval
    let recordedAt: Date
}

final class PhotoLibraryManager: ObservableObject {
    @Published var lastClip: RecordedClipInfo?
    @Published var statusMessage: String?

    init() {
        cleanupOrphanedTempVideos()
    }

    /// Removes stale temporary PurePrompter_*.mov files older than 24 hours (protects recent failed saves awaiting retry).
    func cleanupOrphanedTempVideos() {
        let tempDir = FileManager.default.temporaryDirectory
        let cutoffDate = Date().addingTimeInterval(-24 * 60 * 60)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        for url in items where url.lastPathComponent.hasPrefix("PurePrompter_") && url.pathExtension.lowercased() == "mov" {
            let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modDate, modDate < cutoffDate {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Sequentially requests Photos read/write permission ONLY when status is .notDetermined.
    /// Returns true if denied/restricted after prompt so UI can inform the user.
    func requestPermissionSequentiallyIfNotDetermined() async -> PHAuthorizationStatus {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard current == .notDetermined else { return current }
        return await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    func requestPermissionIfNeeded() async -> Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .authorized || status == .limited {
            return true
        }
        let result = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return result == .authorized || result == .limited
    }

    /// Saves recorded 4K video directly to iPhone system Photos library and generates a preview thumbnail.
    func saveVideoToPhotos(fileURL: URL, duration: TimeInterval) async throws -> RecordedClipInfo {
        let allowed = await requestPermissionIfNeeded()
        guard allowed else {
            throw NSError(
                domain: "PhotoLibraryManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "未授权相册权限，请在系统设置中开启「照片 → 完全访问」"]
            )
        }

        let thumb = await Self.generateThumbnail(for: fileURL)
        var createdLocalID: String?

        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
            createdLocalID = request?.placeholderForCreatedAsset?.localIdentifier
        }

        guard let localID = createdLocalID else {
            throw NSError(
                domain: "PhotoLibraryManager",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "保存到相册失败，未获取到视频标识"]
            )
        }

        let info = RecordedClipInfo(
            id: localID,
            tempFileURL: fileURL,
            thumbnail: thumb,
            duration: duration,
            recordedAt: Date()
        )

        await MainActor.run {
            // Remove older temp copy if any
            if let oldURL = self.lastClip?.tempFileURL, oldURL != fileURL {
                try? FileManager.default.removeItem(at: oldURL)
            }
            self.lastClip = info
        }
        return info
    }

    /// Deletes the exact last recorded video directly from iPhone system Photos library.
    /// Distinguishes genuine deletion from `.limited` Photos access where the asset cannot be fetched or deleted.
    func deleteLastClip() async -> ClipDeleteResult {
        guard let clip = await MainActor.run(body: { self.lastClip }) else { return .cancelledOrFailed }

        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [clip.id], options: nil)
        guard let asset = fetchResult.firstObject else {
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if status == .limited || status == .denied || status == .restricted {
                return .limitedAccessBlocked
            }
            await MainActor.run {
                if let url = clip.tempFileURL { try? FileManager.default.removeItem(at: url) }
                self.lastClip = nil
            }
            return .deleted
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets([asset] as NSFastEnumeration)
            }
            await MainActor.run {
                if let url = clip.tempFileURL { try? FileManager.default.removeItem(at: url) }
                self.lastClip = nil
            }
            return .deleted
        } catch {
            return .cancelledOrFailed
        }
    }

    func fetchAVAssetForLastClip() async -> AVAsset? {
        guard let clip = await MainActor.run(body: { self.lastClip }) else { return nil }
        if let url = clip.tempFileURL, FileManager.default.fileExists(atPath: url.path) {
            return AVURLAsset(url: url)
        }
        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [clip.id], options: nil)
        guard let phAsset = fetchResult.firstObject else { return nil }

        return await withCheckedContinuation { continuation in
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat
            PHImageManager.default().requestAVAsset(forVideo: phAsset, options: options) { avAsset, _, _ in
                continuation.resume(returning: avAsset)
            }
        }
    }

    /// Decodes the first frame off the MainActor so stopping a 4K recording never stutters the UI.
    private static func generateThumbnail(for url: URL) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 240, height: 240)
            if let result = try? await generator.image(at: .zero) {
                return UIImage(cgImage: result.image)
            }
            return nil
        }.value
    }
}
