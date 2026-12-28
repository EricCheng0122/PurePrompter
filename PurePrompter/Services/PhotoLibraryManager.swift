import Foundation
import Photos
import AVFoundation
import UIKit
import os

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
    let recordingID: UInt64?

    init(
        id: String,
        tempFileURL: URL?,
        thumbnail: UIImage?,
        duration: TimeInterval,
        recordedAt: Date,
        recordingID: UInt64? = nil
    ) {
        self.id = id
        self.tempFileURL = tempFileURL
        self.thumbnail = thumbnail
        self.duration = duration
        self.recordedAt = recordedAt
        self.recordingID = recordingID
    }
}

/// Thread-safe state box for bridging PHImageManager async callbacks + Swift Task cancellation + timeout
/// without capturing mutable locals in `@Sendable` closures.
private final class PhotoAssetRequestState: @unchecked Sendable {
    private let lock = NSLock()
    private var hasResumed = false
    private var requestID: PHImageRequestID = PHInvalidImageRequestID
    private var isCancelled = false

    func setRequestID(_ id: PHImageRequestID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        requestID = id
        return isCancelled
    }

    func markCancelledAndGetRequestID() -> PHImageRequestID {
        lock.lock()
        defer { lock.unlock() }
        isCancelled = true
        return requestID
    }

    func isAlreadyResumed() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return hasResumed
    }

    func tryResume(_ continuation: CheckedContinuation<AVAsset?, Never>, with asset: AVAsset?) {
        lock.lock()
        guard !hasResumed else {
            lock.unlock()
            return
        }
        hasResumed = true
        lock.unlock()
        continuation.resume(returning: asset)
    }
}

final class PhotoLibraryManager: ObservableObject {
    @Published var lastClip: RecordedClipInfo?
    @Published var statusMessage: String?

    private let fileManager: FileManager
    private let signposter = OSSignposter(subsystem: "com.pureprompter.camera", category: "PhotoLibrary")
    private var lastLimitedBlockedClipID: String?
    /// Highest `recordingID` already committed to `lastClip` on MainActor; prevents slower older saves from clobbering newer takes.
    private var latestAppliedRecordingID: UInt64 = 0

    /// Optional telemetry hook (PP-009): reports `(recordingID, durationSeconds, errorCategoryOrNil)` after each Photos save.
    var onSaveMetricsRecorded: ((UInt64?, TimeInterval, String?) -> Void)?

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
        // Run temp-video cleanup off the main thread so cold launch never blocks on disk I/O
        Task.detached(priority: .utility) { [weak self] in
            self?.cleanupOrphanedTempVideos()
        }
    }

    /// Removes stale legacy PurePrompter_*.mov files in tmp/ older than 24 hours.
    /// Does NOT touch `Application Support/PendingRecordings/` (managed by CameraManager crash recovery).
    func cleanupOrphanedTempVideos(now: Date = Date()) {
        let tempDir = fileManager.temporaryDirectory
        let cutoffDate = now.addingTimeInterval(-24 * 60 * 60)
        guard let items = try? fileManager.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        for url in items where url.lastPathComponent.hasPrefix("PurePrompter_") && url.pathExtension.lowercased() == "mov" {
            let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modDate, modDate < cutoffDate {
                try? fileManager.removeItem(at: url)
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

    /// Clears the in-memory `lastClip` reference and removes any associated temp staging file off the main thread.
    @MainActor
    func clearLastClip() {
        let oldURL = lastClip?.tempFileURL
        lastClip = nil
        lastLimitedBlockedClipID = nil
        if let oldURL {
            let fm = fileManager
            Task.detached(priority: .utility) {
                try? fm.removeItem(at: oldURL)
            }
        }
    }

    /// Applies a saved clip to `lastClip` on MainActor only when its `recordingID` is not older than the latest applied take.
    /// Returns any stale temp staging URL that should be deleted off MainActor.
    @MainActor
    @discardableResult
    func commitSavedClipIfLatest(_ info: RecordedClipInfo, incomingFileURL: URL? = nil) -> URL? {
        if let incomingID = info.recordingID {
            guard incomingID >= latestAppliedRecordingID else {
                return nil
            }
            latestAppliedRecordingID = incomingID
        }
        let previousURL = self.lastClip?.tempFileURL
        self.lastClip = info
        self.lastLimitedBlockedClipID = nil
        return (previousURL != incomingFileURL) ? previousURL : nil
    }

    func saveVideoToPhotos(fileURL: URL, duration: TimeInterval) async throws -> RecordedClipInfo {
        try await saveVideoToPhotos(fileURL: fileURL, duration: duration, recordingID: nil)
    }

    /// Saves recorded video directly to iPhone system Photos library (no custom album creation),
    /// then immediately deletes the local staging copy to eliminate 4K double-storage footprint.
    /// Writes to Photos FIRST before decoding a thumbnail so background saves commit as fast as possible.
    func saveVideoToPhotos(
        fileURL: URL,
        duration: TimeInterval,
        recordingID: UInt64?
    ) async throws -> RecordedClipInfo {
        let saveStart = CFAbsoluteTimeGetCurrent()
        let signpostID = signposter.makeSignpostID()
        let signpostInterval = signposter.beginInterval("PhotoLibrarySave", id: signpostID)
        defer { signposter.endInterval("PhotoLibrarySave", signpostInterval) }

        let allowed = await requestPermissionIfNeeded()
        guard allowed else {
            onSaveMetricsRecorded?(recordingID, max(0, CFAbsoluteTimeGetCurrent() - saveStart), "permissionDenied")
            throw NSError(
                domain: "PhotoLibraryManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "未授权相册权限，请在系统设置中开启「照片 → 完全访问」"]
            )
        }

        // Resolve actual duration if caller passed 0 (e.g. crash-recovery clip or invalid PTS fallback)
        let resolvedDuration: TimeInterval
        if duration.isFinite && duration > 0 {
            resolvedDuration = duration
        } else {
            let asset = AVURLAsset(url: fileURL)
            let loadedDur = (try? await asset.load(.duration))?.seconds ?? 0
            resolvedDuration = loadedDur.isFinite && loadedDur > 0 ? loadedDur : 0
        }

        // Commit to Photos library FIRST so background suspension never loses footage during thumbnail decode
        var createdLocalID: String?
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
                createdLocalID = request?.placeholderForCreatedAsset?.localIdentifier
            }
        } catch {
            onSaveMetricsRecorded?(recordingID, max(0, CFAbsoluteTimeGetCurrent() - saveStart), "photosPerformChangesError")
            throw error
        }

        guard let localID = createdLocalID else {
            onSaveMetricsRecorded?(recordingID, max(0, CFAbsoluteTimeGetCurrent() - saveStart), "missingLocalIdentifier")
            throw NSError(
                domain: "PhotoLibraryManager",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "保存到相册失败，未获取到视频标识"]
            )
        }

        // Generate small preview thumbnail right before removing the local staging file
        let thumb = await Self.generateThumbnail(for: fileURL)

        // Immediately delete local staging file after confirmed Photos import (eliminates 4K double storage!)
        try? fileManager.removeItem(at: fileURL)

        let info = RecordedClipInfo(
            id: localID,
            tempFileURL: nil,
            thumbnail: thumb,
            duration: resolvedDuration,
            recordedAt: Date(),
            recordingID: recordingID
        )

        let staleTempURL = await commitSavedClipIfLatest(info, incomingFileURL: fileURL)

        if let staleTempURL {
            try? fileManager.removeItem(at: staleTempURL)
        }
        onSaveMetricsRecorded?(recordingID, max(0, CFAbsoluteTimeGetCurrent() - saveStart), nil)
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
    func deleteLastClip() async -> DeleteClipResult {
        guard let clip = await MainActor.run(body: { self.lastClip }) else { return .cancelledOrFailed }
        return await deleteClip(clip)
    }

    /// Deletes a specific confirmed `RecordedClipInfo` from iPhone system Photos library,
    /// clearing `lastClip` ONLY when `lastClip` still points to that exact clip (prevents deleting or clearing a newer take).
    func deleteClip(_ clip: RecordedClipInfo) async -> DeleteClipResult {
        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [clip.id], options: nil)
        guard let asset = fetchResult.firstObject else {
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if status == .denied || status == .restricted {
                return .limitedAccessBlocked
            }
            if status == .limited {
                // First attempt reports `.limitedAccessBlocked` so the user is warned;
                // a repeated attempt on the same missing clip clears the stale reference so UI never stays stuck.
                let alreadyWarned = await MainActor.run { () -> Bool in
                    if self.lastLimitedBlockedClipID == clip.id {
                        if self.lastClip?.id == clip.id {
                            self.lastClip = nil
                        }
                        self.lastLimitedBlockedClipID = nil
                        return true
                    }
                    self.lastLimitedBlockedClipID = clip.id
                    return false
                }
                if alreadyWarned {
                    if let url = clip.tempFileURL { try? fileManager.removeItem(at: url) }
                    return .deleted
                }
                return .limitedAccessBlocked
            }
            if let url = clip.tempFileURL { try? fileManager.removeItem(at: url) }
            await MainActor.run {
                if self.lastClip?.id == clip.id {
                    self.lastClip = nil
                }
                if self.lastLimitedBlockedClipID == clip.id {
                    self.lastLimitedBlockedClipID = nil
                }
            }
            return .deleted
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets([asset] as NSFastEnumeration)
            }
            if let url = clip.tempFileURL { try? fileManager.removeItem(at: url) }
            await MainActor.run {
                if self.lastClip?.id == clip.id {
                    self.lastClip = nil
                }
                if self.lastLimitedBlockedClipID == clip.id {
                    self.lastLimitedBlockedClipID = nil
                }
            }
            return .deleted
        } catch {
            return .cancelledOrFailed
        }
    }

    /// Fetches AVAsset for the last recorded clip from Photos library safely (returns nil on failure, never hangs,
    /// and immediately cancels underlying PHImageManager request when the enclosing Swift Task is cancelled).
    func fetchLastClipAVAsset() async -> AVAsset? {
        guard let clip = await MainActor.run(body: { self.lastClip }) else { return nil }
        if let url = clip.tempFileURL, fileManager.fileExists(atPath: url.path) {
            return AVURLAsset(url: url)
        }
        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [clip.id], options: nil)
        guard let phAsset = fetchResult.firstObject else { return nil }

        let requestState = PhotoAssetRequestState()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let options = PHVideoRequestOptions()
                options.isNetworkAccessAllowed = true
                options.deliveryMode = .highQualityFormat

                let requestID = PHImageManager.default().requestAVAsset(forVideo: phAsset, options: options) { avAsset, _, info in
                    if let cancelled = info?[PHImageCancelledKey] as? Bool, cancelled {
                        requestState.tryResume(continuation, with: nil)
                        return
                    }
                    if info?[PHImageErrorKey] != nil {
                        requestState.tryResume(continuation, with: nil)
                        return
                    }
                    if let avAsset {
                        requestState.tryResume(continuation, with: avAsset)
                        return
                    }
                    let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    if !isDegraded {
                        requestState.tryResume(continuation, with: nil)
                    }
                }

                let wasAlreadyCancelled = requestState.setRequestID(requestID)
                if wasAlreadyCancelled {
                    PHImageManager.default().cancelImageRequest(requestID)
                    requestState.tryResume(continuation, with: nil)
                    return
                }

                // Safety timeout (12s) so playback UI never spins forever if Photos daemon stalls
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 12.0) {
                    guard !requestState.isAlreadyResumed() else { return }
                    PHImageManager.default().cancelImageRequest(requestID)
                    requestState.tryResume(continuation, with: nil)
                }
            }
        } onCancel: {
            let id = requestState.markCancelledAndGetRequestID()
            if id != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(id)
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
