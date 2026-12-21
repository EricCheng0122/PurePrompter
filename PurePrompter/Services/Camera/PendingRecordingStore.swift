import Foundation

/// Manages `Application Support/PendingRecordings/` staging files and asynchronous crash-fragment scanning/cleanup.
/// Injectable `FileManager` and `directoryOverride` enable deterministic unit tests.
final class PendingRecordingStore {
    private let fileManager: FileManager
    private let directoryOverride: URL?
    private let ioQueue = DispatchQueue(label: "com.pureprompter.camera.pendingStore", qos: .utility)

    init(fileManager: FileManager = .default, directoryOverride: URL? = nil) {
        self.fileManager = fileManager
        self.directoryOverride = directoryOverride
    }

    func stagingDirectoryURL() -> URL {
        if let directoryOverride {
            if !fileManager.fileExists(atPath: directoryOverride.path) {
                try? fileManager.createDirectory(at: directoryOverride, withIntermediateDirectories: true)
            }
            return directoryOverride
        }
        if let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let dir = appSupport.appendingPathComponent("PendingRecordings", isDirectory: true)
            if fileManager.fileExists(atPath: dir.path) {
                return dir
            }
            do {
                try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
                if fileManager.fileExists(atPath: dir.path) {
                    return dir
                }
            } catch {
                // Fall back cleanly to temporaryDirectory if Application Support cannot be created
            }
        }
        return fileManager.temporaryDirectory
    }

    func makeNewOutputURL() -> URL {
        let fileName = "PurePrompter_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(8)).mov"
        let outputURL = stagingDirectoryURL().appendingPathComponent(fileName)
        try? fileManager.removeItem(at: outputURL)
        return outputURL
    }

    func scanClipsSynchronously(excludingActiveURL activeURL: URL?) -> [PendingRecoveryClip] {
        let dir = stagingDirectoryURL()
        guard let items = try? fileManager.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var found: [PendingRecoveryClip] = []
        for url in items where url.pathExtension.lowercased() == "mov" {
            if let activeURL, activeURL.standardizedFileURL == url.standardizedFileURL {
                continue
            }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
            let sizeBytes = Int64(values?.fileSize ?? 0)
            // Clean up empty / uninitialized stub headers (< 32KB)
            if sizeBytes < 32 * 1024 {
                try? fileManager.removeItem(at: url)
                continue
            }
            let created = values?.creationDate ?? values?.contentModificationDate ?? Date()
            found.append(PendingRecoveryClip(url: url, createdAt: created, fileSizeBytes: sizeBytes))
        }
        found.sort { $0.createdAt > $1.createdAt }
        return found
    }

    func scanClips(
        activeURLProvider: @escaping () -> URL?,
        completion: @escaping ([PendingRecoveryClip]) -> Void
    ) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            let found = self.scanClipsSynchronously(excludingActiveURL: activeURLProvider())
            DispatchQueue.main.async {
                completion(found)
            }
        }
    }

    func discardClip(_ clip: PendingRecoveryClip, completion: @escaping () -> Void) {
        ioQueue.async { [weak self] in
            try? self?.fileManager.removeItem(at: clip.url)
            DispatchQueue.main.async {
                completion()
            }
        }
    }
}
