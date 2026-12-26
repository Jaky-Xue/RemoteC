import Foundation

/// Shared URLSession delegate accepting RemoteC's self-signed LAN TLS certificates.
final class RemoteCSessionDelegate: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

struct CameraDeviceItem: Decodable, Identifiable, Hashable {
    let name: String
    var id: String { name }
}

struct MonitorItem: Decodable, Identifiable, Hashable {
    let index: Int
    let name: String
    let width: Int
    let height: Int
    var id: Int { index }
}

struct SystemMetricsResponse: Decodable {
    let volume: Int?
    let muted: Bool?
    let cpu_percent: Double?
    let memory_percent: Double?
    let battery_percent: Int?
    let battery_plugged: Bool?
}

struct PowerPrivilegeInfo: Decodable {
    let is_system: Bool?
    let is_admin: Bool?
    let is_locked: Bool?
    let can_control_lockscreen: Bool?
    let desktop_name: String?
    let keep_awake: Bool?
}

struct PowerInfoResponse: Decodable {
    let privilege: PowerPrivilegeInfo?
}

struct FileRootEntry: Decodable, Identifiable {
    let name: String
    let path: String
    var id: String { path }
}

struct FileRootsResponse: Decodable {
    let quick: [FileRootEntry]
    let drives: [FileRootEntry]
}

struct RemoteFileEntry: Decodable, Identifiable {
    let name: String
    let path: String
    let is_dir: Bool
    let size: Int64
    let mtime: Int64
    var id: String { path }
}

struct FileListResponse: Decodable {
    let path: String
    let parent: String?
    let items: [RemoteFileEntry]
}

private struct APIMessageResp: Decodable {
    let ok: Bool?
    let message: String?
    let detail: String?
    let text: String?
}

/// Authenticated REST & WebSocket client for Camera, System Controls, Audio, Clipboard, and Files.
final class RemoteAPIClient {
    let conn: ActiveConnection
    let session: URLSession
    private let delegate = RemoteCSessionDelegate()

    init(connection: ActiveConnection) {
        self.conn = connection
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 60
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    var httpBase: String {
        let scheme = conn.useHTTPS ? "https" : "http"
        return "\(scheme)://\(conn.host):\(conn.httpPort)"
    }

    var wsBase: String {
        let scheme = conn.useHTTPS ? "wss" : "ws"
        return "\(scheme)://\(conn.host):\(conn.httpPort)"
    }

    func makeWebSocket(path: String, queryItems: [URLQueryItem] = []) -> URLSessionWebSocketTask? {
        var comps = URLComponents(string: "\(wsBase)\(path)")
        var items = [URLQueryItem(name: "token", value: conn.token)]
        items.append(contentsOf: queryItems)
        comps?.queryItems = items
        guard let url = comps?.url else { return nil }
        return session.webSocketTask(with: url)
    }

    private func request(
        _ path: String,
        method: String = "GET",
        query: [URLQueryItem] = [],
        jsonBody: [String: Any]? = nil
    ) async throws -> Data {
        var comps = URLComponents(string: "\(httpBase)\(path)")
        if !query.isEmpty { comps?.queryItems = query }
        guard let url = comps?.url else {
            throw NSError(domain: "RemoteC", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效请求地址"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(conn.token)", forHTTPHeaderField: "Authorization")
        if let jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let msg = (try? JSONDecoder().decode(APIMessageResp.self, from: data).detail) ?? "操作失败 (HTTP \(http.statusCode))"
            throw NSError(domain: "RemoteC", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return data
    }

    // MARK: - Camera

    func listCameras() async throws -> [CameraDeviceItem] {
        struct Wrap: Decodable { let devices: [CameraDeviceItem] }
        let data = try await request("/api/camera/list")
        return try JSONDecoder().decode(Wrap.self, from: data).devices
    }

    func openWindowsCameraApp() async throws -> String {
        let data = try await request("/api/camera/open-app", method: "POST")
        return (try? JSONDecoder().decode(APIMessageResp.self, from: data).message) ?? "已在电脑打开相机"
    }

    // MARK: - Monitors & System Controls

    func listMonitors() async throws -> [MonitorItem] {
        struct Wrap: Decodable { let monitors: [MonitorItem] }
        let data = try await request("/api/info")
        return try JSONDecoder().decode(Wrap.self, from: data).monitors
    }

    func fetchSystemStatus() async throws -> SystemMetricsResponse {
        let data = try await request("/api/system/status")
        return try JSONDecoder().decode(SystemMetricsResponse.self, from: data)
    }

    func fetchPowerInfo() async throws -> PowerInfoResponse {
        let data = try await request("/api/system/power-info")
        return try JSONDecoder().decode(PowerInfoResponse.self, from: data)
    }

    func setVolume(level: Int? = nil, muted: Bool? = nil) async throws {
        var body: [String: Any] = [:]
        if let level { body["level"] = level }
        if let muted { body["muted"] = muted }
        _ = try await request("/api/system/volume", method: "POST", jsonBody: body)
    }

    func sendMedia(_ action: String) async throws {
        _ = try await request("/api/system/media", method: "POST", jsonBody: ["action": action])
    }

    func sendPower(_ action: String) async throws -> String {
        let data = try await request("/api/system/power", method: "POST", jsonBody: ["action": action])
        return (try? JSONDecoder().decode(APIMessageResp.self, from: data).message) ?? "指令已发送"
    }

    func setKeepAwake(_ enabled: Bool) async throws -> String {
        let data = try await request("/api/system/keep-awake", method: "POST", jsonBody: ["enabled": enabled])
        return (try? JSONDecoder().decode(APIMessageResp.self, from: data).message) ?? "已更新防休眠设置"
    }

    func wakeScreen() async throws -> String {
        let data = try await request("/api/system/wake-screen", method: "POST")
        return (try? JSONDecoder().decode(APIMessageResp.self, from: data).message) ?? "已发送唤醒信号"
    }

    func unlockPC(windowsPin: String) async throws -> String {
        let data = try await request("/api/system/unlock", method: "POST", jsonBody: ["windows_pin": windowsPin])
        return (try? JSONDecoder().decode(APIMessageResp.self, from: data).message) ?? "已发送解锁指令"
    }

    // MARK: - Clipboard

    func pullClipboard() async throws -> String {
        let data = try await request("/api/clipboard")
        return (try? JSONDecoder().decode(APIMessageResp.self, from: data).text) ?? ""
    }

    func pushClipboard(_ text: String, autoPaste: Bool = false) async throws {
        _ = try await request("/api/clipboard", method: "POST", jsonBody: ["text": text, "auto_paste": autoPaste])
    }

    // MARK: - File Manager

    func listFileRoots() async throws -> FileRootsResponse {
        let data = try await request("/api/files/roots")
        return try JSONDecoder().decode(FileRootsResponse.self, from: data)
    }

    func listDirectory(path: String) async throws -> FileListResponse {
        let data = try await request("/api/files/list", query: [URLQueryItem(name: "path", value: path)])
        return try JSONDecoder().decode(FileListResponse.self, from: data)
    }

    func downloadFile(remotePath: String, filename: String) async throws -> URL {
        var comps = URLComponents(string: "\(httpBase)/api/files/download")
        comps?.queryItems = [URLQueryItem(name: "path", value: remotePath)]
        guard let url = comps?.url else {
            throw NSError(domain: "RemoteC", code: -1, userInfo: [NSLocalizedDescriptionKey: "下载地址无效"])
        }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(conn.token)", forHTTPHeaderField: "Authorization")
        let (tempURL, resp) = try await session.download(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NSError(domain: "RemoteC", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "下载失败 (HTTP \(http.statusCode))"])
        }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tempURL, to: dest)
        return dest
    }

    func uploadFile(localURL: URL, remoteDir: String) async throws {
        let accessed = localURL.startAccessingSecurityScopedResource()
        defer { if accessed { localURL.stopAccessingSecurityScopedResource() } }
        let fileData = try Data(contentsOf: localURL)
        let filename = localURL.lastPathComponent

        guard let url = URL(string: "\(httpBase)/api/files/upload") else { return }
        let boundary = "Boundary-\(UUID().uuidString)"
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(conn.token)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"directory\"\r\n\r\n".data(using: .utf8)!)
        body.append("\(remoteDir)\r\n".data(using: .utf8)!)
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"files\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
        body.append(fileData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let msg = (try? JSONDecoder().decode(APIMessageResp.self, from: data).detail) ?? "上传失败 (HTTP \(http.statusCode))"
            throw NSError(domain: "RemoteC", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }
}
