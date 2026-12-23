import Foundation
import Provider
import Testing
@testable import Vela

/// 每个用例一套独立的偏好,用完清掉
final class TempDefaults: @unchecked Sendable {
    /// 套件名给绝对路径:偏好文件落在临时目录,不进 ~/Library/Preferences
    let name = FileManager.default.temporaryDirectory.appending(path: "vela-test-\(UUID().uuidString)").path
    let defaults: UserDefaults

    init() { defaults = UserDefaults(suiteName: name)! }
    deinit {
        defaults.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(atPath: name + ".plist")
    }
}

/// 记录实际发出的请求,回一句固定的话
final class Wire: @unchecked Sendable {
    struct Sent: Equatable {
        let url: String
        let authorization: String
        let model: String
    }

    private let lock = NSLock()
    private var requests: [Sent] = []

    /// 取走到目前为止发出的请求
    func drain() -> [Sent] {
        lock.withLock {
            defer { requests = [] }
            return requests
        }
    }

    var transport: OpenAICompatibleClient.Transporting {
        { request in
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            self.lock.withLock {
                self.requests.append(Sent(url: request.url?.absoluteString ?? "",
                                          authorization: request.value(forHTTPHeaderField: "Authorization") ?? "",
                                          model: body?["model"] as? String ?? ""))
            }
            let lines = AsyncThrowingStream<String, Error> { continuation in
                continuation.yield(#"data: {"choices":[{"delta":{"content":"ok"},"finish_reason":"stop"}]}"#)
                continuation.yield("data: [DONE]")
                continuation.finish()
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (lines, response)
        }
    }
}

enum Fixtures {
    static let zhipu = ModelProvider(id: "z", name: "智谱", address: ModelEndpoint.defaultText, models: [
        ModelEntry(id: "flash", seesImages: true, contextWindow: 1_000_000, maxOutputTokens: 32_768),
        ModelEntry(id: "text", seesImages: false, contextWindow: 200_000, maxOutputTokens: 8_192),
    ], usesOriginKey: true)
    static let other = ModelProvider(id: "o", name: "别家", address: "https://api.example.com/v1", models: [
        ModelEntry(id: "eyes", seesImages: true, contextWindow: 128_000, maxOutputTokens: 4_096),
    ])
    static let zhipuURL = ModelEndpoint.default.requestURL.absoluteString
    static let otherURL = "https://api.example.com/v1/chat/completions"

    static func config(decision: String = "flash", vision: VisionChoice = .same) -> ModelConfig {
        ModelConfig(providers: [zhipu, other], decision: ModelRef(provider: "z", model: decision), vision: vision)
    }

    static let eyes = VisionChoice.model(ModelRef(provider: "o", model: "eyes"))

    static func resolver(_ keychain: MemoryKeychain = MemoryKeychain(), environment: String? = "sk-z",
                         otherKey: String? = "sk-o") throws -> ModelKeyResolver {
        let store = ModelKeyStore(store: keychain)
        if let otherKey { try store.save(otherKey, for: try ModelEndpoint.parse(other.address).get(), provider: other.id) }
        return ModelKeyResolver(keys: store, takeEnvironmentKey: { environment })
    }
}
