import Foundation
import Photos
import AVFoundation
import UIKit

enum ClipDeleteResult: Equatable {
    case deleted
    case cancelledOrFailed
    case limitedAccessBlocked
}

/// Alias matching v2.0 architecture contract so both ClipDeleteResult and DeleteClipResult work seamlessly.
typealias DeleteClipResult = ClipDeleteResult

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

    /// Removes stale legacy PurePrompter_*.mov files in tmp/ older than 24 hours.
    /// Does NOT touch `Application Support/PendingRecordings/` (managed by CameraManager crash recovery).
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

    /// Sequentially requests Photos read/write permission ONLY when status is .notDetermined (Iron Rule #2).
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

    /// Saves recorded video directly to iPhone system Photos library (no custom album creation),
    /// then immediately deletes the local staging copy to eliminate 4K double-storage footprint.
    /// Writes to Photos FIRST before decoding a thumbnail so background saves commit as fast as possible.
    func saveVideoToPhotos(fileURL: URL, duration: TimeInterval) async throws -> RecordedClipInfo {
        let allowed = await requestPermissionIfNeeded()
        guard allowed else {
            throw NSError(
                domain: "PhotoLibraryManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "未授权相册权限，请在系统设置中开启「照片 → 完全访问」"]
            )
        }

        // Resolve actual duration if caller passed 0 (e.g. crash-recovery clip)
        let resolvedDuration: TimeInterval
        if duration > 0 {
            resolvedDuration = duration
        } else {
            let asset = AVURLAsset(url: fileURL)
            let loadedDur = (try? await asset.load(.duration))?.seconds ?? 0
            resolvedDuration = loadedDur.isFinite && loadedDur > 0 ? loadedDur : 0
        }

        // Commit to Photos library FIRST so background suspension never loses footage during thumbnail decode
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

        // Generate small preview thumbnail right before removing the local staging file
        let thumb = await Self.generateThumbnail(for: fileURL)

        // Immediately delete local staging file after confirmed Photos import (eliminates 4K double storage!)
        try? FileManager.default.removeItem(at: fileURL)

        let info = RecordedClipInfo(
            id: localID,
            tempFileURL: nil,
            thumbnail: thumb,
            duration: resolvedDuration,
            recordedAt: Date()
        )

        await MainActor.run {
            if let oldURL = self.lastClip?.tempFileURL, oldURL != fileURL {
                try? FileManager.default.removeItem(at: oldURL)
            }
            self.lastClip = info
        }
        return info
    }

    /// Callback-based overload guaranteed to fire `completion` on main thread strictly AFTER Photos commit finishes
    /// and the local staging file has been removed.
    func saveVideoToPhotos(
        fileURL: URL,
        duration: TimeInterval = 0,
        completion: @escaping (Result<RecordedClipInfo, Error>) -> Void
    ) {
        Task {
            do {
                let info = try await saveVideoToPhotos(fileURL: fileURL, duration: duration)
                await MainActor.run {
                    completion(.success(info))
                }
            } catch {
                await MainActor.run {
                    completion(.failure(error))
                }
            }
        }
    }

    /// Deletes the exact last recorded video directly from iPhone system Photos library.
    /// Distinguishes genuine deletion from `.limited` Photos access where the asset cannot be fetched or deleted.
    func deleteLastClip() async -> DeleteClipResult {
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

    /// Fetches AVAsset for the last recorded clip from Photos library safely (returns nil on failure, never hangs).
    func fetchLastClipAVAsset() async -> AVAsset? {
        guard let clip = await MainActor.run(body: { self.lastClip }) else { return nil }
        if let url = clip.tempFileURL, FileManager.default.fileExists(atPath: url.path) {
            return AVURLAsset(url: url)
        }
        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [clip.id], options: nil)
        guard let phAsset = fetchResult.firstObject else { return nil }

        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var hasResumed = false

            func finishOnce(_ asset: AVAsset?) {
                lock.lock()
                defer { lock.unlock() }
                guard !hasResumed else { return }
                hasResumed = true
                continuation.resume(returning: asset)
            }

            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .highQualityFormat

            let requestID = PHImageManager.default().requestAVAsset(forVideo: phAsset, options: options) { avAsset, _, info in
                if let cancelled = info?[PHImageCancelledKey] as? Bool, cancelled {
                    finishOnce(nil)
                    return
                }
                if info?[PHImageErrorKey] != nil {
                    finishOnce(nil)
                    return
                }
                if let avAsset {
                    finishOnce(avAsset)
                    return
                }
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                if !isDegraded {
                    finishOnce(nil)
                }
            }

            // Safety timeout (12s) so playback UI never spins forever if Photos daemon stalls
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 12.0) {
                lock.lock()
                let alreadyDone = hasResumed
                lock.unlock()
                if !alreadyDone {
                    PHImageManager.default().cancelImageRequest(requestID)
                    finishOnce(nil)
                }
            }
        }
    }

    /// Legacy v1.x alias forwarding to `fetchLastClipAVAsset()`.
    func fetchAVAssetForLastClip() async -> AVAsset? {
        await fetchLastClipAVAsset()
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
