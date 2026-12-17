import Foundation
import Combine
import CoreFoundation
import os

struct ScriptItem: Identifiable, Codable, Equatable {
    static let defaultCategory = "通用"

    var id: UUID
    var title: String
    var category: String
    var content: String
    var updatedAt: Date
    var sessionDate: String?
    var actor: String?
    var orderIndex: Int
    var isDone: Bool
    var shotNumber: Int?

    init(
        id: UUID = UUID(),
        title: String,
        category: String = ScriptItem.defaultCategory,
        content: String,
        updatedAt: Date = Date(),
        sessionDate: String? = nil,
        actor: String? = nil,
        orderIndex: Int = 0,
        isDone: Bool = false,
        shotNumber: Int? = nil
    ) {
        self.id = id
        self.title = title
        let cleanCat = category.trimmingCharacters(in: .whitespacesAndNewlines)
        self.category = cleanCat.isEmpty ? ScriptItem.defaultCategory : cleanCat
        self.content = content
        self.updatedAt = updatedAt
        self.sessionDate = sessionDate
        self.actor = actor
        self.orderIndex = orderIndex
        self.isDone = isDone
        self.shotNumber = shotNumber
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, category, content, updatedAt
        case sessionDate, actor, orderIndex, isDone, shotNumber
    }

    /// Tolerant Codable decoding so legacy v1.x scripts.json files migrate 100% losslessly without ever wiping user scripts.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.title = (try? container.decodeIfPresent(String.self, forKey: .title)) ?? "未命名口播稿"
        let rawCat = (try? container.decodeIfPresent(String.self, forKey: .category)) ?? ScriptItem.defaultCategory
        let cleanCat = rawCat.trimmingCharacters(in: .whitespacesAndNewlines)
        self.category = cleanCat.isEmpty ? ScriptItem.defaultCategory : cleanCat
        self.content = (try? container.decodeIfPresent(String.self, forKey: .content)) ?? ""
        self.updatedAt = (try? container.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? Date()
        self.sessionDate = try? container.decodeIfPresent(String.self, forKey: .sessionDate)
        self.actor = try? container.decodeIfPresent(String.self, forKey: .actor)
        self.orderIndex = (try? container.decodeIfPresent(Int.self, forKey: .orderIndex)) ?? 0
        self.isDone = (try? container.decodeIfPresent(Bool.self, forKey: .isDone)) ?? false
        self.shotNumber = try? container.decodeIfPresent(Int.self, forKey: .shotNumber)
    }

    /// Parsed single-source-of-truth segments, hook range, spoken char count & duration.
    var parsed: ParsedScript {
        ScriptTextParser.parse(content)
    }

    /// Effective spoken character count (excludes role prefixes, stage directions, punctuation, and whitespace).
    var spokenCharCount: Int {
        parsed.spokenCharCount
    }

    /// Estimated speaking duration string (e.g. "约32秒" / "约1分40秒").
    var estimatedDurationText: String {
        parsed.formattedDuration
    }

    /// Formats the 0-based list index as a shoot-order badge (e.g. "#01").
    func displayOrderLabel(index: Int) -> String {
        String(format: "#%02d", index + 1)
    }

    /// Legacy helper preserved for backward compatibility.
    var hookAndBody: (hook: String, body: String) {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", "") }

        if let doubleBreak = trimmed.range(of: "\n\n") {
            let hook = String(trimmed[..<doubleBreak.lowerBound])
            let body = String(trimmed[doubleBreak.upperBound...])
            return (hook, "\n\n" + body)
        }
        if let singleBreak = trimmed.range(of: "\n") {
            let hook = String(trimmed[..<singleBreak.lowerBound])
            let body = String(trimmed[singleBreak.upperBound...])
            return (hook, "\n" + body)
        }
        return (trimmed, "")
    }
}

struct BatchImportResult: Equatable {
    let importedCount: Int
    let sessionDate: String?
    let firstImportedID: UUID?
    let summary: String
}

enum ScriptImportError: LocalizedError, Equatable {
    case emptyInput
    case unrecognizedFormat
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "导入内容为空，没有找到可解析的口播脚本"
        case .unrecognizedFormat:
            return "无法识别文件格式，请导入 shoot-prep 提词 JSON、原感提词备份 JSON 或 TXT 文本"
        case .encodingFailed:
            return "文本编码无法解码，请确认文件为 UTF-8 格式"
        }
    }
}

// MARK: - Import / Backup Wire Schemas

private struct ShootPrepImportPayload: Decodable {
    let date: String?
    let actors: String?
    let scripts: [ShootPrepScriptEntry]
}

private struct ShootPrepScriptEntry: Decodable {
    let name: String
    let product: String?
    let lines: [String]
}

private struct PurePrompterBackupPayload: Codable {
    let version: Int
    let exportedAt: Date
    let scripts: [ScriptItem]
}

// MARK: - ScriptStore

final class ScriptStore: ObservableObject {
    static let defaultCategory = ScriptItem.defaultCategory

    @Published var scripts: [ScriptItem] = []
    @Published var storageErrorMessage: String?
    @Published var pendingImportNotice: String?
    var onStorageError: ((String) -> Void)?
    @Published var selectedScriptID: UUID? {
        didSet {
            if let id = selectedScriptID {
                UserDefaults.standard.set(id.uuidString, forKey: selectedKey)
            } else {
                UserDefaults.standard.removeObject(forKey: selectedKey)
            }
        }
    }

    private let logger = Logger(subsystem: "com.pureprompter.camera", category: "ScriptStore")
    private let fileURL: URL
    private let selectedKey = "pp_selected_script_id"
    private let initializedKey = "pp_scripts_initialized_v1"

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.fileURL = docs.appendingPathComponent("pure_prompter_scripts.json")
        load()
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

    /// Unique non-empty session dates sorted descending (newest shoot day first).
    var allSessionDates: [String] {
        let dates = Set(scripts.compactMap { item -> String? in
            guard let d = item.sessionDate?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty else {
                return nil
            }
            return d
        })
        return dates.sorted(by: >)
    }

    func currentIndex(of id: UUID?) -> Int? {
        guard let targetID = id ?? selectedScriptID ?? scripts.first?.id else { return nil }
        return scripts.firstIndex(where: { $0.id == targetID })
    }

    func load() {
        let fileExists = FileManager.default.fileExists(atPath: fileURL.path)
        let alreadyInitialized = UserDefaults.standard.bool(forKey: initializedKey)

        if fileExists {
            do {
                let data = try Data(contentsOf: fileURL)
                let decoded = try makeFlexibleJSONDecoder().decode([ScriptItem].self, from: data)
                // Respect empty array if the user intentionally deleted all scripts (never resurrect sample scripts!)
                scripts = normalizedOrdering(decoded)
                storageErrorMessage = nil
                UserDefaults.standard.set(true, forKey: initializedKey)
            } catch {
                logger.error("Failed to decode scripts JSON: \(error.localizedDescription)")
                backupCorruptedScriptsFile()
                scripts = []
                UserDefaults.standard.set(true, forKey: initializedKey)
                let msg = "脚本文件损坏，已自动备份原文件为 pure_prompter_scripts.json.bak"
                storageErrorMessage = msg
                onStorageError?(msg)
            }
        } else if alreadyInitialized {
            scripts = []
        } else {
            scripts = normalizedOrdering(Self.sampleScripts)
            UserDefaults.standard.set(true, forKey: initializedKey)
            save()
        }

        if let savedIDStr = UserDefaults.standard.string(forKey: selectedKey),
           let savedUUID = UUID(uuidString: savedIDStr),
           scripts.contains(where: { $0.id == savedUUID }) {
            selectedScriptID = savedUUID
        } else {
            selectedScriptID = scripts.first?.id
        }
    }

    private func backupCorruptedScriptsFile() {
        let backupURL = fileURL.appendingPathExtension("bak")
        do {
            if FileManager.default.fileExists(atPath: backupURL.path) {
                try FileManager.default.removeItem(at: backupURL)
            }
            try FileManager.default.moveItem(at: fileURL, to: backupURL)
            logger.info("Backed up corrupted scripts file to \(backupURL.lastPathComponent)")
        } catch {
            logger.error("Failed to back up corrupted scripts file: \(error.localizedDescription)")
        }
    }

    func save() {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(scripts)
            try data.write(to: fileURL, options: [.atomic])
            if storageErrorMessage != nil {
                DispatchQueue.main.async {
                    self.storageErrorMessage = nil
                }
            }
        } catch {
            logger.error("Failed to save scripts JSON: \(error.localizedDescription)")
            let msg = "脚本保存失败：\(error.localizedDescription)"
            DispatchQueue.main.async {
                self.storageErrorMessage = msg
                self.onStorageError?(msg)
            }
        }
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
        let nextOrder = (scripts.map(\.orderIndex).max() ?? -1) + 1
        let item = ScriptItem(
            title: cleanTitle,
            category: category,
            content: content,
            sessionDate: sessionDate,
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
        scripts.removeAll { $0.sessionDate == sessionDate }
        scripts = reindex(scripts)
        if let selected = selectedScriptID, !scripts.contains(where: { $0.id == selected }) {
            selectedScriptID = scripts.first?.id
        }
        save()
    }

    func autoTitle(from content: String) -> String {
        let firstLine = content
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
            .first ?? ""
        if firstLine.isEmpty { return "未命名口播稿" }
        return String(firstLine.prefix(16))
    }

    // MARK: - Batch Import & Backup Export

    @discardableResult
    func importFromFileURL(_ url: URL, replaceSession: Bool = false) throws -> BatchImportResult {
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let data = try Data(contentsOf: url)
        let result = try importFromData(data, filename: url.lastPathComponent, replaceSession: replaceSession)
        pendingImportNotice = result.summary
        return result
    }

    /// Imports scripts from:
    /// 1) `shoot-prep-workflow` JSON (`{date, actors, scripts:[{name, product, lines:[String]}]}`),
    /// 2) PurePrompter backup JSON (`{version, scripts:[ScriptItem]}` or `[ScriptItem]`),
    /// 3) Plain text `{MMDD}题词.txt` (multi-script or single script).
    @discardableResult
    func importFromData(
        _ data: Data,
        filename: String? = nil,
        replaceSession: Bool = false
    ) throws -> BatchImportResult {
        guard !data.isEmpty else { throw ScriptImportError.emptyInput }

        let decoder = makeFlexibleJSONDecoder()

        // 1. Try shoot-prep-workflow JSON
        if let shootPrep = try? decoder.decode(ShootPrepImportPayload.self, from: data),
           !shootPrep.scripts.isEmpty {
            let sessionDate = normalizedNonEmpty(shootPrep.date) ?? extractDateFromFilename(filename)
            let actor = normalizedNonEmpty(shootPrep.actors)
            let incoming: [ScriptItem] = shootPrep.scripts.enumerated().map { idx, entry in
                let content = entry.lines.joined(separator: "\n")
                let title = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let product = normalizedNonEmpty(entry.product) ?? Self.defaultCategory
                return ScriptItem(
                    title: title.isEmpty ? autoTitle(from: content) : title,
                    category: product,
                    content: content,
                    sessionDate: sessionDate,
                    actor: actor,
                    orderIndex: idx,
                    isDone: false,
                    shotNumber: idx + 1
                )
            }
            return commitImportedScripts(incoming, sessionDate: sessionDate, replaceSession: replaceSession)
        }

        // 2. Try PurePrompter backup envelope {version, exportedAt, scripts}
        if let backup = try? decoder.decode(PurePrompterBackupPayload.self, from: data),
           !backup.scripts.isEmpty {
            let existingIDs = Set(scripts.map(\.id))
            let incoming: [ScriptItem] = backup.scripts.enumerated().map { idx, item in
                var copy = item
                if !replaceSession && existingIDs.contains(copy.id) {
                    copy.id = UUID()
                }
                copy.orderIndex = idx
                return copy
            }
            let sessionDate = incoming.compactMap(\.sessionDate).first
            return commitImportedScripts(incoming, sessionDate: sessionDate, replaceSession: replaceSession)
        }

        // 3. Try raw [ScriptItem] JSON array
        if let rawItems = try? decoder.decode([ScriptItem].self, from: data),
           !rawItems.isEmpty {
            let existingIDs = Set(scripts.map(\.id))
            let incoming: [ScriptItem] = rawItems.enumerated().map { idx, item in
                var copy = item
                if !replaceSession && existingIDs.contains(copy.id) {
                    copy.id = UUID()
                }
                copy.orderIndex = idx
                return copy
            }
            let sessionDate = incoming.compactMap(\.sessionDate).first
            return commitImportedScripts(incoming, sessionDate: sessionDate, replaceSession: replaceSession)
        }

        // 4. Fallback to UTF-8 / UTF-16 plain text (allowJSONRetry: false prevents mutual recursion)
        guard let decodedText = decodePlainText(from: data) else {
            throw ScriptImportError.encodingFailed
        }
        let trimmed = decodedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ScriptImportError.emptyInput
        }
        return importFromTextInternal(
            trimmed,
            filename: filename,
            replaceSession: replaceSession,
            allowJSONRetry: false
        )
    }

    /// Smart text import for clipboard or TXT: tries JSON first, then multi-script TXT splitting, then single script.
    @discardableResult
    func importFromText(
        _ rawText: String,
        filename: String? = nil,
        replaceSession: Bool = false
    ) -> BatchImportResult {
        importFromTextInternal(
            rawText,
            filename: filename,
            replaceSession: replaceSession,
            allowJSONRetry: true
        )
    }

    private func importFromTextInternal(
        _ rawText: String,
        filename: String?,
        replaceSession: Bool,
        allowJSONRetry: Bool
    ) -> BatchImportResult {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return BatchImportResult(importedCount: 0, sessionDate: nil, firstImportedID: nil, summary: "没有可导入的文本内容")
        }

        // Try JSON once if clipboard looks like a JSON object or array
        if allowJSONRetry,
           ((trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]"))) {
            if let data = trimmed.data(using: .utf8),
               let jsonResult = try? importFromData(data, filename: filename, replaceSession: replaceSession) {
                return jsonResult
            }
        }

        // Try shoot-prep {MMDD}题词.txt multi-script format first
        if let parsedTXT = parseShootPrepTXT(trimmed, filename: filename), !parsedTXT.items.isEmpty {
            return commitImportedScripts(
                parsedTXT.items,
                sessionDate: parsedTXT.sessionDate,
                replaceSession: replaceSession
            )
        }

        // Try generic multi-script splitting (#01 / 【01】 / === / ---)
        let genericItems = parseGenericMultiScriptTXT(trimmed, filename: filename)
        if genericItems.count >= 2 {
            let sessionDate = extractDateFromFilename(filename)
            return commitImportedScripts(genericItems, sessionDate: sessionDate, replaceSession: replaceSession)
        }

        // Fallback: single script
        let sessionDate = extractDateFromFilename(filename)
        let fallbackTitle = filename.flatMap { stem -> String? in
            let name = URL(fileURLWithPath: stem).deletingPathExtension().lastPathComponent
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : name
        } ?? autoTitle(from: trimmed)

        let single = ScriptItem(
            title: fallbackTitle,
            category: Self.defaultCategory,
            content: trimmed,
            sessionDate: sessionDate,
            orderIndex: 0,
            isDone: false,
            shotNumber: 1
        )
        return commitImportedScripts([single], sessionDate: sessionDate, replaceSession: replaceSession)
    }

    /// Exports the full script library as pretty-printed UTF-8 JSON backup.
    func exportBackupJSON() throws -> Data {
        let payload = PurePrompterBackupPayload(
            version: 2,
            exportedAt: Date(),
            scripts: scripts
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(payload)
    }

    // MARK: - Internal Import Helpers

    private func commitImportedScripts(
        _ incoming: [ScriptItem],
        sessionDate: String?,
        replaceSession: Bool
    ) -> BatchImportResult {
        guard !incoming.isEmpty else {
            return BatchImportResult(importedCount: 0, sessionDate: sessionDate, firstImportedID: nil, summary: "没有可导入的脚本")
        }

        if replaceSession {
            if let date = sessionDate, !date.isEmpty {
                scripts.removeAll { $0.sessionDate == date }
            } else {
                scripts.removeAll()
            }
        }

        scripts.append(contentsOf: incoming)
        scripts = reindex(scripts)

        let firstID = incoming.first?.id
        if let firstID {
            selectedScriptID = firstID
        }
        save()

        let datePart = sessionDate.map { "\($0) 场次 · " } ?? ""
        let summary = "已导入 \(datePart)\(incoming.count) 条口播脚本"
        pendingImportNotice = summary

        return BatchImportResult(
            importedCount: incoming.count,
            sessionDate: sessionDate,
            firstImportedID: firstID,
            summary: summary
        )
    }

    /// Parses `shoot-prep-workflow` `{MMDD}题词.txt` format:
    /// Header (`拍摄日期：1216`, `演员：...`) + sections headed by `【脚本1】name [product] 320字`,
    /// automatically stripping `====` borders and trailing `校验汇总`.
    private func parseShootPrepTXT(
        _ text: String,
        filename: String?
    ) -> (sessionDate: String?, items: [ScriptItem])? {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var detectedDate = extractDateFromFilename(filename)
        var detectedActor: String?

        let headerRegex = try? NSRegularExpression(pattern: #"^【脚本\s*(\d+)】\s*(.+)$"#)
        guard let headerRegex else { return nil }

        struct RawSection {
            let shotNumber: Int
            let title: String
            let category: String
            var bodyLines: [String]
        }

        var sections: [RawSection] = []
        var currentSection: RawSection?

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Stop when hitting the summary footer generated by shoot_prep.py
            if trimmed == "校验汇总" || trimmed.hasPrefix("!! 警告：") {
                break
            }

            // Skip decorative separator lines (====== or !!!!!!)
            if isDecoratorLine(trimmed) {
                continue
            }

            if currentSection == nil {
                if trimmed.hasPrefix("拍摄日期：") || trimmed.hasPrefix("拍摄日期:") {
                    let val = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { detectedDate = val }
                    continue
                }
                if trimmed.hasPrefix("演员：") || trimmed.hasPrefix("演员:") {
                    let val = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { detectedActor = val }
                    continue
                }
            }

            let nsLine = trimmed as NSString
            if let match = headerRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: nsLine.length)),
               match.numberOfRanges >= 3 {
                if let existing = currentSection {
                    sections.append(existing)
                }
                let numStr = nsLine.substring(with: match.range(at: 1))
                let rest = nsLine.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
                let (title, category) = parseShootPrepHeaderMeta(rest)
                currentSection = RawSection(
                    shotNumber: Int(numStr) ?? (sections.count + 1),
                    title: title,
                    category: category,
                    bodyLines: []
                )
            } else if currentSection != nil {
                currentSection?.bodyLines.append(line)
            }
        }

        if let last = currentSection {
            sections.append(last)
        }

        guard !sections.isEmpty else { return nil }

        let items: [ScriptItem] = sections.enumerated().compactMap { idx, sec in
            let content = sec.bodyLines.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else { return nil }
            return ScriptItem(
                title: sec.title.isEmpty ? autoTitle(from: content) : sec.title,
                category: sec.category,
                content: content,
                sessionDate: detectedDate,
                actor: detectedActor,
                orderIndex: idx,
                isDone: false,
                shotNumber: sec.shotNumber
            )
        }

        return (detectedDate, items)
    }

    /// Extracts `(title, productCategory)` from `"[促销] 俯拍促销 [红参饮]  320字"`.
    private func parseShootPrepHeaderMeta(_ rawHeader: String) -> (String, String) {
        // Strip trailing char count like "320字"
        var working = rawHeader.replacingOccurrences(
            of: #"\s+\d+\s*字\s*$"#,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespaces)

        // Extract trailing "[产品线]"
        if let regex = try? NSRegularExpression(pattern: #"^(.*?)\s*\[([^\[\]]+)\]\s*$"#),
           let match = regex.firstMatch(in: working, range: NSRange(location: 0, length: (working as NSString).length)),
           match.numberOfRanges >= 3 {
            let ns = working as NSString
            let titlePart = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let prodPart = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
            if !titlePart.isEmpty && !prodPart.isEmpty {
                return (titlePart, prodPart)
            }
        }

        working = working.trimmingCharacters(in: .whitespaces)
        return (working.isEmpty ? "未命名口播稿" : working, Self.defaultCategory)
    }

    /// Splits generic multi-script text using `#01` / `【01】` headings or `===` / `---` horizontal rules.
    private func parseGenericMultiScriptTXT(_ text: String, filename: String?) -> [ScriptItem] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        let sessionDate = extractDateFromFilename(filename)

        // Strategy A: Heading markers `#01 标题` or `【01】标题`
        if let headingRegex = try? NSRegularExpression(pattern: #"^(?:#(\d+)|【(\d+)】)\s*(.*)$"#) {
            var chunks: [(shotNumber: Int, title: String, lines: [String])] = []
            var current: (shotNumber: Int, title: String, lines: [String])?

            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                let ns = trimmed as NSString
                if let match = headingRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) {
                    if let existing = current {
                        chunks.append(existing)
                    }
                    let numRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
                    let shotNum = Int(ns.substring(with: numRange)) ?? (chunks.count + 1)
                    let titleText = ns.substring(with: match.range(at: 3)).trimmingCharacters(in: .whitespaces)
                    current = (shotNum, titleText, [])
                } else if current != nil {
                    current?.lines.append(line)
                }
            }
            if let last = current {
                chunks.append(last)
            }

            if chunks.count >= 2 {
                return chunks.enumerated().compactMap { idx, chunk in
                    let body = chunk.lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !body.isEmpty else { return nil }
                    return ScriptItem(
                        title: chunk.title.isEmpty ? autoTitle(from: body) : chunk.title,
                        category: Self.defaultCategory,
                        content: body,
                        sessionDate: sessionDate,
                        orderIndex: idx,
                        isDone: false,
                        shotNumber: chunk.shotNumber
                    )
                }
            }
        }

        // Strategy B: Explicit `===` or `---` separator lines
        var ruleBlocks: [[String]] = [[]]
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isDecoratorLine(trimmed) {
                if !(ruleBlocks.last?.isEmpty ?? true) {
                    ruleBlocks.append([])
                }
            } else {
                ruleBlocks[ruleBlocks.count - 1].append(line)
            }
        }

        let cleanedBlocks = ruleBlocks
            .map { $0.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard cleanedBlocks.count >= 2 else { return [] }

        return cleanedBlocks.enumerated().map { idx, block in
            ScriptItem(
                title: autoTitle(from: block),
                category: Self.defaultCategory,
                content: block,
                sessionDate: sessionDate,
                orderIndex: idx,
                isDone: false,
                shotNumber: idx + 1
            )
        }
    }

    private func isDecoratorLine(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        return trimmed.allSatisfy { $0 == "=" || $0 == "-" || $0 == "!" || $0 == "—" }
    }

    private func decodePlainText(from data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        let gbEncoding = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        return String(data: data, encoding: String.Encoding(rawValue: gbEncoding))
    }

    private func makeFlexibleJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            if let timeInterval = try? container.decode(Double.self) {
                return Date(timeIntervalSinceReferenceDate: timeInterval)
            }
            if let isoString = try? container.decode(String.self) {
                let isoWithFrac = ISO8601DateFormatter()
                isoWithFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let parsed = isoWithFrac.date(from: isoString) {
                    return parsed
                }
                let isoPlain = ISO8601DateFormatter()
                if let parsed = isoPlain.date(from: isoString) {
                    return parsed
                }
            }
            return Date()
        }
        return decoder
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

    private func normalizedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func extractDateFromFilename(_ filename: String?) -> String? {
        guard let filename else { return nil }
        if let regex = try? NSRegularExpression(pattern: #"(?:20\d{2})?(\d{4})"#),
           let match = regex.firstMatch(in: filename, range: NSRange(location: 0, length: (filename as NSString).length)),
           match.numberOfRanges >= 2 {
            return (filename as NSString).substring(with: match.range(at: 1))
        }
        return nil
    }

    private static var sampleScripts: [ScriptItem] {
        [
            ScriptItem(
                title: "红参饮-示例钩子",
                category: "红参饮",
                content: """
                演员：我劝大家，哈药的红参黄芪阿胶饮还是先看清配料再喝！

                （举起产品展示瓶身）首段会自动高亮成暖黄色，括号里的动作提示和行首角色名会自动弱化显示，并且不会干扰语音跟读和字数统计。

                支持直接从微信、企微「用原感提词打开」或局域网网页拖入当天拍摄筹备 JSON，一键按拍摄顺序批量导入。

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

// MARK: - External / LAN Import Bus

/// Central bridge delivering incoming JSON/TXT files from `PurePrompterApp.onOpenURL`
/// and `LocalTransferServer` safely into the active `ScriptStore` (including cold-launch URL buffering).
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

    /// Thread-safe entry point for `LocalTransferServer` to push uploaded JSON/TXT bytes into `ScriptStore`.
    func handleIncomingData(
        _ data: Data,
        filename: String? = nil,
        replaceSession: Bool = false,
        completion: ((Result<BatchImportResult, Error>) -> Void)? = nil
    ) {
        let work = {
            guard let store = self.store else {
                let err = ScriptImportError.emptyInput
                self.latestError = "脚本库尚未就绪，请稍后重试"
                completion?(.failure(err))
                return
            }
            do {
                let result = try store.importFromData(data, filename: filename, replaceSession: replaceSession)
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

    /// Thread-safe snapshot export for `LocalTransferServer` backup download endpoint.
    func exportBackupJSON(completion: @escaping (Result<Data, Error>) -> Void) {
        let work = {
            guard let store = self.store else {
                completion(.failure(ScriptImportError.emptyInput))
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
            let result = try store.importFromFileURL(url, replaceSession: false)
            latestError = nil
            latestResult = result
        } catch {
            latestError = error.localizedDescription
            store.pendingImportNotice = "导入失败：\(error.localizedDescription)"
        }
    }
}
