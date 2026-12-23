import Foundation
import MCPServer

/// 设置里 MCP server 那几行的登录(ADR-0018):各行登录了没有、正在登录哪一个、没成的原因
@MainActor
final class MCPLoginModel: ObservableObject {
    struct Failure: Equatable {
        let server: String
        let error: MCPLoginError
    }

    @Published private(set) var states: [String: MCPLoginState] = [:]
    /// 授权页开着、等用户点的那一个;一次只登录一个
    @Published private(set) var loggingIn: String?
    /// 最近一次没成的;再点就清掉
    @Published private(set) var failure: Failure?

    private let source: MCPMounting
    private var attempt: Task<Void, Never>?

    init(source: MCPMounting) {
        self.source = source
        source.onLoginRequired = { [weak self] in
            Task { @MainActor in await self?.refresh() }
        }
    }

    func refresh() async { states = await source.loginStates() }

    func logIn(_ server: String) {
        guard loggingIn == nil else { return }
        loggingIn = server
        failure = nil
        attempt = Task {
            await settle(server, await source.logIn(server))
            loggingIn = nil
            attempt = nil
        }
    }

    func cancel() { attempt?.cancel() }

    func logOut(_ server: String) async {
        failure = nil
        await settle(server, await source.logOut(server))
    }

    private func settle(_ server: String, _ result: Result<Void, MCPLoginError>) async {
        if case .failure(let error) = result { failure = Failure(server: server, error: error) }
        await refresh()
    }
}
