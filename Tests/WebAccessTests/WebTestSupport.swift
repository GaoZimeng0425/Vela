import Foundation
@testable import WebAccess

/// 假传输:记下发出去的请求,按给的回应答;测试一律不联网
final class FakeTransport: WebTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [URLRequest] = []
    private let answer: @Sendable (URLRequest) throws -> WebResponse

    init(_ answer: @escaping @Sendable (URLRequest) throws -> WebResponse) {
        self.answer = answer
    }

    convenience init(status: Int = 200, _ body: String) {
        self.init { _ in WebResponse(status: status, body: Data(body.utf8)) }
    }

    var requests: [URLRequest] { lock.withLock { sent } }

    func send(_ request: URLRequest) async throws -> WebResponse {
        lock.withLock { sent.append(request) }
        return try answer(request)
    }
}

extension URLRequest {
    var bodyJSON: [String: Any] {
        httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    var query: [String: String] {
        let items = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }
}

func failureKind(_ body: () async throws -> some Sendable) async -> WebFailure.Kind? {
    do {
        _ = try await body()
        return nil
    } catch {
        return (error as? WebFailure)?.kind
    }
}
