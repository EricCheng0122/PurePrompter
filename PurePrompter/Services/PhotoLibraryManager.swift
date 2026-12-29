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

/// Unified lightweight video descriptor for the Hurricane-style 5-column media library & filmstrip player (FEAT-11).
struct MediaLibraryClipItem: Identifiable, Equatable {
    let id: String // PHAsset.localIdentifier
    let creationDate: Date
    let duration: TimeInterval
    let pixelWidth: Int
    let pixelHeight: Int
    var isFavorite: Bool
    var scriptTitle: String?
    var resolutionBadge: String
    var lensLabel: String?
    var tempFileURL: URL?
    var fallbackThumbnail: UIImage?

    var formattedDateHeader: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日"
        return formatter.string(from: creationDate)
    }

    var formattedTimeAndSpecSubtitle: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "HH:mm"
        let timeStr = formatter.string(from: creationDate)
        return "\(timeStr) · \(resolutionBadge) 视频"
    }

    var dimensionsText: String {
        guard pixelWidth > 0 && pixelHeight > 0 else { return resolutionBadge }
        return "\(pixelWidth)×\(pixelHeight)"
    }
}

struct MediaLibrarySnapshot {
    let items: [MediaLibraryClipItem]
    let totalAssetCount: Int
    let hasMoreSystemAssets: Bool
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
    /// Shared Apple `PHCachingImageManager` for smooth 120Hz 5-column video thumbnail scrolling without memory spikes.
    lazy var cachingImageManager = PHCachingImageManager()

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

    /// CODE-01: Fetches AVAsset for a specific `RecordedClipInfo` (strictly locked to `clip.id`, eliminating play/delete mismatch races).
    func fetchAVAsset(for clip: RecordedClipInfo) async -> AVAsset? {
        await fetchAVAsset(localIdentifier: clip.id, tempFileURL: clip.tempFileURL)
    }

    /// Fetches AVAsset for any `PHAsset.localIdentifier` (or fallback staging URL) with cancellation propagation and 12s watchdog timeout.
    func fetchAVAsset(localIdentifier: String, tempFileURL: URL? = nil) async -> AVAsset? {
        if let url = tempFileURL, fileManager.fileExists(atPath: url.path) {
            return AVURLAsset(url: url)
        }
        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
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

    /// Fetches AVAsset for the last recorded clip from Photos library safely.
    func fetchLastClipAVAsset() async -> AVAsset? {
        guard let clip = await MainActor.run(body: { self.lastClip }) else { return nil }
        return await fetchAVAsset(for: clip)
    }

    /// Legacy v1.x alias forwarding to `fetchLastClipAVAsset()`.
    func fetchAVAssetForLastClip() async -> AVAsset? {
        await fetchLastClipAVAsset()
    }

    // MARK: - Hurricane Media Library Queries, Thumbnail Caching, Batch Delete & Favorites (FEAT-11)

    /// Silently hydrates `lastClip` on app launch ONLY when Photos access is already authorized/limited (Iron Rule #2: zero launch TCC prompt).
    func hydrateLatestClipIfAuthorized(from clipStore: ClipLibraryStore) async {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return }
        let alreadyHasClip = await MainActor.run { self.lastClip != nil }
        guard !alreadyHasClip else { return }

        let candidateIDs = clipStore.allAppLocalIdentifiers()
        var resolvedAsset: PHAsset?
        if !candidateIDs.isEmpty {
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: Array(candidateIDs.prefix(12)), options: nil)
            var byID: [String: PHAsset] = [:]
            fetched.enumerateObjects { asset, _, _ in
                byID[asset.localIdentifier] = asset
            }
            for id in candidateIDs.prefix(12) {
                if let found = byID[id] {
                    resolvedAsset = found
                    break
                }
            }
        }

        guard let asset = resolvedAsset else { return }
        let thumb = await requestThumbnailImage(forLocalIdentifier: asset.localIdentifier, targetSize: CGSize(width: 160, height: 160))
        let hydrated = RecordedClipInfo(
            id: asset.localIdentifier,
            tempFileURL: nil,
            thumbnail: thumb,
            duration: asset.duration,
            recordedAt: asset.creationDate ?? Date(),
            recordingID: 0
        )
        await MainActor.run {
            if self.lastClip == nil {
                self.lastClip = hydrated
            }
        }
    }

    /// Queries video items for `.currentSession`, `.appLibrary`, or `.systemVideos` off the main thread.
    /// Paginates `.systemVideos` (`limit`) so libraries with 11,000+ videos render instantaneously without blocking MainActor.
    func queryMediaLibrary(
        scope: MediaLibraryScope,
        clipStore: ClipLibraryStore,
        systemFetchLimit: Int = 250
    ) async -> MediaLibrarySnapshot {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            if let inMemory = await MainActor.run(body: { self.lastClip }) {
                let item = Self.makeItemFromRecordedClip(inMemory, meta: clipStore.meta(for: inMemory.id))
                return MediaLibrarySnapshot(items: [item], totalAssetCount: 1, hasMoreSystemAssets: false)
            }
            return MediaLibrarySnapshot(items: [], totalAssetCount: 0, hasMoreSystemAssets: false)
        }

        let currentLastClip = await MainActor.run { self.lastClip }
        let entriesSnapshot = await MainActor.run { clipStore.entries }
        let todaySession = await MainActor.run { clipStore.todaySessionDate }
        let metaMap = Dictionary(uniqueKeysWithValues: entriesSnapshot.map { ($0.localIdentifier, $0) })

        switch scope {
        case .currentSession, .appLibrary:
            var orderedIDs: [String] = (scope == .currentSession)
                ? entriesSnapshot.filter { $0.sessionDate == todaySession }.map(\.localIdentifier)
                : entriesSnapshot.map(\.localIdentifier)

            if let currentLastClip, !orderedIDs.contains(currentLastClip.id) {
                orderedIDs.insert(currentLastClip.id, at: 0)
            }
            guard !orderedIDs.isEmpty else {
                return MediaLibrarySnapshot(items: [], totalAssetCount: 0, hasMoreSystemAssets: false)
            }

            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: orderedIDs, options: nil)
            var assetByID: [String: PHAsset] = [:]
            assetByID.reserveCapacity(fetched.count)
            fetched.enumerateObjects { asset, _, _ in
                if asset.mediaType == .video {
                    assetByID[asset.localIdentifier] = asset
                }
            }

            var missingIDs = Set<String>()
            var items: [MediaLibraryClipItem] = []
            items.reserveCapacity(assetByID.count)

            for id in orderedIDs {
                if let asset = assetByID[id] {
                    let fallbackThumb = (currentLastClip?.id == id) ? currentLastClip?.thumbnail : nil
                    items.append(Self.makeItem(from: asset, meta: metaMap[id], fallbackThumbnail: fallbackThumb))
                } else if status == .authorized {
                    // Only prune under full authorization; under `.limited`, missing assets may simply not be exposed
                    missingIDs.insert(id)
                }
            }

            if !missingIDs.isEmpty {
                await MainActor.run {
                    clipStore.removeClips(localIdentifiers: missingIDs)
                }
            }

            return MediaLibrarySnapshot(items: items, totalAssetCount: items.count, hasMoreSystemAssets: false)

        case .systemVideos:
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let fetchResult = PHAsset.fetchAssets(with: .video, options: options)
            let totalCount = fetchResult.count
            let cap = min(max(50, systemFetchLimit), totalCount)
            var items: [MediaLibraryClipItem] = []
            items.reserveCapacity(cap)

            if cap > 0 {
                for idx in 0..<cap {
                    let asset = fetchResult.object(at: idx)
                    let fallbackThumb = (currentLastClip?.id == asset.localIdentifier) ? currentLastClip?.thumbnail : nil
                    items.append(Self.makeItem(from: asset, meta: metaMap[asset.localIdentifier], fallbackThumbnail: fallbackThumb))
                }
            }

            return MediaLibrarySnapshot(
                items: items,
                totalAssetCount: totalCount,
                hasMoreSystemAssets: cap < totalCount
            )
        }
    }

    private static func makeItem(
        from asset: PHAsset,
        meta: IndexedClipMeta?,
        fallbackThumbnail: UIImage?
    ) -> MediaLibraryClipItem {
        let maxSide = max(asset.pixelWidth, asset.pixelHeight)
        let resBadge: String
        if let label = meta?.resolutionLabel, !label.isEmpty {
            resBadge = label.replacingOccurrences(of: " SDR", with: "")
        } else if maxSide >= 3800 {
            resBadge = "4K"
        } else if maxSide >= 1900 {
            resBadge = "1080P"
        } else {
            resBadge = "HD"
        }

        return MediaLibraryClipItem(
            id: asset.localIdentifier,
            creationDate: asset.creationDate ?? meta?.recordedAt ?? Date(),
            duration: asset.duration > 0 ? asset.duration : (meta?.duration ?? 0),
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight,
            isFavorite: asset.isFavorite,
            scriptTitle: meta?.scriptTitle,
            resolutionBadge: resBadge,
            lensLabel: meta?.lensLabel,
            tempFileURL: nil,
            fallbackThumbnail: fallbackThumbnail
        )
    }

    private static func makeItemFromRecordedClip(
        _ clip: RecordedClipInfo,
        meta: IndexedClipMeta?
    ) -> MediaLibraryClipItem {
        MediaLibraryClipItem(
            id: clip.id,
            creationDate: clip.recordedAt,
            duration: clip.duration,
            pixelWidth: 2160,
            pixelHeight: 3840,
            isFavorite: false,
            scriptTitle: meta?.scriptTitle,
            resolutionBadge: meta?.resolutionLabel?.replacingOccurrences(of: " SDR", with: "") ?? "4K",
            lensLabel: meta?.lensLabel,
            tempFileURL: clip.tempFileURL,
            fallbackThumbnail: clip.thumbnail
        )
    }

    /// Requests a crisp square thumbnail using `PHCachingImageManager` with automatic cancellation support.
    func requestThumbnailImage(
        forLocalIdentifier localIdentifier: String,
        targetSize: CGSize = CGSize(width: 220, height: 220)
    ) async -> UIImage? {
        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = fetchResult.firstObject else { return nil }
        let manager = cachingImageManager

        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var didResume = false

            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true

            manager.requestImage(
                for: asset,
                targetSize: targetSize,
                contentMode: .aspectFill,
                options: options
            ) { image, info in
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                let isCancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                let hasError = (info?[PHImageErrorKey] != nil)

                if isCancelled || hasError {
                    lock.lock()
                    let shouldResume = !didResume
                    didResume = true
                    lock.unlock()
                    if shouldResume {
                        continuation.resume(returning: image)
                    }
                    return
                }

                // Wait for the sharp non-degraded thumbnail when available; only fall back if nil at final callback
                if !isDegraded, let image {
                    lock.lock()
                    let shouldResume = !didResume
                    didResume = true
                    lock.unlock()
                    if shouldResume {
                        continuation.resume(returning: image)
                    }
                } else if !isDegraded {
                    lock.lock()
                    let shouldResume = !didResume
                    didResume = true
                    lock.unlock()
                    if shouldResume {
                        continuation.resume(returning: image)
                    }
                }
            }
        }
    }

    /// Toggles `PHAsset.isFavorite` directly in iOS Photos ("标为佳片 ★"). Returns new favorite state on success.
    func toggleFavorite(localIdentifier: String) async -> Bool? {
        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = fetchResult.firstObject else { return nil }
        let nextFavorite = !asset.isFavorite
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetChangeRequest(for: asset)
                req.isFavorite = nextFavorite
            }
            return nextFavorite
        } catch {
            return nil
        }
    }

    /// Batch deletes one or more video clips from iOS Photos in a single system prompt,
    /// updating `ClipLibraryStore` and promoting/clearing `lastClip` cleanly.
    func deleteClips(
        localIdentifiers: [String],
        clipStore: ClipLibraryStore? = nil
    ) async -> DeleteClipResult {
        let uniqueIDs = Array(Set(localIdentifiers))
        guard !uniqueIDs.isEmpty else { return .cancelledOrFailed }

        let fetchResult = PHAsset.fetchAssets(withLocalIdentifiers: uniqueIDs, options: nil)
        var assets: [PHAsset] = []
        fetchResult.enumerateObjects { asset, _, _ in
            assets.append(asset)
        }

        guard !assets.isEmpty else {
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if status == .denied || status == .restricted || status == .limited {
                return .limitedAccessBlocked
            }
            let deletedSet = Set(uniqueIDs)
            await MainActor.run {
                clipStore?.removeClips(localIdentifiers: deletedSet)
                if let current = self.lastClip, deletedSet.contains(current.id) {
                    self.lastClip = nil
                }
            }
            return .deleted
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets as NSFastEnumeration)
            }
            let deletedSet = Set(uniqueIDs)
            await MainActor.run {
                clipStore?.removeClips(localIdentifiers: deletedSet)
                if let current = self.lastClip, deletedSet.contains(current.id) {
                    self.lastClip = nil
                }
            }
            if let clipStore {
                await hydrateLatestClipIfAuthorized(from: clipStore)
            }
            return .deleted
        } catch {
            return .cancelledOrFailed
        }
    }

    /// Exports shareable local file URLs for one or more `PHAsset.localIdentifier` clips for AirDrop / WeCom sharing.
    func prepareShareFileURLs(localIdentifiers: [String]) async -> [URL] {
        var urls: [URL] = []
        for (idx, id) in localIdentifiers.prefix(12).enumerated() {
            if let asset = await fetchAVAsset(localIdentifier: id) as? AVURLAsset {
                let srcURL = asset.url
                let shareDir = fileManager.temporaryDirectory.appendingPathComponent("PurePrompterShare", isDirectory: true)
                try? fileManager.createDirectory(at: shareDir, withIntermediateDirectories: true)
                let ext = srcURL.pathExtension.isEmpty ? "mov" : srcURL.pathExtension
                let dstURL = shareDir.appendingPathComponent("原感相机_\(idx + 1)_\(Int(Date().timeIntervalSince1970)).\(ext)")
                try? fileManager.removeItem(at: dstURL)
                if (try? fileManager.linkItem(at: srcURL, to: dstURL)) != nil || (try? fileManager.copyItem(at: srcURL, to: dstURL)) != nil {
                    urls.append(dstURL)
                } else {
                    urls.append(srcURL)
                }
            }
        }
        return urls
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
