import Foundation
import Combine

/// Central bridge delivering incoming JSON/TXT files from `PurePrompterApp.onOpenURL`
/// safely into the active `ScriptStore` (including cold-launch URL buffering).
final class ScriptImportBus: ObservableObject {
    static let shared = ScriptImportBus()

    @Published var latestResult: BatchImportResult?
    @Published var latestError: String?

    private weak var store: ScriptStore?
    private var pendingFileURLs: [URL] = []

    func attach(store: ScriptStore) {
        let performAttach = {
            self.store = store
            guard !self.pendingFileURLs.isEmpty else { return }
            let queued = self.pendingFileURLs
            self.pendingFileURLs.removeAll()
            for url in queued {
                self.processFileURLOnMain(url)
            }
        }
        if Thread.isMainThread {
            performAttach()
        } else {
            DispatchQueue.main.async(execute: performAttach)
        }
    }

    func handleIncomingFileURL(_ url: URL) {
        let work = {
            guard self.store != nil else {
                self.pendingFileURLs.append(url)
                return
            }
            self.processFileURLOnMain(url)
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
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

    private func processFileURLOnMain(_ url: URL) {
        guard let store else { return }
        do {
            let result = try store.importFromFileURL(url, replaceMode: .append)
            latestError = nil
            latestResult = result
        } catch {
            latestError = error.localizedDescription
            store.pendingImportNotice = "导入失败：\(error.localizedDescription)"
        }
    }
}
