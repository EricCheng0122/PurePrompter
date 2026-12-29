import Foundation
import Combine
import os

final class ScriptStore: ObservableObject {
    static let defaultCategory = ScriptItem.defaultCategory

    @Published var scripts: [ScriptItem] = []
    @Published var storageErrorMessage: String?
    @Published var pendingImportNotice: String?
    var onStorageError: ((String) -> Void)?
    @Published var selectedScriptID: UUID? {
        didSet {
            if let id = selectedScriptID {
                userDefaults.set(id.uuidString, forKey: selectedKey)
            } else {
                userDefaults.removeObject(forKey: selectedKey)
            }
        }
    }

    private let logger = Logger(subsystem: "com.pureprompter.camera", category: "ScriptStore")
    private let fileURL: URL
    private let userDefaults: UserDefaults
    private let fileManager: FileManager
    private let nowProvider: () -> Date
    private let selectedKey = "pp_selected_script_id"
    private let initializedKey = "pp_scripts_initialized_v1"

    /// Background serial I/O queue for non-blocking JSON encoding & atomic disk writes.
    private let ioQueue = DispatchQueue(label: "com.pureprompter.scriptstore.io", qos: .utility)
    private let saveGenerationLock = OSAllocatedUnfairLock(initialState: 0)
    /// Monotonically increasing generation counter ensuring stale async imports never overwrite newer imports.
    private let importGenerationLock = OSAllocatedUnfairLock(initialState: 0)

    init(
        fileURL: URL? = nil,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default,
        nowProvider: @escaping () -> Date = { Date() }
    ) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
            self.fileURL = docs.appendingPathComponent("pure_prompter_scripts.json")
        }
        self.userDefaults = userDefaults
        self.fileManager = fileManager
        self.nowProvider = nowProvider
        load()
    }

    /// Formats a `Date` as a 4-digit `MMdd` shoot-day session identifier (e.g. `"1229"`).
    static func sessionDateString(for date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let comps = calendar.dateComponents([.month, .day], from: date)
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        return String(format: "%02d%02d", month, day)
    }

    /// Today's `MMdd` shoot session identifier.
    var todaySessionDate: String {
        Self.sessionDateString(for: nowProvider())
    }

    /// Resolves a script's effective shoot-day session (`item.sessionDate` if present, otherwise `MMdd` of `item.updatedAt`).
    func effectiveSessionDate(for item: ScriptItem) -> String {
        if let raw = item.sessionDate?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return raw
        }
        return Self.sessionDateString(for: item.updatedAt)
    }

    func hasExistingScripts(inSession sessionDate: String) -> Bool {
        let target = sessionDate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return false }
        return scripts.contains { effectiveSessionDate(for: $0) == target }
    }

    func scriptCount(inSession sessionDate: String) -> Int {
        let target = sessionDate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return 0 }
        return scripts.filter { effectiveSessionDate(for: $0) == target }.count
    }

    /// Pure queue ordering helper (UI-08): pins the currently active shooting script to index 0 when `pinActiveToTop` is true,
    /// while preserving canonical shoot order (`fullIndex`) for all other scripts in the session.
    static func orderedSessionQueue(
        items: [(fullIndex: Int, item: ScriptItem)],
        activeSelectedID: UUID?,
        pinActiveToTop: Bool
    ) -> [(fullIndex: Int, item: ScriptItem)] {
        guard pinActiveToTop,
              let activeID = activeSelectedID,
              let activePos = items.firstIndex(where: { $0.item.id == activeID }),
              activePos > 0 else {
            return items
        }
        var result = items
        let pinned = result.remove(at: activePos)
        result.insert(pinned, at: 0)
        return result
    }

    var activeScript: ScriptItem? {
        if let id = selectedScriptID, let found = scripts.first(where: { $0.id == id }) {
            return found
        }
        return scripts.first
    }

    /// Dynamic product categories derived from existing scripts, always guaranteeing `"通用"` is available.
    var allCategories: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for item in scripts {
            let cat = item.category.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cat.isEmpty && !seen.contains(cat) {
                seen.insert(cat)
                ordered.append(cat)
            }
        }
        if !seen.contains(Self.defaultCategory) {
            ordered.append(Self.defaultCategory)
        }
        return ordered
    }

    /// Dynamic filter strip categories starting with `"全部"`.
    var filterCategories: [String] {
        ["全部"] + allCategories
    }

    /// Unique shoot-day session dates sorted descending (today first if present, then newest shoot day first).
    var allSessionDates: [String] {
        let dates = Set(scripts.map { effectiveSessionDate(for: $0) })
        let today = todaySessionDate
        return dates.sorted { lhs, rhs in
            if lhs == today && rhs != today { return true }
            if rhs == today && lhs != today { return false }
            return lhs > rhs
        }
    }

    func currentIndex(of id: UUID?) -> Int? {
        guard let targetID = id ?? selectedScriptID ?? scripts.first?.id else { return nil }
        return scripts.firstIndex(where: { $0.id == targetID })
    }

    func load() {
        let fileExists = fileManager.fileExists(atPath: fileURL.path)
        let alreadyInitialized = userDefaults.bool(forKey: initializedKey)

        if fileExists {
            do {
                let data = try Data(contentsOf: fileURL)
                let decoded = try ScriptImportCodec.decodeScriptsStorageJSON(data)
                // Respect empty array if the user intentionally deleted all scripts (never resurrect sample scripts!)
                scripts = normalizedOrdering(decoded)
                storageErrorMessage = nil
                userDefaults.set(true, forKey: initializedKey)
            } catch {
                logger.error("Failed to decode scripts JSON: \(error.localizedDescription)")
                let backupName = backupCorruptedScriptsFile()
                scripts = []
                userDefaults.set(true, forKey: initializedKey)
                let msg = "脚本文件损坏，已自动备份原文件为 \(backupName)"
                storageErrorMessage = msg
                onStorageError?(msg)
            }
        } else if alreadyInitialized {
            scripts = []
        } else {
            scripts = normalizedOrdering(Self.sampleScripts)
            userDefaults.set(true, forKey: initializedKey)
            save()
        }

        if let savedIDStr = userDefaults.string(forKey: selectedKey),
           let savedUUID = UUID(uuidString: savedIDStr),
           scripts.contains(where: { $0.id == savedUUID }) {
            selectedScriptID = savedUUID
        } else {
            selectedScriptID = scripts.first?.id
        }
    }

    @discardableResult
    private func backupCorruptedScriptsFile() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let stem = fileURL.deletingPathExtension().lastPathComponent
        let ext = fileURL.pathExtension
        let backupName = ext.isEmpty ? "\(stem).\(stamp).bak" : "\(stem).\(stamp).\(ext).bak"
        let backupURL = fileURL.deletingLastPathComponent().appendingPathComponent(backupName)

        do {
            if fileManager.fileExists(atPath: backupURL.path) {
                try fileManager.removeItem(at: backupURL)
            }
            try fileManager.moveItem(at: fileURL, to: backupURL)
            logger.info("Backed up corrupted scripts file to \(backupURL.lastPathComponent)")
        } catch {
            logger.error("Failed to back up corrupted scripts file: \(error.localizedDescription)")
        }
        return backupName
    }

    /// Enqueues an asynchronous atomic JSON write on `ioQueue` with generation-based stale-write skipping.
    func save() {
        let snapshot = scripts
        let generation = saveGenerationLock.withLock { gen -> Int in
            gen += 1
            return gen
        }
        let targetURL = fileURL

        ioQueue.async { [weak self] in
            guard let self else { return }
            let latestGen = self.saveGenerationLock.withLock { $0 }
            guard generation == latestGen else { return }

            do {
                let data = try ScriptImportCodec.encodeScriptsStorageJSON(snapshot)
                try data.write(to: targetURL, options: [.atomic])
                DispatchQueue.main.async {
                    if self.storageErrorMessage != nil {
                        self.storageErrorMessage = nil
                    }
                }
            } catch {
                self.logger.error("Failed to save scripts JSON: \(error.localizedDescription)")
                let msg = "脚本保存失败：\(error.localizedDescription)"
                DispatchQueue.main.async {
                    self.storageErrorMessage = msg
                    self.onStorageError?(msg)
                }
            }
        }
    }

    /// Synchronously drains any pending background JSON writes (call when entering background or in tests).
    func flushPendingSaves() {
        ioQueue.sync {}
    }

    func select(_ script: ScriptItem) {
        selectedScriptID = script.id
    }

    @discardableResult
    func selectNextScript() -> ScriptItem? {
        guard !scripts.isEmpty else { return nil }
        guard let idx = currentIndex(of: selectedScriptID) else {
            selectedScriptID = scripts.first?.id
            return scripts.first
        }
        let nextIdx = idx + 1
        guard nextIdx < scripts.count else { return nil }
        let nextItem = scripts[nextIdx]
        selectedScriptID = nextItem.id
        return nextItem
    }

    @discardableResult
    func selectPreviousScript() -> ScriptItem? {
        guard !scripts.isEmpty else { return nil }
        guard let idx = currentIndex(of: selectedScriptID) else {
            selectedScriptID = scripts.first?.id
            return scripts.first
        }
        let prevIdx = idx - 1
        guard prevIdx >= 0 else { return nil }
        let prevItem = scripts[prevIdx]
        selectedScriptID = prevItem.id
        return prevItem
    }

    func moveScripts(fromOffsets: IndexSet, toOffset: Int) {
        var reordered = scripts
        moveArrayElements(&reordered, fromOffsets: fromOffsets, toOffset: toOffset)
        scripts = reindex(reordered)
        save()
    }

    /// Reorders a visible subset (such as today's shoot session) while keeping scripts from other dates intact in their relative slots.
    func moveScriptsInSubset(subsetIDs: [UUID], fromOffsets: IndexSet, toOffset: Int) {
        guard subsetIDs.count >= 2 else { return }
        var reorderedIDs = subsetIDs
        moveArrayElements(&reorderedIDs, fromOffsets: fromOffsets, toOffset: toOffset)

        let idSet = Set(subsetIDs)
        let lookup = Dictionary(uniqueKeysWithValues: scripts.filter { idSet.contains($0.id) }.map { ($0.id, $0) })
        var replacementIterator = reorderedIDs.compactMap { lookup[$0] }.makeIterator()

        let merged = scripts.map { item -> ScriptItem in
            if idSet.contains(item.id), let next = replacementIterator.next() {
                return next
            }
            return item
        }
        scripts = reindex(merged)
        save()
    }

    func toggleDone(id: UUID) {
        guard let idx = scripts.firstIndex(where: { $0.id == id }) else { return }
        scripts[idx].isDone.toggle()
        save()
    }

    func setDone(id: UUID, isDone: Bool) {
        guard let idx = scripts.firstIndex(where: { $0.id == id }) else { return }
        scripts[idx].isDone = isDone
        save()
    }

    @discardableResult
    func addScript(
        title: String,
        category: String = ScriptItem.defaultCategory,
        content: String,
        sessionDate: String? = nil,
        actor: String? = nil
    ) -> ScriptItem {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? autoTitle(from: content)
            : title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSession = sessionDate?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSession = (trimmedSession?.isEmpty == false) ? trimmedSession! : todaySessionDate
        let nextOrder = (scripts.map(\.orderIndex).max() ?? -1) + 1
        let item = ScriptItem(
            title: cleanTitle,
            category: category,
            content: content,
            updatedAt: nowProvider(),
            sessionDate: resolvedSession,
            actor: actor,
            orderIndex: nextOrder,
            isDone: false,
            shotNumber: nextOrder + 1
        )
        scripts.append(item)
        scripts = reindex(scripts)
        selectedScriptID = item.id
        save()
        return item
    }

    func updateScript(_ item: ScriptItem) {
        guard let idx = scripts.firstIndex(where: { $0.id == item.id }) else { return }
        var updated = item
        updated.updatedAt = Date()
        let cleanCat = updated.category.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.category = cleanCat.isEmpty ? Self.defaultCategory : cleanCat
        scripts[idx] = updated
        save()
    }

    func deleteScript(_ item: ScriptItem) {
        scripts.removeAll { $0.id == item.id }
        scripts = reindex(scripts)
        if selectedScriptID == item.id {
            selectedScriptID = scripts.first?.id
        }
        save()
    }

    func deleteSession(sessionDate: String) {
        let target = sessionDate.trimmingCharacters(in: .whitespacesAndNewlines)
        scripts.removeAll { effectiveSessionDate(for: $0) == target }
        scripts = reindex(scripts)
        if let selected = selectedScriptID, !scripts.contains(where: { $0.id == selected }) {
            selectedScriptID = scripts.first?.id
        }
        save()
    }

    func autoTitle(from content: String) -> String {
        ScriptImportCodec.autoTitle(from: content)
    }

    // MARK: - Batch Import & Backup Export

    /// Asynchronous file import: performs security-scoped file read & decoding on a background `.userInitiated` task,
    /// then commits once on `@MainActor`. Returns `nil` if superseded by a newer import.
    @MainActor
    @discardableResult
    func importFromFileURLAsync(
        _ url: URL,
        replaceMode: ScriptImportReplaceMode = .append,
        beforeCommit: (@Sendable () async -> Void)? = nil
    ) async throws -> BatchImportResult? {
        let myGen = nextImportGeneration()
        let batch = try await Task.detached(priority: .userInitiated) {
            try ScriptImportCodec.readAndDecodeFileURL(url)
        }.value

        if let beforeCommit {
            await beforeCommit()
        }

        guard isCurrentImportGeneration(myGen) else { return nil }
        let result = commitImportedBatch(batch, replaceMode: replaceMode)
        pendingImportNotice = result.summary
        return result
    }

    /// Asynchronous data import: decodes off the main thread and commits once on `@MainActor`.
    /// Returns `nil` if superseded by a newer import.
    @MainActor
    @discardableResult
    func importFromDataAsync(
        _ data: Data,
        filename: String? = nil,
        replaceMode: ScriptImportReplaceMode = .append,
        beforeCommit: (@Sendable () async -> Void)? = nil
    ) async throws -> BatchImportResult? {
        let myGen = nextImportGeneration()
        let batch = try await Task.detached(priority: .userInitiated) {
            try ScriptImportCodec.decodeImportData(data, filename: filename)
        }.value

        if let beforeCommit {
            await beforeCommit()
        }

        guard isCurrentImportGeneration(myGen) else { return nil }
        return commitImportedBatch(batch, replaceMode: replaceMode)
    }

    /// Asynchronous clipboard/text import: validates size limit (`ScriptImportCodec.maxClipboardBytes`)
    /// and parses off the main thread, then commits once on `@MainActor`. Returns `nil` if superseded.
    @MainActor
    @discardableResult
    func importFromTextAsync(
        _ rawText: String,
        filename: String? = nil,
        replaceMode: ScriptImportReplaceMode = .append,
        beforeCommit: (@Sendable () async -> Void)? = nil
    ) async throws -> BatchImportResult? {
        let myGen = nextImportGeneration()
        let batch = try await Task.detached(priority: .userInitiated) {
            try ScriptImportCodec.decodeClipboardText(rawText, filename: filename)
        }.value

        if let beforeCommit {
            await beforeCommit()
        }

        guard isCurrentImportGeneration(myGen) else { return nil }
        guard !batch.items.isEmpty else {
            return BatchImportResult(importedCount: 0, sessionDate: nil, firstImportedID: nil, summary: "没有可导入的文本内容")
        }
        return commitImportedBatch(batch, replaceMode: replaceMode)
    }

    @discardableResult
    func importFromFileURL(
        _ url: URL,
        replaceMode: ScriptImportReplaceMode = .append
    ) throws -> BatchImportResult {
        _ = nextImportGeneration()
        let batch = try ScriptImportCodec.readAndDecodeFileURL(url)
        let result = commitImportedBatch(batch, replaceMode: replaceMode)
        pendingImportNotice = result.summary
        return result
    }

    @discardableResult
    func importFromFileURL(_ url: URL, replaceSession: Bool) throws -> BatchImportResult {
        try importFromFileURL(url, replaceMode: replaceSession ? .replaceMatchingSessions : .append)
    }

    @discardableResult
    func importFromData(
        _ data: Data,
        filename: String? = nil,
        replaceMode: ScriptImportReplaceMode = .append
    ) throws -> BatchImportResult {
        _ = nextImportGeneration()
        let batch = try ScriptImportCodec.decodeImportData(data, filename: filename)
        return commitImportedBatch(batch, replaceMode: replaceMode)
    }

    @discardableResult
    func importFromData(
        _ data: Data,
        filename: String? = nil,
        replaceSession: Bool
    ) throws -> BatchImportResult {
        try importFromData(
            data,
            filename: filename,
            replaceMode: replaceSession ? .replaceMatchingSessions : .append
        )
    }

    /// Smart text import for clipboard or TXT: tries JSON first, then multi-script TXT splitting, then single script.
    @discardableResult
    func importFromText(
        _ rawText: String,
        filename: String? = nil,
        replaceMode: ScriptImportReplaceMode = .append
    ) -> BatchImportResult {
        _ = nextImportGeneration()
        let batch = ScriptImportCodec.decodeImportText(rawText, filename: filename, allowJSONRetry: true)
        guard !batch.items.isEmpty else {
            return BatchImportResult(importedCount: 0, sessionDate: nil, firstImportedID: nil, summary: "没有可导入的文本内容")
        }
        return commitImportedBatch(batch, replaceMode: replaceMode)
    }

    private func nextImportGeneration() -> Int {
        importGenerationLock.withLock { gen -> Int in
            gen += 1
            return gen
        }
    }

    private func isCurrentImportGeneration(_ generation: Int) -> Bool {
        importGenerationLock.withLock { $0 == generation }
    }

    @discardableResult
    func importFromText(
        _ rawText: String,
        filename: String? = nil,
        replaceSession: Bool
    ) -> BatchImportResult {
        importFromText(
            rawText,
            filename: filename,
            replaceMode: replaceSession ? .replaceMatchingSessions : .append
        )
    }

    /// Exports the full script library as pretty-printed UTF-8 JSON backup.
    func exportBackupJSON() throws -> Data {
        try ScriptImportCodec.encodeBackupJSON(scripts: scripts)
    }

    /// Commits an already-decoded script batch onto `@MainActor` (used by `ScriptListView` after same-day duplicate confirmation).
    @discardableResult
    func commitDecodedBatch(
        _ batch: DecodedScriptBatch,
        replaceMode: ScriptImportReplaceMode = .append
    ) -> BatchImportResult {
        _ = nextImportGeneration()
        let result = commitImportedBatch(batch, replaceMode: replaceMode)
        pendingImportNotice = result.summary
        return result
    }

    // MARK: - Internal Import Commit & Helpers

    private func commitImportedBatch(
        _ batch: DecodedScriptBatch,
        replaceMode: ScriptImportReplaceMode
    ) -> BatchImportResult {
        guard !batch.items.isEmpty else {
            return BatchImportResult(importedCount: 0, sessionDate: batch.primarySessionDate, firstImportedID: nil, summary: "没有可导入的脚本")
        }

        let fallbackToday = todaySessionDate

        switch replaceMode {
        case .append:
            break
        case .replaceMatchingSessions:
            if !batch.sessionDates.isEmpty {
                scripts.removeAll { item in
                    batch.sessionDates.contains(effectiveSessionDate(for: item))
                }
            }
        case .replaceSession(let targetSession):
            let cleanTarget = targetSession.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTarget.isEmpty {
                scripts.removeAll { effectiveSessionDate(for: $0) == cleanTarget }
            }
        case .replaceAll:
            scripts.removeAll()
        }

        let forcedTargetSession: String? = {
            if case .replaceSession(let target) = replaceMode {
                let clean = target.trimmingCharacters(in: .whitespacesAndNewlines)
                return clean.isEmpty ? nil : clean
            }
            return nil
        }()

        // Always guarantee unique UUIDs across remaining scripts AND within incoming batch,
        // and automatically stamp today's MMdd shoot session when an imported script lacks an explicit date (UI-08).
        var usedIDs = Set(scripts.map(\.id))
        let deduplicatedIncoming: [ScriptItem] = batch.items.map { item in
            var copy = item
            if usedIDs.contains(copy.id) {
                copy.id = UUID()
            }
            usedIDs.insert(copy.id)
            let existingSession = copy.sessionDate?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let forcedTargetSession, existingSession == nil || existingSession!.isEmpty {
                copy.sessionDate = forcedTargetSession
            } else if existingSession == nil || existingSession!.isEmpty {
                copy.sessionDate = fallbackToday
            }
            return copy
        }

        scripts.append(contentsOf: deduplicatedIncoming)
        scripts = reindex(scripts)

        let firstID = deduplicatedIncoming.first?.id
        if let firstID {
            selectedScriptID = firstID
        }
        save()

        let resolvedPrimarySession = forcedTargetSession
            ?? batch.primarySessionDate
            ?? deduplicatedIncoming.first?.sessionDate
            ?? fallbackToday
        let summary = "已归入 \(resolvedPrimarySession) 场次 · 共导入 \(deduplicatedIncoming.count) 条口播脚本"
        pendingImportNotice = summary

        return BatchImportResult(
            importedCount: deduplicatedIncoming.count,
            sessionDate: resolvedPrimarySession,
            firstImportedID: firstID,
            summary: summary
        )
    }

    private func normalizedOrdering(_ items: [ScriptItem]) -> [ScriptItem] {
        // If legacy items all had default orderIndex == 0, preserve their file order
        let allZero = items.allSatisfy { $0.orderIndex == 0 }
        let ordered = allZero ? items : items.sorted { $0.orderIndex < $1.orderIndex }
        return reindex(ordered)
    }

    private func reindex(_ items: [ScriptItem]) -> [ScriptItem] {
        items.enumerated().map { idx, item in
            var copy = item
            copy.orderIndex = idx
            return copy
        }
    }

    private func moveArrayElements<T>(_ array: inout [T], fromOffsets: IndexSet, toOffset: Int) {
        let moving = fromOffsets.sorted().map { array[$0] }
        let removedBeforeDestination = fromOffsets.filter { $0 < toOffset }.count
        for index in fromOffsets.sorted(by: >) {
            array.remove(at: index)
        }
        let target = max(0, min(toOffset - removedBeforeDestination, array.count))
        array.insert(contentsOf: moving, at: target)
    }

    private static var sampleScripts: [ScriptItem] {
        [
            ScriptItem(
                title: "红参饮-示例钩子",
                category: "红参饮",
                content: """
                演员：我劝大家，哈药的红参黄芪阿胶饮还是先看清配料再喝！

                （举起产品展示瓶身）首段会自动高亮成暖黄色，括号里的动作提示和行首角色名会自动弱化显示，并且不会干扰语音跟读和字数统计。

                支持直接从微信、企微「用原感相机打开」或文件导入当天拍摄筹备 JSON / TXT，自动归入今日场次并置顶当前拍摄条。

                手指可以直接在提词文字区上下拖动定位，录制中也能随时按需微调。
                """,
                orderIndex: 0,
                shotNumber: 1
            ),
            ScriptItem(
                title: "钙铁锌-示例模板",
                category: "钙铁锌",
                content: """
                家里有挑食不爱吃饭的小朋友，这条千万别划走！

                很多宝妈不知道，孩子胃口差、夜里爱出汗，其实是缺了关键的钙铁锌。

                （近景展示蓝瓶）哈药蓝瓶钙铁锌口服液，酸酸甜甜孩子主动要着喝，老牌子配料干净，宝妈闭眼入也放心。
                """,
                orderIndex: 1,
                shotNumber: 2
            )
        ]
    }
}
