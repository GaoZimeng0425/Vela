import Foundation

public enum SSE {
    /// 从 URLSession 的字节流里逐行产出 SSE `data:` 负载(跳过 event:/注释/空行)。
    /// Task 取消时 bytes.lines 会抛 CancellationError,由调用方收尾。
    static func dataPayloads(_ bytes: URLSession.AsyncBytes) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines {
                        if line.hasPrefix("data:") {
                            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                            if !payload.isEmpty { continuation.yield(payload) }
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func jsonObject(_ payload: String) -> [String: Any]? {
        guard let data = payload.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// JSON 字符串 → 对象字典(失败给空对象,保持请求可发出)
    public static func parseJSONObject(_ jsonString: String) -> [String: Any] {
        guard let data = jsonString.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return [:] }
        return obj
    }
}

/// 发请求 + 校验 HTTP 状态;非 2xx 时把响应体带进 LLMError。
enum HTTP {
    static func postJSON(
        url: URL, headers: [String: String], body: Data, clientName: String
    ) async throws -> URLSession.AsyncBytes {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.httpBody = body

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError(status: -1, body: "not an HTTP response", clientName: clientName)
        }
        guard (200..<300).contains(http.statusCode) else {
            var bodyText = ""
            for try await line in bytes.lines.prefix(50) { bodyText += line }
            throw LLMError(status: http.statusCode, body: bodyText, clientName: clientName)
        }
        return bytes
    }
}
