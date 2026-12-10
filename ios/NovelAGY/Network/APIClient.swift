import Foundation

extension String {
    var urlPathEncoded: String { addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? self }
    var urlQueryEncoded: String { addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? self }
}

/// 统一泛型 HTTP 客户端：复用单 URLSession 连接池，集中处理鉴权、错误解析、JSON 编解码与 Multipart 上传。
final class APIClient {
    let session: URLSession

    init(timeout: TimeInterval = 15) {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = timeout
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: cfg)
    }

    func makeRequest(
        pairing: ServerPairing?,
        path: String,
        method: String = "GET",
        body: Data? = nil,
        contentType: String = "application/json",
        timeout: TimeInterval? = nil
    ) throws -> URLRequest {
        guard let pairing else { throw apiError("尚未连接电脑端", code: 401) }
        guard let url = URL(string: "\(pairing.baseURLString)\(path)") else { throw apiError("无效请求地址") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        if let timeout { req.timeoutInterval = timeout }
        if let body {
            req.httpBody = body
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    func rawData(
        pairing: ServerPairing?,
        path: String,
        method: String = "GET",
        jsonBody: Any? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        let body = try jsonBody.map { try JSONSerialization.data(withJSONObject: $0) }
        let req = try makeRequest(pairing: pairing, path: path, method: method, body: body, timeout: timeout)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw apiError("无效服务响应") }
        if http.statusCode >= 400 {
            throw apiError(extractError(data), code: http.statusCode)
        }
        return (data, http)
    }

    func request<T: Decodable>(
        _ type: T.Type = T.self,
        pairing: ServerPairing?,
        path: String,
        method: String = "GET",
        jsonBody: Any? = nil,
        timeout: TimeInterval? = nil,
        decoder: JSONDecoder = .snakeCase,
        offMainThread: Bool = false
    ) async throws -> T {
        let (data, _) = try await rawData(pairing: pairing, path: path, method: method, jsonBody: jsonBody, timeout: timeout)
        if offMainThread {
            return try await Task.detached(priority: .userInitiated) {
                try decoder.decode(T.self, from: data)
            }.value
        }
        return try decoder.decode(T.self, from: data)
    }

    func uploadMultipart<T: Decodable>(
        _ type: T.Type = T.self,
        pairing: ServerPairing?,
        path: String,
        fileName: String,
        mimeType: String = "application/octet-stream",
        data fileData: Data,
        timeout: TimeInterval = 120,
        decoder: JSONDecoder = .snakeCase
    ) async throws -> T {
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
        body.append(fileData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        let req = try makeRequest(
            pairing: pairing, path: path, method: "POST", body: body,
            contentType: "multipart/form-data; boundary=\(boundary)", timeout: timeout
        )
        let (respData, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw apiError(extractError(respData), code: http.statusCode)
        }
        return try decoder.decode(T.self, from: respData)
    }

    func extractError(_ data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let detail = obj["detail"] as? String, !detail.isEmpty {
            return detail
        }
        return "请求失败"
    }

    func apiError(_ message: String, code: Int = -1) -> NSError {
        NSError(domain: "NovelAGY", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
