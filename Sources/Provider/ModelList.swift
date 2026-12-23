import Foundation

/// 接口清单里的一个模型;接口没报的项是 nil
public struct ListedModel: Sendable, Equatable {
    public let id: String
    public let contextWindow: Int?
    public let maxOutputTokens: Int?
    public let seesImages: Bool?

    public init(id: String, contextWindow: Int? = nil, maxOutputTokens: Int? = nil, seesImages: Bool? = nil) {
        self.id = id
        self.contextWindow = contextWindow
        self.maxOutputTokens = maxOutputTokens
        self.seesImages = seesImages
    }
}

/// 拿清单出的问题(给用户看的一句话;不带服务器回的文字,里面可能回显了 key)
public enum ModelListError: Error, Sendable, Equatable, CustomStringConvertible {
    case unauthorized
    case unsupported
    case timedOut
    case unreachable
    case tooLarge
    case unreadable
    case http(Int)

    public var description: String {
        switch self {
        case .unauthorized: return "key 不对,或没有权限"
        case .unsupported: return "这个接口不给模型清单,在下面手动填模型名"
        case .timedOut: return "等了 15 秒没有回应"
        case .unreachable: return "连不上这个地址,检查地址和网络"
        case .tooLarge: return "回的清单太大,没有读完;在下面手动填模型名"
        case .unreadable: return "回的不是模型清单;检查地址,或手动填模型名"
        case .http(let code): return "接口返回 HTTP \(code)"
        }
    }
}

/// OpenAI 兼容接口的 `GET …/models`
public enum ModelList {
    /// 一次往返:回正文与状态码(注入点:单测喂固定内容)
    public typealias Fetching = @Sendable (URLRequest) async throws -> (Data, Int)

    static let timeout: TimeInterval = 15
    /// 正文上限:OpenRouter 的清单几百 KB,给到 8 MB
    public static let sizeLimit = 8_000_000
    private static let countLimit = 2_000

    public static func url(for endpoint: ModelEndpoint) -> URL {
        guard var components = URLComponents(url: endpoint.requestURL, resolvingAgainstBaseURL: false) else {
            return endpoint.requestURL
        }
        components.percentEncodedPath = String(components.percentEncodedPath.dropLast("/chat/completions".count)) + "/models"
        return components.url ?? endpoint.requestURL
    }

    static func request(endpoint: ModelEndpoint, apiKey: String) -> URLRequest {
        var request = URLRequest(url: url(for: endpoint))
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        return request
    }

    public static func fetch(endpoint: ModelEndpoint, apiKey: String,
                             using fetching: @escaping Fetching = { try await urlSessionFetch($0) }) async throws -> [ListedModel] {
        let data: Data
        let status: Int
        do {
            (data, status) = try await withDeadline { try await fetching(request(endpoint: endpoint, apiKey: apiKey)) }
        } catch let error as ModelListError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            throw ModelListError.timedOut
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ModelListError.unreachable
        }
        switch status {
        case 200..<300: return try parse(data, apiKey: apiKey)
        case 401, 403: throw ModelListError.unauthorized
        case 404, 405: throw ModelListError.unsupported
        default: throw ModelListError.http(status)
        }
    }

    /// 整个往返限时(请求自己的超时只管两段数据之间的空档)
    private static func withDeadline<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw ModelListError.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw ModelListError.timedOut }
            return first
        }
    }

    /// 真传输:与对话请求一样不跟重定向、回环不走代理;超过 `limit` 就停
    public static func urlSessionFetch(_ request: URLRequest, limit: Int = sizeLimit) async throws -> (Data, Int) {
        let session = request.url.map(OpenAICompatibleClient.session(for:)) ?? .shared
        let (bytes, response) = try await session.bytes(for: request, delegate: RedirectRefuser())
        guard let http = response as? HTTPURLResponse else { throw ModelListError.unreadable }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw ModelListError.tooLarge }
            data.append(byte)
        }
        return (data, http.statusCode)
    }

    /// 模型名是接口给的:太长的、带控制或格式字符的、把这次的 key 回显进来的不要。
    /// 不到 8 个字符的 key 不查:那是给本机服务随便填的,查了会误伤正常名字
    private static func usable(_ id: String, apiKey: String) -> Bool {
        !id.isEmpty && id.unicodeScalars.count <= 200 && !id.unicodeScalars.contains { $0.isHidden }
            && (apiKey.count < OpenAICompatibleClient.shortestSecretKey || !id.contains(apiKey))
    }

    private static func parse(_ data: Data, apiKey: String) throws -> [ListedModel] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = object["data"] as? [[String: Any]] else { throw ModelListError.unreadable }
        var seen: Set<String> = []
        return entries.compactMap { entry -> ListedModel? in
            guard let id = entry["id"] as? String, usable(id, apiKey: apiKey), seen.insert(id).inserted else { return nil }
            let architecture = entry["architecture"] as? [String: Any]
            let provider = entry["top_provider"] as? [String: Any]
            let inputs = (architecture?["input_modalities"] ?? entry["input_modalities"]) as? [String]
            return ListedModel(id: id,
                               contextWindow: number(entry["context_length"] ?? entry["context_window"]),
                               maxOutputTokens: number(provider?["max_completion_tokens"] ?? entry["max_output_tokens"]),
                               seesImages: inputs.map { $0.contains("image") })
        }.prefix(countLimit).map { $0 }
    }

    private static func number(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, number.intValue > 0 else { return nil }
        return number.intValue
    }
}
