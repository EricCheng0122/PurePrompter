import Foundation

struct ShootHubDaySummary: Codable, Identifiable, Equatable, Sendable {
    let date: String
    let fullDate: String?
    let actors: String?
    let scriptCount: Int
    let totalChars: Int?
    let updatedAt: String?

    var id: String { date }
}

struct ShootHubDaysResponse: Codable, Equatable, Sendable {
    let days: [ShootHubDaySummary]
}

enum ShootHubSyncError: LocalizedError, Equatable {
    case notConfigured
    case invalidURL
    case httpError(statusCode: Int, message: String)
    case emptyDays

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "尚未配置 ShootHub 云端地址，请先粘贴现场看板链接或提词接口地址。"
        case .invalidURL:
            return "云端地址格式不正确，请粘贴完整的 https://.../s/... 链接。"
        case .httpError(let statusCode, let message):
            if statusCode == 404 {
                return "云端未找到对应数据（404），请确认链接路径是否正确或当天是否已上传。"
            }
            if statusCode == 503 {
                return "云端服务暂不可用（503）：\(message)"
            }
            return "云端请求失败（HTTP \(statusCode)）：\(message)"
        case .emptyDays:
            return "云端目前还没有已上传的拍摄日，请先在电脑端运行 shoot_prep.py --upload。"
        }
    }
}

/// Stateless cloud sync client for ShootHub (`GET {base}/api/days` & `GET {base}/api/days/{date}/prompter.json`).
enum ShootHubSyncService {
    static let baseURLDefaultsKey = "pp_shoothub_base_url_v1"

    static func savedBaseURL(userDefaults: UserDefaults = .standard) -> String {
        userDefaults.string(forKey: baseURLDefaultsKey) ?? ""
    }

    static func saveBaseURL(_ raw: String, userDefaults: UserDefaults = .standard) throws -> String {
        let normalized = try normalizeBaseURL(raw)
        userDefaults.set(normalized, forKey: baseURLDefaultsKey)
        return normalized
    }

    static func clearBaseURL(userDefaults: UserDefaults = .standard) {
        userDefaults.removeObject(forKey: baseURLDefaultsKey)
    }

    /// Accepts any ShootHub URL pasted by the user:
    /// - Board URL: `https://host/s/<token>` or `https://host/s/<token>/`
    /// - Days API: `https://host/s/<token>/api/days`
    /// - Prompter API: `https://host/s/<token>/api/days/latest/prompter.json` or `.../api/days/1231/prompter.json`
    /// Returns canonical base prefix `https://host/s/<token>`.
    static func normalizeBaseURL(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = components.host,
              !host.isEmpty else {
            throw ShootHubSyncError.invalidURL
        }

        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        if let apiRange = path.range(of: "/api/") {
            path = String(path[..<apiRange.lowerBound])
        } else if path.hasSuffix("/api") {
            path = String(path.dropLast(4))
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }

        guard !path.isEmpty else {
            throw ShootHubSyncError.invalidURL
        }

        var clean = URLComponents()
        clean.scheme = scheme
        clean.host = host
        clean.port = components.port
        clean.path = path

        guard let result = clean.string, !result.isEmpty else {
            throw ShootHubSyncError.invalidURL
        }
        return result
    }

    static func daysEndpointURL(baseURL: String) throws -> URL {
        let normalized = try normalizeBaseURL(baseURL)
        guard let url = URL(string: "\(normalized)/api/days") else {
            throw ShootHubSyncError.invalidURL
        }
        return url
    }

    static func prompterEndpointURL(baseURL: String, date: String = "latest") throws -> URL {
        let normalized = try normalizeBaseURL(baseURL)
        let target = date.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeDate = target.isEmpty ? "latest" : target
        guard let encodedDate = safeDate.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(normalized)/api/days/\(encodedDate)/prompter.json") else {
            throw ShootHubSyncError.invalidURL
        }
        return url
    }

    static func fetchDays(
        baseURL: String,
        session: URLSession = .shared
    ) async throws -> [ShootHubDaySummary] {
        let url = try daysEndpointURL(baseURL: baseURL)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response, data: data)

        let decoded = try JSONDecoder().decode(ShootHubDaysResponse.self, from: data)
        return decoded.days
    }

    static func fetchPrompterBatch(
        baseURL: String,
        date: String = "latest",
        session: URLSession = .shared
    ) async throws -> DecodedScriptBatch {
        let url = try prompterEndpointURL(baseURL: baseURL, date: date)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response, data: data)

        let filename = date == "latest" ? "latest提词导入.json" : "\(date)提词导入.json"
        return try ScriptImportCodec.decodeImportData(data, filename: filename)
    }

    private static func validateHTTPResponse(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let brief = body.count > 120 ? String(body.prefix(120)) : body
            throw ShootHubSyncError.httpError(
                statusCode: http.statusCode,
                message: brief.isEmpty ? HTTPURLResponse.localizedString(forStatusCode: http.statusCode) : brief
            )
        }
    }
}
