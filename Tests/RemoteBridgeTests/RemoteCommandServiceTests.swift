import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf
import RemoteBridge
import RemoteBridgeProto
import Testing

@testable import RemoteBridge

/// 命令服务(真服务端 + 真客户端,只绑回环、端口内核分配):八条调用每一种结果与契约的
/// 回复 / 状态码一一对应——重新开始 / 切回 / 压缩的 busy 与没写完盘、压缩失败的带原因、
/// 空编号与 UNSPECIFIED 的 bad_request、重读的原样摘要、skill 候选的 loading。
@Suite(.timeLimit(.minutes(2)))
@MainActor
struct RemoteCommandServiceTests {

    // MARK: - 造件

    /// 数据源的假件:各结局可摆,调用记下(摆与读都走 @MainActor 的口,客户端闭包是 @Sendable)
    @MainActor
    final class FakeSource: RemoteCommandSource {
        var startOverOutcome: RemoteStartOverOutcome = .done
        var resumeOutcome: RemoteResumeOutcome = .done
        var compactOutcome: RemoteCompactOutcome = .done
        var conversations: [Vela_Remote_V1_ResumableConversation] = []
        var summary = "已重新加载 skill、MCP 与 Agent 配置"
        var listing = RemoteSkillListing()
        private(set) var startOverCount = 0
        private(set) var resumeIDs: [String] = []
        private(set) var modes: [Vela_Remote_V1_PermissionMode] = []
        private(set) var efforts: [Vela_Remote_V1_Effort] = []

        /// 摆结局(测试从客户端闭包里 await 它)
        func arrange(startOver: RemoteStartOverOutcome? = nil, resume: RemoteResumeOutcome? = nil,
                     compact: RemoteCompactOutcome? = nil,
                     conversations: [Vela_Remote_V1_ResumableConversation]? = nil,
                     summary: String? = nil, listing: RemoteSkillListing? = nil) {
            if let startOver { self.startOverOutcome = startOver }
            if let resume { self.resumeOutcome = resume }
            if let compact { self.compactOutcome = compact }
            if let conversations { self.conversations = conversations }
            if let summary { self.summary = summary }
            if let listing { self.listing = listing }
        }

        /// 一次拿齐记下的调用(测试从客户端闭包里 await 它)
        func calls() -> (startOverCount: Int, resumeIDs: [String],
                         modes: [Vela_Remote_V1_PermissionMode], efforts: [Vela_Remote_V1_Effort]) {
            (startOverCount, resumeIDs, modes, efforts)
        }

        func startOver() async -> RemoteStartOverOutcome {
            startOverCount += 1
            return startOverOutcome
        }

        func listResumable() async -> [Vela_Remote_V1_ResumableConversation] { conversations }

        func resume(id: String) async -> RemoteResumeOutcome {
            resumeIDs.append(id)
            return resumeOutcome
        }

        func compact() async -> RemoteCompactOutcome { compactOutcome }

        func reload() async -> String { summary }

        func setPermissionMode(_ mode: Vela_Remote_V1_PermissionMode) async { modes.append(mode) }

        func setEffort(_ effort: Vela_Remote_V1_Effort) async { efforts.append(effort) }

        func listSkills() async -> RemoteSkillListing { listing }
    }

    private func makeServer(source: FakeSource) async throws -> (RemoteServer, Int) {
        let service = RemoteCommandService(source: source)
        let server = try await RemoteServer.start(
            host: "127.0.0.1", port: 0,
            services: [service],
            auth: AuthServerInterceptor.Config(token: "test-token", admission: OpenAdmission()))
        return (server, server.port)
    }

    private nonisolated func metadata(_ token: String) -> Metadata {
        var metadata = Metadata()
        metadata.addString(token, forKey: "authorization")
        return metadata
    }

    private nonisolated var options: CallOptions {
        var options = CallOptions.defaults
        options.timeout = .seconds(10)
        return options
    }

    private nonisolated func withClient<R: Sendable>(
        port: Int, token: String,
        _ body: @Sendable (Vela_Remote_V1_CommandService.Client<HTTP2ClientTransport.Posix>) async throws -> R
    ) async throws -> R {
        try await withGRPCClient(
            transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: port), transportSecurity: .plaintext)
        ) { client in
            try await body(Vela_Remote_V1_CommandService.Client(wrapping: client))
        }
    }

    /// 调一次,接住拒回来的错:(gRPC 状态码, ErrorInfo.reason);调用做成了交回 nil
    private nonisolated func rejection<R: Sendable>(
        _ work: @Sendable () async throws -> R
    ) async -> (RPCError.Code, String)? {
        do {
            _ = try await work()
            return nil
        } catch let error as RPCError {
            var reason = String(error.message.prefix(while: { $0 != ":" }))
            if let status = try? error.unpackGoogleRPCStatus(),
               let info = status.details.compactMap(\.errorInfo).first {
                reason = info.reason
            }
            return (error.code, reason)
        } catch {
            Issue.record("不是 RPCError:\(error)")
            return (.internalError, "")
        }
    }

    // MARK: - StartOver

    @Test("StartOver:做成回空回复;正在进行 busy、没写完盘 not_saved,状态码与原因对得上")
    func startOverOutcomes() async throws {
        let source = FakeSource()
        let (server, port) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        let (done, busy, notSaved, startOverCount) = try await withClient(port: port, token: token) { commands in
            func startOver() -> @Sendable () async throws -> Vela_Remote_V1_StartOverReply {
                { try await commands.startOver(
                    request: GRPCCore.ClientRequest(message: Vela_Remote_V1_StartOverRequest(), metadata: self.metadata(token)),
                    options: self.options) }
            }
            // 做成:不抛错就是空回复
            let done = await self.rejection(startOver())
            await source.arrange(startOver: .busy)
            let busy = await self.rejection(startOver())
            await source.arrange(startOver: .notSaved)
            let notSaved = await self.rejection(startOver())
            return (done, busy, notSaved, await source.calls().startOverCount)
        }

        #expect(done == nil)
        let busyCode = try #require(busy, "busy 应被拒")
        #expect(busyCode.0 == .failedPrecondition && busyCode.1 == "busy")
        let notSavedCode = try #require(notSaved, "notSaved 应被拒")
        #expect(notSavedCode.0 == .internalError && notSavedCode.1 == "not_saved")
        #expect(startOverCount == 3)  // 三次都落到了数据源(做成也要做)
    }

    // MARK: - ListResumable

    @Test("ListResumable:候选原样给(次序与四个字段),没有时回空表")
    func listResumable() async throws {
        let source = FakeSource()
        source.conversations = [
            .with {
                $0.id = "20261219-140300-aaaaaa"; $0.lastAtMs = 1_766_200_980_000
                $0.timeLabel = "12月19日 14:03"; $0.firstSaid = "第一句"; $0.messageCount = 4
            },
            .with {
                $0.id = "20261201-090000-bbbbbb"; $0.lastAtMs = 1_764_546_000_000
                $0.timeLabel = "12月1日 09:00"; $0.firstSaid = ""; $0.messageCount = 0
            },
        ]
        let (server, port) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        let (full, empty) = try await withClient(port: port, token: token) { commands in
            func list() -> @Sendable () async throws -> Vela_Remote_V1_ListResumableReply {
                { try await commands.listResumable(
                    request: GRPCCore.ClientRequest(message: Vela_Remote_V1_ListResumableRequest(), metadata: self.metadata(token)),
                    options: self.options) }
            }
            let full = try await list()()
            await source.arrange(conversations: [])
            let empty = try await list()()
            return (full, empty)
        }

        let conversations = full.conversations
        #expect(conversations.map(\.id) == ["20261219-140300-aaaaaa", "20261201-090000-bbbbbb"])
        #expect(conversations[0].lastAtMs == 1_766_200_980_000)
        #expect(conversations[0].timeLabel == "12月19日 14:03")
        #expect(conversations[0].firstSaid == "第一句" && conversations[0].messageCount == 4)
        #expect(conversations[1].firstSaid.isEmpty && conversations[1].messageCount == 0)
        #expect(empty.conversations.isEmpty)
    }

    // MARK: - Resume

    @Test("Resume:编号为空 bad_request 且不碰数据源;做成回空回复;busy / not_found / not_saved 各对得上")
    func resumeOutcomes() async throws {
        let source = FakeSource()
        let (server, port) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        let (empty, done, busy, notFound, notSaved, resumeIDs) = try await withClient(port: port, token: token) { commands in
            func resume(_ id: String) -> @Sendable () async throws -> Vela_Remote_V1_ResumeReply {
                { try await commands.resume(
                    request: GRPCCore.ClientRequest(message: .with { $0.id = id }, metadata: self.metadata(token)),
                    options: self.options) }
            }
            let empty = await self.rejection(resume(""))
            let done = await self.rejection(resume("20261219-140300-aaaaaa"))
            await source.arrange(resume: .busy)
            let busy = await self.rejection(resume("20261219-140300-aaaaaa"))
            await source.arrange(resume: .notFound)
            let notFound = await self.rejection(resume("20261219-140300-aaaaaa"))
            await source.arrange(resume: .notSaved)
            let notSaved = await self.rejection(resume("20261219-140300-aaaaaa"))
            return (empty, done, busy, notFound, notSaved, await source.calls().resumeIDs)
        }

        let emptyCode = try #require(empty, "空编号应被拒")
        #expect(emptyCode.0 == .invalidArgument && emptyCode.1 == "bad_request")
        #expect(done == nil)
        let busyCode = try #require(busy, "busy 应被拒")
        #expect(busyCode.0 == .failedPrecondition && busyCode.1 == "busy")
        let notFoundCode = try #require(notFound, "notFound 应被拒")
        #expect(notFoundCode.0 == .notFound && notFoundCode.1 == "conversation_not_found")
        let notSavedCode = try #require(notSaved, "notSaved 应被拒")
        #expect(notSavedCode.0 == .internalError && notSavedCode.1 == "not_saved")
        // 空编号没落到数据源,做成的原样交回
        #expect(resumeIDs == Array(repeating: "20261219-140300-aaaaaa", count: 4))
    }

    // MARK: - Compact

    @Test("Compact:做成了的在回复里(result + 三句共用文案);busy 拒;failed 带原因回 compact_failed")
    func compactOutcomes() async throws {
        let source = FakeSource()
        let (server, port) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        let (done, nothing, cancelled, busy, failed) = try await withClient(port: port, token: token) { commands in
            func compact() -> @Sendable () async throws -> Vela_Remote_V1_CompactReply {
                { try await commands.compact(
                    request: GRPCCore.ClientRequest(message: Vela_Remote_V1_CompactRequest(), metadata: self.metadata(token)),
                    options: self.options) }
            }
            let done = try await compact()()
            await source.arrange(compact: .nothingToCompact)
            let nothing = try await compact()()
            await source.arrange(compact: .cancelled)
            let cancelled = try await compact()()
            await source.arrange(compact: .busy)
            let busy = await self.rejection(compact())
            await source.arrange(compact: .failed("检查点不比被压的原文小"))
            let failed = await self.rejection(compact())
            return (done, nothing, cancelled, busy, failed)
        }

        #expect(done.result == .done && done.text == RemoteCompactText.done)
        #expect(nothing.result == .nothingToCompact && nothing.text == RemoteCompactText.nothingToCompact)
        #expect(cancelled.result == .cancelled && cancelled.text == RemoteCompactText.cancelled)
        let busyCode = try #require(busy, "busy 应被拒")
        #expect(busyCode.0 == .failedPrecondition && busyCode.1 == "busy")
        let failedCode = try #require(failed, "压缩失败应被拒")
        #expect(failedCode.0 == .internalError && failedCode.1 == "compact_failed")
    }

    // MARK: - Reload

    @Test("Reload:重读的摘要原样回")
    func reloadEchoesSummary() async throws {
        let source = FakeSource()
        source.summary = "已重新加载:skill 3 个、MCP 2 个"
        let (server, port) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        let summary = try await withClient(port: port, token: token) { commands in
            let reply = try await commands.reload(
                request: GRPCCore.ClientRequest(message: Vela_Remote_V1_ReloadRequest(), metadata: self.metadata(token)),
                options: self.options)
            return reply.summary
        }
        #expect(summary == "已重新加载:skill 3 个、MCP 2 个")
    }

    // MARK: - SetPermissionMode / SetEffort

    @Test("SetPermissionMode / SetEffort:UNSPECIFIED 拒 bad_request 且不碰数据源;其余照换去写,做成回空回复")
    func setPermissionModeAndEffort() async throws {
        let source = FakeSource()
        let (server, port) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        let (rejected, modes, efforts) = try await withClient(port: port, token: token) { commands in
            let badMode = await self.rejection {
                try await commands.setPermissionMode(
                    request: GRPCCore.ClientRequest(
                        message: .with { $0.mode = .unspecified }, metadata: self.metadata(token)),
                    options: self.options)
            }
            let badEffort = await self.rejection {
                try await commands.setEffort(
                    request: GRPCCore.ClientRequest(
                        message: .with { $0.effort = .unspecified }, metadata: self.metadata(token)),
                    options: self.options)
            }
            _ = try await commands.setPermissionMode(
                request: GRPCCore.ClientRequest(message: .with { $0.mode = .autoApprove }, metadata: self.metadata(token)),
                options: self.options)
            _ = try await commands.setEffort(
                request: GRPCCore.ClientRequest(message: .with { $0.effort = .max }, metadata: self.metadata(token)),
                options: self.options)
            // 认不得的值(比这台 Mac 新的契约加的档)同拒,不落成某一档写进去
            let unknownMode = await self.rejection {
                try await commands.setPermissionMode(
                    request: GRPCCore.ClientRequest(
                        message: .with { $0.mode = Vela_Remote_V1_PermissionMode(rawValue: 99)! }, metadata: self.metadata(token)),
                    options: self.options)
            }
            let unknownEffort = await self.rejection {
                try await commands.setEffort(
                    request: GRPCCore.ClientRequest(
                        message: .with { $0.effort = Vela_Remote_V1_Effort(rawValue: 99)! }, metadata: self.metadata(token)),
                    options: self.options)
            }
            let calls = await source.calls()
            return ([badMode, badEffort, unknownMode, unknownEffort], calls.modes, calls.efforts)
        }

        // 四种都是 INVALID_ARGUMENT(bad_request),都没落到数据源上
        #expect(rejected.count == 4)
        for rejection in rejected {
            #expect(rejection?.0 == .invalidArgument && rejection?.1 == "bad_request")
        }
        #expect(modes == [.autoApprove])
        #expect(efforts == [.max])
    }

    // MARK: - ListSkills

    @Test("ListSkills:候选与 loading 原样给;还在读时 skills 为空、loading = true")
    func listSkills() async throws {
        let source = FakeSource()
        let (server, port) = try await makeServer(source: source)
        defer { server.stop() }
        let token = "test-token"

        let (loading, loaded, none) = try await withClient(port: port, token: token) { commands in
            func list() -> @Sendable () async throws -> Vela_Remote_V1_ListSkillsReply {
                { try await commands.listSkills(
                    request: GRPCCore.ClientRequest(message: Vela_Remote_V1_ListSkillsRequest(), metadata: self.metadata(token)),
                    options: self.options) }
            }
            await source.arrange(listing: RemoteSkillListing(candidates: [], loading: true))
            let loading = try await list()()
            await source.arrange(listing: RemoteSkillListing(candidates: [
                .with { $0.name = "daily-report"; $0.description_p = "写日报" },
            ], loading: false))
            let loaded = try await list()()
            await source.arrange(listing: RemoteSkillListing())
            let none = try await list()()
            return (loading, loaded, none)
        }

        #expect(loading.loading && loading.skills.isEmpty)
        #expect(!loaded.loading)
        #expect(loaded.skills.map(\.name) == ["daily-report"])
        #expect(loaded.skills.map(\.description_p) == ["写日报"])
        #expect(!none.loading && none.skills.isEmpty)
    }
}
