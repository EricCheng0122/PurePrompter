import Foundation
import Combine
import os

struct IndexedClipMeta: Codable, Identifiable, Equatable, Sendable {
    var id: String { localIdentifier }

    let localIdentifier: String
    let recordedAt: Date
    let sessionDate: String
    let duration: TimeInterval
    var scriptTitle: String?
    var resolutionLabel: String?
    var lensLabel: String?

    init(
        localIdentifier: String,
        recordedAt: Date = Date(),
        sessionDate: String? = nil,
        duration: TimeInterval,
        scriptTitle: String? = nil,
        resolutionLabel: String? = nil,
        lensLabel: String? = nil
    ) {
        self.localIdentifier = localIdentifier
        self.recordedAt = recordedAt
        let cleanSession = sessionDate?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanSession, !cleanSession.isEmpty {
            self.sessionDate = cleanSession
        } else {
            self.sessionDate = ScriptStore.sessionDateString(for: recordedAt)
        }
        self.duration = max(0, duration)
        self.scriptTitle = scriptTitle
        self.resolutionLabel = resolutionLabel
        self.lensLabel = lensLabel
    }
}

enum MediaLibraryScope: String, CaseIterable, Identifiable {
    case currentSession = "session"
    case appLibrary = "app"
    case systemVideos = "system"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .currentSession: return "本场实拍"
        case .appLibrary: return "原感片库"
        case .systemVideos: return "系统相册"
        }
    }

    var iconName: String {
        switch self {
        case .currentSession: return "film.stack"
        case .appLibrary: return "video.badge.checkmark"
        case .systemVideos: return "photo.on.rectangle.angled"
        }
    }
}

/// Lightweight local JSON metadata index mapping `PHAsset.localIdentifier` -> shoot day session & script context (FEAT-11).
/// Stores ZERO video bytes in the app sandbox (eliminating 4K double storage) while allowing instant filtering of
/// today's shoot takes ("本场实拍") and historical PurePrompter takes ("原感片库") out of 10,000+ system Photos items.
final class ClipLibraryStore: ObservableObject {
    static let maxIndexedEntries: Int = 2000

    @Published private(set) var entries: [IndexedClipMeta] = []

    private let logger = Logger(subsystem: "com.pureprompter.camera", category: "ClipLibraryStore")
    private let fileURL: URL
    private let fileManager: FileManager
    private let nowProvider: () -> Date
    private let ioQueue = DispatchQueue(label: "com.pureprompter.cliplibrary.io", qos: .utility)
    private let saveGenerationLock = OSAllocatedUnfairLock(initialState: 0)
    private var metaLookup: [String: IndexedClipMeta] = [:]

    init(
        fileURL: URL? = nil,
        fileManager: FileManager = .default,
        nowProvider: @escaping () -> Date = { Date() }
    ) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
            self.fileURL = docs.appendingPathComponent("pure_prompter_clip_index.json")
        }
        self.fileManager = fileManager
        self.nowProvider = nowProvider
        load()
    }

    var todaySessionDate: String {
        ScriptStore.sessionDateString(for: nowProvider())
    }

    func meta(for localIdentifier: String) -> IndexedClipMeta? {
        metaLookup[localIdentifier]
    }

    /// Newest-first `PHAsset.localIdentifier` list recorded during the given `MMdd` shoot session (defaults to today).
    func localIdentifiers(forSession sessionDate: String? = nil) -> [String] {
        let target = sessionDate ?? todaySessionDate
        return entries
            .filter { $0.sessionDate == target }
            .map(\.localIdentifier)
    }

    /// Newest-first `PHAsset.localIdentifier` list of all clips ever recorded by PurePrompter.
    func allAppLocalIdentifiers() -> [String] {
        entries.map(\.localIdentifier)
    }

    /// Registers or updates a saved clip in the lightweight index (newest first, capped at `maxIndexedEntries`).
    func registerSavedClip(
        localIdentifier: String,
        recordedAt: Date? = nil,
        sessionDate: String? = nil,
        duration: TimeInterval,
        scriptTitle: String? = nil,
        resolutionLabel: String? = nil,
        lensLabel: String? = nil
    ) {
        let cleanID = localIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else { return }

        let timestamp = recordedAt ?? nowProvider()
        let entry = IndexedClipMeta(
            localIdentifier: cleanID,
            recordedAt: timestamp,
            sessionDate: sessionDate,
            duration: duration,
            scriptTitle: scriptTitle,
            resolutionLabel: resolutionLabel,
            lensLabel: lensLabel
        )

        var updated = entries.filter { $0.localIdentifier != cleanID }
        updated.insert(entry, at: 0)
        if updated.count > Self.maxIndexedEntries {
            updated = Array(updated.prefix(Self.maxIndexedEntries))
        }
        applyEntries(updated)
        save()
    }

    /// Removes deleted or missing `PHAsset.localIdentifier` entries so stale deleted clips never linger in counts.
    func removeClips(localIdentifiers: Set<String>) {
        guard !localIdentifiers.isEmpty else { return }
        let filtered = entries.filter { !localIdentifiers.contains($0.localIdentifier) }
        guard filtered.count != entries.count else { return }
        applyEntries(filtered)
        save()
    }

    func flushPendingSaves() {
        ioQueue.sync {}
    }

    private func load() {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            applyEntries([])
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let decoded = try decoder.decode([IndexedClipMeta].self, from: data)
            let sorted = decoded.sorted { $0.recordedAt > $1.recordedAt }
            var seen = Set<String>()
            let deduplicated = sorted.filter { seen.insert($0.localIdentifier).inserted }
            applyEntries(Array(deduplicated.prefix(Self.maxIndexedEntries)))
        } catch {
            logger.error("Failed loading clip library index JSON: \(error.localizedDescription)")
            applyEntries([])
        }
    }

    private func applyEntries(_ next: [IndexedClipMeta]) {
        entries = next
        metaLookup = Dictionary(uniqueKeysWithValues: next.map { ($0.localIdentifier, $0) })
    }

    private func save() {
        let snapshot = entries
        let targetURL = fileURL
        let gen = saveGenerationLock.withLock { current -> Int in
            current += 1
            return current
        }

        ioQueue.async { [weak self] in
            guard let self else { return }
            let latestGen = self.saveGenerationLock.withLock { $0 }
            guard gen == latestGen else { return }
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(snapshot)
                try data.write(to: targetURL, options: [.atomic])
            } catch {
                self.logger.error("Failed saving clip library index JSON: \(error.localizedDescription)")
            }
        }
    }
}
