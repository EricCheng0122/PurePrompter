import Foundation
import CoreFoundation
import os

struct DecodedScriptBatch: Equatable, Sendable {
    let items: [ScriptItem]
    let sessionDates: Set<String>
    let primarySessionDate: String?
}

/// Pure-Foundation import/export codec for shoot-prep JSON, PurePrompter backup JSON, and multi-script TXT.
/// Stateless and dependency-free for deterministic unit testing.
enum ScriptImportCodec {
    static let maxImportFileSizeBytes: Int = 10 * 1024 * 1024 // 10 MB
    static let maxClipboardBytes: Int = 2 * 1024 * 1024 // 2 MB

    // Precompiled static regular expressions (never recompiled inside loops)
    private static let shootPrepHeaderRegex = try! NSRegularExpression(pattern: #"^【脚本\s*(\d+)】\s*(.+)$"#)
    private static let shootPrepCharCountRegex = try! NSRegularExpression(pattern: #"\s+\d+\s*字\s*$"#)
    private static let shootPrepProductRegex = try! NSRegularExpression(pattern: #"^(.*?)\s*\[([^\[\]]+)\]\s*$"#)
    private static let genericHeadingRegex = try! NSRegularExpression(pattern: #"^(?:#(\d+)|【(\d+)】)\s*(.*)$"#)
    /// Matches valid MMDD (with optional YYYY prefix and separators) bounded by non-digits so `1000ml` / `3600秒` never match.
    private static let filenameDateRegex = try! NSRegularExpression(
        pattern: #"(?<!\d)(?:20\d{2}[-_.]?)?(0[1-9]|1[0-2])[-_.]?(0[1-9]|[12]\d|3[01])(?!\d)"#
    )

    private struct DateFormatterBox: @unchecked Sendable {
        let withFractional: ISO8601DateFormatter
        let plain: ISO8601DateFormatter

        init() {
            let f1 = ISO8601DateFormatter()
            f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.withFractional = f1
            self.plain = ISO8601DateFormatter()
        }
    }

    private static let isoDateLock = OSAllocatedUnfairLock(initialState: DateFormatterBox())

    // MARK: - Storage Encoding / Decoding

    static func encodeScriptsStorageJSON(_ scripts: [ScriptItem]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(scripts)
    }

    static func decodeScriptsStorageJSON(_ data: Data) throws -> [ScriptItem] {
        try makeFlexibleJSONDecoder().decode([ScriptItem].self, from: data)
    }

    static func encodeBackupJSON(scripts: [ScriptItem], exportedAt: Date = Date()) throws -> Data {
        let payload = PurePrompterBackupPayload(
            version: 2,
            exportedAt: exportedAt,
            scripts: scripts
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(payload)
    }

    // MARK: - Import Decoding

    /// Decodes incoming bytes from:
    /// 1) `shoot-prep-workflow` JSON (`{date, actors, scripts:[{name, product, lines:[String]}]}`),
    /// 2) PurePrompter backup JSON (`{version, exportedAt, scripts:[ScriptItem]}` or `[ScriptItem]`),
    /// 3) Plain text `{MMDD}题词.txt` (multi-script or single script).
    ///
    /// Explicit `.json` files that fail schema decoding throw `ScriptImportError.unrecognizedFormat`
    /// instead of silently importing raw JSON source as a spoken script.
    static func decodeImportData(_ data: Data, filename: String? = nil) throws -> DecodedScriptBatch {
        guard !data.isEmpty else { throw ScriptImportError.emptyInput }
        guard data.count <= maxImportFileSizeBytes else {
            throw ScriptImportError.fileTooLarge(maxMB: maxImportFileSizeBytes / (1024 * 1024))
        }

        if let jsonBatch = decodeSupportedJSON(from: data, filename: filename) {
            return jsonBatch
        }

        let isExplicitJSONFile = filename?.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .hasSuffix(".json") == true
        if isExplicitJSONFile {
            throw ScriptImportError.unrecognizedFormat
        }

        guard let decodedText = decodePlainText(from: data) else {
            throw ScriptImportError.encodingFailed
        }
        let trimmed = decodedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ScriptImportError.emptyInput
        }
        return decodeImportText(trimmed, filename: filename, allowJSONRetry: false)
    }

    /// Smart text decoder for clipboard or plain text: tries JSON first (when `allowJSONRetry` is true),
    /// then shoot-prep TXT, then generic multi-script TXT, then single script fallback.
    static func decodeImportText(
        _ rawText: String,
        filename: String? = nil,
        allowJSONRetry: Bool = true
    ) -> DecodedScriptBatch {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return DecodedScriptBatch(items: [], sessionDates: [], primarySessionDate: nil)
        }

        if allowJSONRetry,
           ((trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]"))),
           let data = trimmed.data(using: .utf8),
           let jsonBatch = decodeSupportedJSON(from: data, filename: filename) {
            return jsonBatch
        }

        // Try shoot-prep {MMDD}题词.txt multi-script format first
        if let parsedTXT = parseShootPrepTXT(trimmed, filename: filename), !parsedTXT.items.isEmpty {
            let dates = collectSessionDates(from: parsedTXT.items, fallback: parsedTXT.sessionDate)
            return DecodedScriptBatch(
                items: parsedTXT.items,
                sessionDates: dates,
                primarySessionDate: parsedTXT.sessionDate ?? dates.sorted(by: >).first
            )
        }

        // Try generic multi-script splitting (#01 / 【01】 / === / ---)
        let genericItems = parseGenericMultiScriptTXT(trimmed, filename: filename)
        if genericItems.count >= 2 {
            let sessionDate = extractDateFromFilename(filename)
            let dates = collectSessionDates(from: genericItems, fallback: sessionDate)
            return DecodedScriptBatch(
                items: genericItems,
                sessionDates: dates,
                primarySessionDate: sessionDate ?? dates.sorted(by: >).first
            )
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
            category: ScriptItem.defaultCategory,
            content: trimmed,
            sessionDate: sessionDate,
            orderIndex: 0,
            isDone: false,
            shotNumber: 1
        )
        let dates = collectSessionDates(from: [single], fallback: sessionDate)
        return DecodedScriptBatch(
            items: [single],
            sessionDates: dates,
            primarySessionDate: sessionDate
        )
    }

    private static func decodeSupportedJSON(from data: Data, filename: String?) -> DecodedScriptBatch? {
        let decoder = makeFlexibleJSONDecoder()

        // 1. shoot-prep-workflow JSON
        if let shootPrep = try? decoder.decode(ShootPrepImportPayload.self, from: data),
           !shootPrep.scripts.isEmpty {
            let sessionDate = normalizedNonEmpty(shootPrep.date) ?? extractDateFromFilename(filename)
            let actor = normalizedNonEmpty(shootPrep.actors)
            let incoming: [ScriptItem] = shootPrep.scripts.enumerated().map { idx, entry in
                let content = entry.lines.joined(separator: "\n")
                let title = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let product = normalizedNonEmpty(entry.product) ?? ScriptItem.defaultCategory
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
            let dates = collectSessionDates(from: incoming, fallback: sessionDate)
            return DecodedScriptBatch(items: incoming, sessionDates: dates, primarySessionDate: sessionDate)
        }

        // 2. PurePrompter backup envelope {version, exportedAt, scripts}
        if let backup = try? decoder.decode(PurePrompterBackupPayload.self, from: data),
           !backup.scripts.isEmpty {
            let incoming: [ScriptItem] = backup.scripts.enumerated().map { idx, item in
                var copy = item
                copy.orderIndex = idx
                return copy
            }
            let dates = collectSessionDates(from: incoming, fallback: nil)
            let primary = incoming.compactMap { normalizedNonEmpty($0.sessionDate) }.first
            return DecodedScriptBatch(items: incoming, sessionDates: dates, primarySessionDate: primary)
        }

        // 3. Raw [ScriptItem] JSON array
        if let rawItems = try? decoder.decode([ScriptItem].self, from: data),
           !rawItems.isEmpty {
            let incoming: [ScriptItem] = rawItems.enumerated().map { idx, item in
                var copy = item
                copy.orderIndex = idx
                return copy
            }
            let dates = collectSessionDates(from: incoming, fallback: nil)
            let primary = incoming.compactMap { normalizedNonEmpty($0.sessionDate) }.first
            return DecodedScriptBatch(items: incoming, sessionDates: dates, primarySessionDate: primary)
        }

        return nil
    }

    // MARK: - TXT Parsers

    static func parseShootPrepTXT(
        _ text: String,
        filename: String?
    ) -> (sessionDate: String?, items: [ScriptItem])? {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var detectedDate = extractDateFromFilename(filename)
        var detectedActor: String?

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
            if let match = shootPrepHeaderRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: nsLine.length)),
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
    static func parseShootPrepHeaderMeta(_ rawHeader: String) -> (String, String) {
        let nsRaw = rawHeader as NSString
        var working = shootPrepCharCountRegex.stringByReplacingMatches(
            in: rawHeader,
            range: NSRange(location: 0, length: nsRaw.length),
            withTemplate: ""
        ).trimmingCharacters(in: .whitespaces)

        let nsWorking = working as NSString
        if let match = shootPrepProductRegex.firstMatch(in: working, range: NSRange(location: 0, length: nsWorking.length)),
           match.numberOfRanges >= 3 {
            let titlePart = nsWorking.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            let prodPart = nsWorking.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
            if !titlePart.isEmpty && !prodPart.isEmpty {
                return (titlePart, prodPart)
            }
        }

        working = working.trimmingCharacters(in: .whitespaces)
        return (working.isEmpty ? "未命名口播稿" : working, ScriptItem.defaultCategory)
    }

    /// Splits generic multi-script text using `#01` / `【01】` headings or `===` / `---` horizontal rules.
    static func parseGenericMultiScriptTXT(_ text: String, filename: String?) -> [ScriptItem] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        let sessionDate = extractDateFromFilename(filename)

        // Strategy A: Heading markers `#01 标题` or `【01】标题`
        var chunks: [(shotNumber: Int, title: String, lines: [String])] = []
        var current: (shotNumber: Int, title: String, lines: [String])?

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let ns = trimmed as NSString
            if let match = genericHeadingRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) {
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
                    category: ScriptItem.defaultCategory,
                    content: body,
                    sessionDate: sessionDate,
                    orderIndex: idx,
                    isDone: false,
                    shotNumber: chunk.shotNumber
                )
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
                category: ScriptItem.defaultCategory,
                content: block,
                sessionDate: sessionDate,
                orderIndex: idx,
                isDone: false,
                shotNumber: idx + 1
            )
        }
    }

    // MARK: - Helpers

    static func autoTitle(from content: String) -> String {
        let firstLine = content
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
            .first ?? ""
        if firstLine.isEmpty { return "未命名口播稿" }
        return String(firstLine.prefix(16))
    }

    static func extractDateFromFilename(_ filename: String?) -> String? {
        guard let filename else { return nil }
        let ns = filename as NSString
        guard let match = filenameDateRegex.firstMatch(in: filename, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 3 else {
            return nil
        }
        let month = ns.substring(with: match.range(at: 1))
        let day = ns.substring(with: match.range(at: 2))
        return month + day
    }

    /// Reads a security-scoped file URL (enforcing `maxImportFileSizeBytes`) and decodes it off the main thread.
    static func readAndDecodeFileURL(_ url: URL) throws -> DecodedScriptBatch {
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
           let fileSize = values.fileSize,
           fileSize > maxImportFileSizeBytes {
            throw ScriptImportError.fileTooLarge(maxMB: maxImportFileSizeBytes / (1024 * 1024))
        }

        let data = try Data(contentsOf: url)
        return try decodeImportData(data, filename: url.lastPathComponent)
    }

    /// Validated clipboard text decoder enforcing `maxClipboardBytes` (2MB) before parsing.
    static func decodeClipboardText(
        _ rawText: String,
        filename: String? = nil
    ) throws -> DecodedScriptBatch {
        guard rawText.utf8.count <= maxClipboardBytes else {
            throw ScriptImportError.fileTooLarge(maxMB: maxClipboardBytes / (1024 * 1024))
        }
        return decodeImportText(rawText, filename: filename, allowJSONRetry: true)
    }

    /// Detects and decodes plain text strictly in safe order:
    /// 1) UTF-8 (strips optional UTF-8 BOM)
    /// 2) UTF-16 LE/BE ONLY when explicit BOM (`FF FE` / `FE FF`) is present
    /// 3) GB18030 with control-character / replacement-character validity check
    static func detectAndDecodePlainText(from data: Data) -> (text: String, encodingName: String)? {
        guard !data.isEmpty else { return nil }

        // 1. UTF-8
        if let utf8 = String(data: data, encoding: .utf8) {
            let cleaned = stripLeadingBOM(utf8)
            return (cleaned, "UTF-8")
        }

        // 2. Explicit UTF-16 BOM only (prevents even-length GB18030 from being misdecoded as UTF-16 mojibake!)
        if data.count >= 2 {
            let b0 = data[data.startIndex]
            let b1 = data[data.index(after: data.startIndex)]
            if b0 == 0xFF && b1 == 0xFE {
                if let text = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) {
                    return (stripLeadingBOM(text), "UTF-16LE")
                }
            } else if b0 == 0xFE && b1 == 0xFF {
                if let text = String(data: data.dropFirst(2), encoding: .utf16BigEndian) {
                    return (stripLeadingBOM(text), "UTF-16BE")
                }
            }
        }

        // 3. GB18030 fallback with sanity check
        let gbEncoding = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        if let gbText = String(data: data, encoding: String.Encoding(rawValue: gbEncoding)),
           isPlausibleDecodedText(gbText) {
            return (stripLeadingBOM(gbText), "GB18030")
        }

        return nil
    }

    static func decodePlainText(from data: Data) -> String? {
        detectAndDecodePlainText(from: data)?.text
    }

    private static func stripLeadingBOM(_ text: String) -> String {
        if text.hasPrefix("\u{FEFF}") {
            return String(text.dropFirst())
        }
        return text
    }

    private static func isPlausibleDecodedText(_ text: String) -> Bool {
        var totalScalars = 0
        var invalidControlOrReplacement = 0
        for scalar in text.unicodeScalars {
            totalScalars += 1
            let v = scalar.value
            if v == 0 || v == 0xFFFD {
                return false
            }
            // Reject non-whitespace ASCII control characters (< 0x20 except \t, \n, \r)
            if v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D {
                invalidControlOrReplacement += 1
            }
        }
        guard totalScalars > 0 else { return false }
        return Double(invalidControlOrReplacement) / Double(totalScalars) < 0.02
    }

    static func makeFlexibleJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            if let timeInterval = try? container.decode(Double.self) {
                return Date(timeIntervalSinceReferenceDate: timeInterval)
            }
            if let isoString = try? container.decode(String.self) {
                if let parsed = parseISO8601Date(isoString) {
                    return parsed
                }
            }
            return Date()
        }
        return decoder
    }

    private static func parseISO8601Date(_ isoString: String) -> Date? {
        isoDateLock.withLock { box in
            if let parsed = box.withFractional.date(from: isoString) {
                return parsed
            }
            return box.plain.date(from: isoString)
        }
    }

    private static func isDecoratorLine(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        return trimmed.allSatisfy { $0 == "=" || $0 == "-" || $0 == "!" || $0 == "—" }
    }

    private static func normalizedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func collectSessionDates(from items: [ScriptItem], fallback: String?) -> Set<String> {
        var dates = Set(items.compactMap { normalizedNonEmpty($0.sessionDate) })
        if let fb = normalizedNonEmpty(fallback) {
            dates.insert(fb)
        }
        return dates
    }
}
