import Foundation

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

    /// Parsed single-source-of-truth segments, hook range, spoken char count & duration (backed by `ScriptTextParser` cache).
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
}

/// Controls how imported scripts merge into the existing library.
enum ScriptImportReplaceMode: Equatable {
    /// Append imported scripts to the end of the library (never deletes existing scripts).
    case append
    /// Replace only scripts whose `sessionDate` matches one of the imported scripts' explicit session dates.
    /// If imported scripts have no explicit session date, safely appends instead of wiping the whole library.
    case replaceMatchingSessions
    /// Replace all scripts belonging to a specific target shoot day session (e.g. `"1229"`).
    case replaceSession(String)
    /// Explicitly replace the entire script library.
    case replaceAll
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
    case fileTooLarge(maxMB: Int)
    case storeNotReady

    var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "导入内容为空，没有找到可解析的口播脚本"
        case .unrecognizedFormat:
            return "无法识别文件格式，请导入 shoot-prep 提词 JSON、原感相机脚本 JSON 或 TXT 文本"
        case .encodingFailed:
            return "文本编码无法解码，请确认文件为 UTF-8 格式"
        case .fileTooLarge(let maxMB):
            return "导入文件体积超过上限（最大 \(maxMB)MB），请确认选择的是 JSON 或 TXT 脚本文件"
        case .storeNotReady:
            return "脚本库尚未就绪，请稍后重试"
        }
    }
}

// MARK: - Import / Backup Wire Schemas

struct ShootPrepImportPayload: Decodable {
    let date: String?
    let actors: String?
    let scripts: [ShootPrepScriptEntry]
}

struct ShootPrepScriptEntry: Decodable {
    let name: String
    let product: String?
    let lines: [String]
}

struct PurePrompterBackupPayload: Codable {
    let version: Int
    let exportedAt: Date
    let scripts: [ScriptItem]
}
