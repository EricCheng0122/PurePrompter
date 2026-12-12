import Foundation
import os

struct ScriptItem: Identifiable, Codable, Equatable {
    var id: UUID
    var title: String
    var category: String
    var content: String
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        title: String,
        category: String = "通用",
        content: String,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.category = category
        self.content = content
        self.updatedAt = updatedAt
    }

    /// Splits script into (firstParagraphHook, remainingBody) using the first newline or blank line.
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

final class ScriptStore: ObservableObject {
    static let defaultCategories = ["全部", "哈药钙铁锌", "哈药朴雪", "红参黄芪阿胶饮", "通用"]

    @Published var scripts: [ScriptItem] = []
    @Published var storageErrorMessage: String?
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

    func load() {
        let fileExists = FileManager.default.fileExists(atPath: fileURL.path)
        let alreadyInitialized = UserDefaults.standard.bool(forKey: initializedKey)

        if fileExists {
            do {
                let data = try Data(contentsOf: fileURL)
                let decoded = try JSONDecoder().decode([ScriptItem].self, from: data)
                // Respect empty array if the user intentionally deleted all scripts (never resurrect sample scripts!)
                scripts = decoded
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
            scripts = Self.sampleScripts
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
            let data = try JSONEncoder().encode(scripts)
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
    func addScript(title: String, category: String, content: String) -> ScriptItem {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? autoTitle(from: content)
            : title.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = ScriptItem(title: cleanTitle, category: category, content: content)
        scripts.insert(item, at: 0)
        selectedScriptID = item.id
        save()
        return item
    }

    func updateScript(_ item: ScriptItem) {
        guard let idx = scripts.firstIndex(where: { $0.id == item.id }) else { return }
        var updated = item
        updated.updatedAt = Date()
        scripts[idx] = updated
        save()
    }

    func deleteScript(_ item: ScriptItem) {
        scripts.removeAll { $0.id == item.id }
        if selectedScriptID == item.id {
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

    private static var sampleScripts: [ScriptItem] {
        [
            ScriptItem(
                title: "红参黄芪阿胶饮-示例钩子",
                category: "红参黄芪阿胶饮",
                content: """
                我劝大家，哈药的红参黄芪阿胶饮还是先看清配料再喝！

                首段（空行上方）会自动高亮成暖黄色，方便你一眼锁定前 3 秒黄金钩子。

                点击屏幕左下角「脚本」可以一键粘贴微信或飞书里的编导稿子，按产品分类管理。

                手指可以直接在提词文字区上下拖动定位，录制中也能用下方「- / +」以 0.1 档精准微调语速。
                """
            ),
            ScriptItem(
                title: "哈药钙铁锌-示例模板",
                category: "哈药钙铁锌",
                content: """
                家里有挑食不爱吃饭的小朋友，这条千万别划走！

                很多宝妈不知道，孩子胃口差、夜里爱出汗，其实是缺了关键的钙铁锌。

                哈药蓝瓶钙铁锌口服液，酸酸甜甜孩子主动要着喝，老牌子配料干净，宝妈闭眼入也放心。
                """
            )
        ]
    }
}
