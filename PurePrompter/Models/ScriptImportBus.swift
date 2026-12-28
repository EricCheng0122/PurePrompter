import Foundation
import Combine

/// Central bridge delivering incoming JSON/TXT files from `PurePrompterApp.onOpenURL`
/// safely and asynchronously into the active `ScriptStore` (including cold-launch FIFO URL buffering).
final class ScriptImportBus: ObservableObject {
    static let shared = ScriptImportBus()

    @Published var latestResult: BatchImportResult?
    @Published var latestError: String?

    private weak var store: ScriptStore?
    private var pendingFileURLs: [URL] = []
    private var isDrainingURLQueue: Bool = false
    private var activeDrainTask: Task<Void, Never>?

    /// Optional test hook invoked right before each queued URL commits on `@MainActor`.
    var beforeURLCommitHook: (@Sendable (URL) async -> Void)?

    init() {}

    func attach(store: ScriptStore) {
        let performAttach = {
            self.store = store
            self.drainPendingURLsIfNeededOnMain()
        }
        if Thread.isMainThread {
            performAttach()
        } else {
            DispatchQueue.main.async(execute: performAttach)
        }
    }

    func handleIncomingFileURL(_ url: URL) {
        let work = {
            self.pendingFileURLs.append(url)
            self.drainPendingURLsIfNeededOnMain()
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    /// Awaits completion of all currently queued external URL imports (primarily for deterministic unit tests).
    @MainActor
    func waitForPendingImports() async {
        while let task = activeDrainTask {
            await task.value
            if !isDrainingURLQueue && pendingFileURLs.isEmpty {
                break
            }
        }
    }

    /// Thread-safe entry point to push uploaded JSON/TXT bytes into `ScriptStore`.
    func handleIncomingData(
        _ data: Data,
        filename: String? = nil,
        replaceMode: ScriptImportReplaceMode = .append,
        completion: ((Result<BatchImportResult, Error>) -> Void)? = nil
    ) {
        let work = {
            guard let store = self.store else {
                let err = ScriptImportError.storeNotReady
                self.latestError = err.localizedDescription
                completion?(.failure(err))
                return
            }
            do {
                let result = try store.importFromData(data, filename: filename, replaceMode: replaceMode)
                self.latestError = nil
                self.latestResult = result
                completion?(.success(result))
            } catch {
                self.latestError = error.localizedDescription
                completion?(.failure(error))
            }
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    func handleIncomingData(
        _ data: Data,
        filename: String? = nil,
        replaceSession: Bool,
        completion: ((Result<BatchImportResult, Error>) -> Void)? = nil
    ) {
        handleIncomingData(
            data,
            filename: filename,
            replaceMode: replaceSession ? .replaceMatchingSessions : .append,
            completion: completion
        )
    }

    /// Thread-safe snapshot export of the script library as JSON backup.
    func exportBackupJSON(completion: @escaping (Result<Data, Error>) -> Void) {
        let work = {
            guard let store = self.store else {
                completion(.failure(ScriptImportError.storeNotReady))
                return
            }
            do {
                let data = try store.exportBackupJSON()
                completion(.success(data))
            } catch {
                completion(.failure(error))
            }
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func drainPendingURLsIfNeededOnMain() {
        guard store != nil, !isDrainingURLQueue, !pendingFileURLs.isEmpty else { return }
        isDrainingURLQueue = true

        activeDrainTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isDrainingURLQueue = false
                self.activeDrainTask = nil
                if self.store != nil && !self.pendingFileURLs.isEmpty {
                    self.drainPendingURLsIfNeededOnMain()
                }
            }

            while !self.pendingFileURLs.isEmpty {
                guard let store = self.store else { break }
                let url = self.pendingFileURLs.removeFirst()
                let hook = self.beforeURLCommitHook
                do {
                    let result = try await store.importFromFileURLAsync(
                        url,
                        replaceMode: .append,
                        beforeCommit: hook.map { fn in { await fn(url) } }
                    )
                    // Nil result means a newer concurrent import superseded this generation; do not overwrite latest state.
                    if let result {
                        self.latestError = nil
                        self.latestResult = result
                    }
                } catch {
                    self.latestError = error.localizedDescription
                    store.pendingImportNotice = "导入失败：\(error.localizedDescription)"
                }
            }
        }
    }
}
