import Foundation
import Network
import Darwin
import os

/// Pure-Foundation / Network.framework zero-dependency local Wi-Fi HTTP server for
/// instant desktop-to-iPhone batch script upload (JSON / TXT) and full-library JSON backup.
/// Only runs while the user keeps the LAN Transfer Sheet open (zero background battery drain).
final class LocalTransferServer: ObservableObject {
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var serverURLString: String? = nil
    @Published private(set) var lastEventMessage: String = ""
    @Published private(set) var errorMessage: String? = nil

    private let logger = Logger(subsystem: "com.pureprompter.camera", category: "LocalTransferServer")
    private let queue = DispatchQueue(label: "com.pureprompter.localtransfer.server", qos: .userInitiated)
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var requestedPort: UInt16 = 8765
    private var hasRetriedFallbackPort: Bool = false

    private static let maxBodyBytes = 10 * 1024 * 1024 // 10 MB safety cap

    deinit {
        stopSync()
    }

    func start(port: UInt16 = 8765) {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopInternalOnQueue()
            self.requestedPort = port
            self.hasRetriedFallbackPort = false
            self.startListenerOnQueue(port: port)
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopInternalOnQueue()
        }
    }

    // MARK: - Listener Lifecycle (strictly on queue)

    private func startListenerOnQueue(port: UInt16?) {
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let nwListener: NWListener
            if let port, let nwPort = NWEndpoint.Port(rawValue: port) {
                nwListener = try NWListener(using: params, on: nwPort)
            } else {
                nwListener = try NWListener(using: params)
            }

            nwListener.stateUpdateHandler = { [weak self, weak nwListener] newState in
                guard let self, let nwListener, self.listener === nwListener else { return }
                switch newState {
                case .ready:
                    let actualPort = nwListener.port?.rawValue ?? self.requestedPort
                    let ip = Self.localWiFiIPv4Address()
                    DispatchQueue.main.async {
                        self.isRunning = true
                        if let ip {
                            self.serverURLString = "http://\(ip):\(actualPort)"
                            self.errorMessage = nil
                            if self.lastEventMessage.isEmpty {
                                self.lastEventMessage = "服务已就绪，请在同 Wi-Fi 的电脑浏览器打开上方网址"
                            }
                        } else {
                            self.serverURLString = nil
                            self.errorMessage = "未检测到 Wi-Fi 或热点局域网 IP，请先连接同一 Wi-Fi 后重试"
                        }
                    }
                case .failed(let err):
                    self.logger.error("NWListener failed: \(err.localizedDescription)")
                    if !self.hasRetriedFallbackPort {
                        self.hasRetriedFallbackPort = true
                        self.stopInternalOnQueue(clearError: false)
                        self.startListenerOnQueue(port: nil)
                        return
                    }
                    self.stopInternalOnQueue(clearError: false)
                    DispatchQueue.main.async {
                        self.isRunning = false
                        self.serverURLString = nil
                        self.errorMessage = "局域网服务启动失败：\(err.localizedDescription)"
                    }
                case .cancelled:
                    DispatchQueue.main.async {
                        self.isRunning = false
                        self.serverURLString = nil
                    }
                default:
                    break
                }
            }

            nwListener.newConnectionHandler = { [weak self] connection in
                self?.acceptConnectionOnQueue(connection)
            }

            self.listener = nwListener
            nwListener.start(queue: queue)
        } catch {
            logger.error("Failed creating NWListener: \(error.localizedDescription)")
            DispatchQueue.main.async {
                self.isRunning = false
                self.serverURLString = nil
                self.errorMessage = "无法创建局域网监听：\(error.localizedDescription)"
            }
        }
    }

    private func stopInternalOnQueue(clearError: Bool = true) {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil

        for (_, conn) in activeConnections {
            conn.cancel()
        }
        activeConnections.removeAll()

        DispatchQueue.main.async {
            self.isRunning = false
            self.serverURLString = nil
            if clearError {
                self.errorMessage = nil
            }
        }
    }

    private func stopSync() {
        listener?.cancel()
        listener = nil
        for (_, conn) in activeConnections {
            conn.cancel()
        }
        activeConnections.removeAll()
    }

    // MARK: - HTTP Connection & Full Content-Length Framing

    private final class HTTPReceiveState {
        var buffer = Data()
        var headerEndOffset: Int?
        var expectedContentLength: Int = 0
        var method: String = ""
        var rawTarget: String = "/"
        var headers: [String: String] = [:]
        var sentContinue100: Bool = false
        var completed: Bool = false
    }

    private func acceptConnectionOnQueue(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        activeConnections[key] = connection
        let state = HTTPReceiveState()

        connection.stateUpdateHandler = { [weak self] connState in
            guard let self else { return }
            switch connState {
            case .failed, .cancelled:
                self.activeConnections.removeValue(forKey: key)
            default:
                break
            }
        }

        connection.start(queue: queue)
        receiveNextChunkOnQueue(connection: connection, key: key, state: state)
    }

    private func receiveNextChunkOnQueue(connection: NWConnection, key: ObjectIdentifier, state: HTTPReceiveState) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            guard !state.completed else { return }

            if let data, !data.isEmpty {
                state.buffer.append(data)
            }

            if state.buffer.count > Self.maxBodyBytes + 65_536 {
                state.completed = true
                self.sendJSONResponse(
                    connection: connection,
                    key: key,
                    statusCode: 413,
                    statusText: "Payload Too Large",
                    object: ["ok": false, "error": "上传文件过大（上限 10MB）"]
                )
                return
            }

            // Parse HTTP headers once `\r\n\r\n` arrives
            if state.headerEndOffset == nil,
               let headerRange = state.buffer.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) {
                let headerData = state.buffer.subdata(in: 0..<headerRange.lowerBound)
                if !self.parseHTTPHeader(headerData, into: state) {
                    state.completed = true
                    self.sendJSONResponse(
                        connection: connection,
                        key: key,
                        statusCode: 400,
                        statusText: "Bad Request",
                        object: ["ok": false, "error": "无效的 HTTP 请求"]
                    )
                    return
                }
                state.headerEndOffset = headerRange.upperBound

                if let expect = state.headers["expect"]?.lowercased(),
                   expect.contains("100-continue"),
                   !state.sentContinue100 {
                    state.sentContinue100 = true
                    let cont = Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)
                    connection.send(content: cont, completion: .idempotent)
                }
            }

            if let headerEnd = state.headerEndOffset {
                let receivedBodyBytes = state.buffer.count - headerEnd
                if receivedBodyBytes >= state.expectedContentLength {
                    state.completed = true
                    let bodyEnd = headerEnd + state.expectedContentLength
                    let body = state.expectedContentLength > 0
                        ? state.buffer.subdata(in: headerEnd..<bodyEnd)
                        : Data()
                    self.routeRequestOnQueue(
                        method: state.method,
                        rawTarget: state.rawTarget,
                        headers: state.headers,
                        body: body,
                        connection: connection,
                        key: key
                    )
                    return
                }
            }

            if error != nil || isComplete {
                state.completed = true
                if let headerEnd = state.headerEndOffset, state.expectedContentLength == 0 {
                    let fallbackBody = state.buffer.count > headerEnd
                        ? state.buffer.subdata(in: headerEnd..<state.buffer.count)
                        : Data()
                    self.routeRequestOnQueue(
                        method: state.method,
                        rawTarget: state.rawTarget,
                        headers: state.headers,
                        body: fallbackBody,
                        connection: connection,
                        key: key
                    )
                } else {
                    self.closeConnectionOnQueue(connection, key: key)
                }
                return
            }

            self.receiveNextChunkOnQueue(connection: connection, key: key, state: state)
        }
    }

    private func parseHTTPHeader(_ headerData: Data, into state: HTTPReceiveState) -> Bool {
        guard let headerString = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
            return false
        }
        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return false }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return false }

        state.method = String(parts[0]).uppercased()
        state.rawTarget = String(parts[1])

        var parsedHeaders: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colonIdx = line.firstIndex(of: ":") else { continue }
            let name = line[..<colonIdx].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
            parsedHeaders[name] = val
        }
        state.headers = parsedHeaders
        state.expectedContentLength = Int(parsedHeaders["content-length"] ?? "") ?? 0
        return true
    }

    // MARK: - HTTP Routing

    private func routeRequestOnQueue(
        method: String,
        rawTarget: String,
        headers: [String: String],
        body: Data,
        connection: NWConnection,
        key: ObjectIdentifier
    ) {
        let components = URLComponents(string: "http://localhost\(rawTarget)")
        let path = components?.path ?? "/"
        let queryItems = components?.queryItems ?? []

        if method == "OPTIONS" {
            sendRawResponse(
                connection: connection,
                key: key,
                statusCode: 204,
                statusText: "No Content",
                contentType: "text/plain; charset=utf-8",
                extraHeaders: ["Access-Control-Allow-Origin": "*", "Access-Control-Allow-Methods": "GET, POST, OPTIONS", "Access-Control-Allow-Headers": "Content-Type, X-Filename, X-Replace-Session"],
                body: Data()
            )
            return
        }

        if method == "GET" && (path == "/" || path == "/index.html") {
            let htmlData = Data(Self.webPageHTML.utf8)
            sendRawResponse(
                connection: connection,
                key: key,
                statusCode: 200,
                statusText: "OK",
                contentType: "text/html; charset=utf-8",
                extraHeaders: ["Cache-Control": "no-store"],
                body: htmlData
            )
            return
        }

        if method == "POST" && path == "/api/import" {
            let rawFilename = headers["x-filename"] ?? queryItems.first(where: { $0.name == "filename" })?.value
            let decodedFilename = rawFilename?.removingPercentEncoding ?? rawFilename
            let replaceHeader = (headers["x-replace-session"] ?? queryItems.first(where: { $0.name == "replace" })?.value ?? "").lowercased()
            let replaceSession = (replaceHeader == "1" || replaceHeader == "true" || replaceHeader == "yes")

            ScriptImportBus.shared.handleIncomingData(
                body,
                filename: decodedFilename,
                replaceSession: replaceSession
            ) { [weak self] result in
                guard let self else { return }
                self.queue.async {
                    switch result {
                    case .success(let importResult):
                        DispatchQueue.main.async {
                            self.lastEventMessage = "✓ \(importResult.summary)"
                        }
                        self.sendJSONResponse(
                            connection: connection,
                            key: key,
                            statusCode: 200,
                            statusText: "OK",
                            object: [
                                "ok": true,
                                "importedCount": importResult.importedCount,
                                "summary": importResult.summary
                            ]
                        )
                    case .failure(let error):
                        DispatchQueue.main.async {
                            self.lastEventMessage = "导入失败：\(error.localizedDescription)"
                        }
                        self.sendJSONResponse(
                            connection: connection,
                            key: key,
                            statusCode: 400,
                            statusText: "Bad Request",
                            object: [
                                "ok": false,
                                "error": error.localizedDescription
                            ]
                        )
                    }
                }
            }
            return
        }

        if method == "GET" && path == "/api/backup" {
            ScriptImportBus.shared.exportBackupJSON { [weak self] result in
                guard let self else { return }
                self.queue.async {
                    switch result {
                    case .success(let jsonData):
                        DispatchQueue.main.async {
                            let kb = String(format: "%.1f KB", Double(jsonData.count) / 1024.0)
                            self.lastEventMessage = "✓ 已向电脑导出全库备份（\(kb)）"
                        }
                        self.sendRawResponse(
                            connection: connection,
                            key: key,
                            statusCode: 200,
                            statusText: "OK",
                            contentType: "application/json; charset=utf-8",
                            extraHeaders: [
                                "Content-Disposition": "attachment; filename=\"PurePrompter_Backup.json\"",
                                "Cache-Control": "no-store"
                            ],
                            body: jsonData
                        )
                    case .failure(let error):
                        self.sendJSONResponse(
                            connection: connection,
                            key: key,
                            statusCode: 500,
                            statusText: "Internal Server Error",
                            object: ["ok": false, "error": error.localizedDescription]
                        )
                    }
                }
            }
            return
        }

        sendJSONResponse(
            connection: connection,
            key: key,
            statusCode: 404,
            statusText: "Not Found",
            object: ["ok": false, "error": "Not Found"]
        )
    }

    private func sendJSONResponse(
        connection: NWConnection,
        key: ObjectIdentifier,
        statusCode: Int,
        statusText: String,
        object: [String: Any]
    ) {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [])) ?? Data("{\"ok\":false}".utf8)
        sendRawResponse(
            connection: connection,
            key: key,
            statusCode: statusCode,
            statusText: statusText,
            contentType: "application/json; charset=utf-8",
            extraHeaders: ["Cache-Control": "no-store", "Access-Control-Allow-Origin": "*"],
            body: body
        )
    }

    private func sendRawResponse(
        connection: NWConnection,
        key: ObjectIdentifier,
        statusCode: Int,
        statusText: String,
        contentType: String,
        extraHeaders: [String: String],
        body: Data
    ) {
        var headerText = "HTTP/1.1 \(statusCode) \(statusText)\r\n"
        headerText += "Content-Type: \(contentType)\r\n"
        headerText += "Content-Length: \(body.count)\r\n"
        headerText += "Connection: close\r\n"
        for (k, v) in extraHeaders {
            headerText += "\(k): \(v)\r\n"
        }
        headerText += "\r\n"

        var payload = Data(headerText.utf8)
        payload.append(body)

        connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
            self?.closeConnectionOnQueue(connection, key: key)
        })
    }

    private func closeConnectionOnQueue(_ connection: NWConnection, key: ObjectIdentifier) {
        activeConnections.removeValue(forKey: key)
        connection.cancel()
    }

    // MARK: - Local Wi-Fi / Hotspot IPv4 Detection

    private static func localWiFiIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var preferredEn0: String?
        var fallbackBridgeOrEn: String?

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && !isLoopback, let sa = interface.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let res = getnameinfo(
                    sa,
                    socklen_t(sa.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if res == 0 {
                    let ip = String(cString: hostname)
                    if !ip.hasPrefix("169.254.") { // Skip link-local self-assigned addresses
                        if name == "en0" {
                            preferredEn0 = ip
                        } else if name.hasPrefix("en") || name.hasPrefix("bridge") {
                            if fallbackBridgeOrEn == nil {
                                fallbackBridgeOrEn = ip
                            }
                        }
                    }
                }
            }
            ptr = interface.ifa_next
        }

        return preferredEn0 ?? fallbackBridgeOrEn
    }

    // MARK: - Embedded Single-Page Web UI

    private static let webPageHTML: String = """
    <!DOCTYPE html>
    <html lang="zh-CN">
    <head>
      <meta charset="UTF-8" />
      <meta name="viewport" content="width=device-width, initial-scale=1.0" />
      <title>原感提词 · 局域网传稿与备份</title>
      <style>
        :root { color-scheme: dark; }
        * { box-sizing: border-box; }
        body {
          margin: 0; padding: 28px 16px 48px;
          font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Microsoft YaHei", sans-serif;
          background: #0d0e12; color: #f4f4f6;
          display: flex; justify-content: center;
        }
        .wrap { width: 100%; max-width: 680px; }
        h1 { margin: 0 0 6px; font-size: 24px; letter-spacing: 0.3px; }
        .sub { margin: 0 0 22px; color: #9ea3b0; font-size: 14px; }
        .card {
          background: #171922; border: 1px solid #292d3b;
          border-radius: 18px; padding: 20px; margin-bottom: 16px;
        }
        .dropzone {
          border: 2px dashed #4a5168; border-radius: 14px;
          padding: 34px 16px; text-align: center; cursor: pointer;
          transition: border-color .18s, background .18s;
          background: #12141c;
        }
        .dropzone.over { border-color: #ffd60a; background: rgba(255,214,10,.09); }
        .dropzone strong { display: block; font-size: 16px; margin-bottom: 6px; color: #ffd60a; }
        .dropzone span { font-size: 13px; color: #9ea3b0; }
        .row { display: flex; align-items: center; justify-content: space-between; gap: 12px; margin-top: 14px; flex-wrap: wrap; }
        label.chk { display: inline-flex; align-items: center; gap: 8px; font-size: 14px; color: #d6d9e2; cursor: pointer; }
        label.chk input { width: 16px; height: 16px; accent-color: #ffd60a; }
        textarea {
          width: 100%; min-height: 150px; margin-top: 10px;
          background: #11131a; color: #f4f4f6; border: 1px solid #2e3344;
          border-radius: 12px; padding: 12px; font-size: 14px; line-height: 1.5;
          font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
          resize: vertical;
        }
        .btn {
          display: inline-flex; align-items: center; justify-content: center; gap: 6px;
          border: none; border-radius: 12px; padding: 11px 18px;
          font-size: 14px; font-weight: 700; cursor: pointer; text-decoration: none;
        }
        .btn-primary { background: #ffd60a; color: #111; }
        .btn-primary:hover { filter: brightness(1.06); }
        .btn-secondary { background: #262b3a; color: #f4f4f6; border: 1px solid #394055; }
        .btn-secondary:hover { background: #30374a; }
        .status {
          display: none; padding: 12px 14px; border-radius: 12px;
          font-size: 14px; font-weight: 600; margin-bottom: 16px;
        }
        .status.ok { display: block; background: rgba(48,209,88,.16); border: 1px solid rgba(48,209,88,.5); color: #7dff9c; }
        .status.err { display: block; background: rgba(255,69,58,.16); border: 1px solid rgba(255,69,58,.5); color: #ff8e86; }
        .section-title { font-size: 15px; font-weight: 700; margin: 0 0 8px; }
        .hint { font-size: 12px; color: #8c92a4; margin: 0; }
      </style>
    </head>
    <body>
      <div class="wrap">
        <h1>原感提词 · 局域网秒传</h1>
        <p class="sub">支持直接拖入 shoot-prep 筹备 JSON（{MMDD}提词导入.json）、原感备份 JSON 或 TXT 文本</p>

        <div id="status" class="status"></div>

        <div class="card">
          <div id="dropzone" class="dropzone">
            <strong>点击选择或将 JSON / TXT 文件拖到这里</strong>
            <span>导入后将严格按文件拍摄顺序自动同步到手机提词队列</span>
            <input id="fileInput" type="file" accept=".json,.txt,application/json,text/plain" style="display:none" />
          </div>
          <div class="row">
            <label class="chk">
              <input id="replaceChk" type="checkbox" />
              替换同日场次（勾选后会更新同一日期的旧脚本）
            </label>
          </div>
        </div>

        <div class="card">
          <div class="section-title">或直接粘贴 JSON / 多条口播文本</div>
          <p class="hint">支持完整 JSON，也支持含【脚本1】/#01/=== 分隔符的多条合集自动拆条</p>
          <textarea id="pasteBox" placeholder="在此粘贴提词 JSON 或口播文案..."></textarea>
          <div class="row">
            <span class="hint" id="charInfo">0 字</span>
            <button id="pasteSubmit" class="btn btn-primary" type="button">发送到手机提词器</button>
          </div>
        </div>

        <div class="card">
          <div class="row" style="margin-top:0">
            <div>
              <div class="section-title" style="margin-bottom:4px">剧本库整库备份</div>
              <p class="hint">导出为标准 JSON 文件，SideStore 重装或换机时拖回上方即可无损恢复</p>
            </div>
            <a class="btn btn-secondary" href="/api/backup" download="PurePrompter_Backup.json">下载全部剧本 JSON 备份</a>
          </div>
        </div>
      </div>

      <script>
        const dropzone = document.getElementById('dropzone');
        const fileInput = document.getElementById('fileInput');
        const replaceChk = document.getElementById('replaceChk');
        const pasteBox = document.getElementById('pasteBox');
        const pasteSubmit = document.getElementById('pasteSubmit');
        const charInfo = document.getElementById('charInfo');
        const statusEl = document.getElementById('status');

        function showStatus(ok, text) {
          statusEl.className = 'status ' + (ok ? 'ok' : 'err');
          statusEl.textContent = text;
        }

        async function uploadPayload(body, filename) {
          showStatus(true, '正在发送到手机...');
          try {
            const headers = {
              'Content-Type': 'application/octet-stream',
              'X-Replace-Session': replaceChk.checked ? '1' : '0'
            };
            if (filename) headers['X-Filename'] = encodeURIComponent(filename);
            const res = await fetch('/api/import', { method: 'POST', headers, body });
            const json = await res.json();
            if (res.ok && json.ok) {
              showStatus(true, '导入成功：' + (json.summary || ('共 ' + json.importedCount + ' 条')));
            } else {
              showStatus(false, '导入失败：' + (json.error || res.statusText));
            }
          } catch (e) {
            showStatus(false, '发送失败，请确认手机端仍停留在「局域网传稿」弹窗：' + e.message);
          }
        }

        dropzone.addEventListener('click', () => fileInput.click());
        dropzone.addEventListener('dragover', (e) => { e.preventDefault(); dropzone.classList.add('over'); });
        dropzone.addEventListener('dragleave', () => dropzone.classList.remove('over'));
        dropzone.addEventListener('drop', (e) => {
          e.preventDefault();
          dropzone.classList.remove('over');
          const file = e.dataTransfer.files && e.dataTransfer.files[0];
          if (file) uploadPayload(file, file.name);
        });
        fileInput.addEventListener('change', () => {
          const file = fileInput.files && fileInput.files[0];
          if (file) uploadPayload(file, file.name);
          fileInput.value = '';
        });

        pasteBox.addEventListener('input', () => {
          charInfo.textContent = pasteBox.value.length + ' 字';
        });
        pasteSubmit.addEventListener('click', () => {
          const text = pasteBox.value.trim();
          if (!text) { showStatus(false, '请先粘贴 JSON 或文案内容'); return; }
          uploadPayload(new Blob([text], { type: 'text/plain;charset=utf-8' }), 'pasted_scripts.txt');
        });
      </script>
    </body>
    </html>
    """
}
