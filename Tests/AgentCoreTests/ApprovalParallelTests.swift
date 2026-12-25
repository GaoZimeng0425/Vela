import Foundation
import Testing
import TestTempRoot
import TestWaits
@testable import AgentCore

/// 同时到的几张卡与合并卡(ADR-0025 第 9 节):同意只算到它管的那一张上,按钮各记各的
@Suite("审批:并行与合并卡", .timeLimit(.minutes(1)))
struct ApprovalParallelTests {
    typealias Tools = ApprovalChainTests.Tools
    typealias Approver = ApprovalChainTests.Approver
    typealias Begun = ApprovalChainTests.Begun

    /// 卡挂着不答,等测试按先后放答案
    final class Holding: Approving, @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [ApprovalRequest] = []
        private var waiting: [CheckedContinuation<Approval, Never>] = []

        func approve(_ request: ApprovalRequest) async -> Approval {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    requests.append(request)
                    waiting.append(continuation)
                }
            }
        }

        var asked: [ApprovalRequest] { lock.withLock { requests } }
        var pending: Int { lock.withLock { waiting.count } }
        func answer(_ approval: Approval) {
            lock.withLock { waiting.isEmpty ? nil : waiting.removeFirst() }?.resume(returning: approval)
        }
    }

    private func images(_ names: [String]) throws -> [ToolCall] {
        let folder = TestTempRoot.url.appendingPathComponent("approval-images-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return names.map { name in
            let file = folder.appendingPathComponent(name)
            FileManager.default.createFile(atPath: file.path, contents: Data())
            return ToolCall(name: "read_image", args: ["file": file.path])
        }
    }

    /// 两张图同时读:第一张的卡挂住之后第二张才进来,进来了才放第一张的答案
    private func parallel(_ calls: [ToolCall], answer: Approval) async throws
        -> (tools: Tools, approver: Holding, first: Task<ToolResult, Error>, second: Task<ToolResult, Error>) {
        let tools = Tools()
        let approver = Holding()
        let scenes = Begun()
        let gate = GatedExecutor(inner: tools, chain: .standard(), approver: approver,
                                 scene: { _ in scenes.note(); return GateScene() })
        let first = Task { try await gate.execute(calls[0]) }
        #expect(await TestWaits.until { approver.pending == 1 })
        let second = Task { try await gate.execute(calls[1]) }
        #expect(await TestWaits.until { scenes.count == 2 })
        _ = try await gate.execute(ToolCall(id: "noop", name: "noop")) // 过一趟执行器:第二张这时已经排上
        approver.answer(answer)
        return (tools, approver, first, second)
    }

    @Test("点放行只过卡上那张:另一张重新裁决后自己弹卡,拒了就不读")
    func allowedCoversOnlyTheShownCard() async throws {
        let calls = try images(["a.png", "b.png"])
        let run = try await parallel(calls, answer: .allowed)
        #expect(await TestWaits.until { run.approver.asked.count == 2 && run.approver.pending == 1 })
        #expect(run.approver.asked[0].reason.contains("a.png") && run.approver.asked[1].reason.contains("b.png"))
        run.approver.answer(.denied)
        #expect(try await TestWaits.result(run.first).ok)
        await #expect(throws: GateDenied.self) { try await run.second.value }
        #expect(run.tools.ran == ["noop", "read_image"])
    }

    @Test("点本次一直同意:另一张不再弹卡,直接读")
    func sessionCoversTheOther() async throws {
        let run = try await parallel(try images(["a.png", "b.png"]), answer: .session)
        #expect(try await TestWaits.result(run.first).ok)
        #expect(try await TestWaits.result(run.second).ok)
        #expect(run.approver.asked.count == 1 && run.tools.ran.filter { $0 == "read_image" }.count == 2)
    }

    @Test("卡上文字全同的共用回答:只弹一张", arguments: [Approval.allowed, .denied])
    func identicalCardsShare(answer: Approval) async throws {
        let one = try images(["a.png"])[0]
        let run = try await parallel([one, one], answer: answer)
        let firstOK = (try? await TestWaits.result(run.first))?.ok == true
        let secondOK = (try? await TestWaits.result(run.second))?.ok == true
        let ran = run.tools.ran.filter { $0 == "read_image" }.count
        #expect(run.approver.asked.count == 1)
        #expect(ran == (answer == .allowed ? 2 : 0))
        #expect(firstOK == (answer == .allowed) && secondOK == (answer == .allowed))
    }

    // MARK: - 合并卡(前台 + 发消息)

    private let wechat = GateScene(bundleID: "com.tencent.xinWeChat", appName: "微信", appPID: 1)
    private let enterFront = ToolCall(name: "press_key", args: ["key": "enter", "foreground": "true"])
    private let tabFront = ToolCall(name: "press_key", args: ["key": "tab", "foreground": "true"])

    private func gated(_ tools: Tools, _ approver: Approver, _ conversation: ConversationApprovals,
                       _ permissions: PermissionState, scene: GateScene) -> GatedExecutor {
        GatedExecutor(inner: tools, chain: .standard(), approver: approver, scene: { _ in scene },
                      conversation: conversation, permissions: permissions)
    }

    @Test("合并卡四个按钮各记什么;发消息给不起,卡上没有「始终允许」",
          arguments: [(Approval.allowed, ["foreground"], true), (.session, ["foreground", "send:com.tencent.xinWeChat"], true),
                      (.always, [], true), (.denied, [], false)])
    func mergedCardButtons(answer: Approval, remembered: [String], runs: Bool) async throws {
        let tools = Tools()
        let approver = Approver(answer)
        let conversation = ConversationApprovals()
        let permissions = PermissionState()
        _ = try? await gated(tools, approver, conversation, permissions, scene: wechat).execute(enterFront)
        let card = try #require(approver.asked.first)
        #expect(approver.asked.count == 1 && card.offersOnce && card.alwaysScope == nil)
        #expect(card.reason.contains("微信") && card.reason.contains("前台") && card.reason.contains("发消息"))
        #expect(card.conversationScope.contains("前台整场都同意"))
        #expect(conversation.entries.map(\.key).sorted() == remembered)
        let allAllowed = conversation.entries.allSatisfy { $0.allowed }
        #expect(allAllowed)
        #expect(permissions.alwaysRules.isEmpty)
        #expect(tools.ran == (runs ? ["press_key"] : []))
    }

    @Test("拒绝合并卡不会禁掉前台:下一次只要前台的照样问")
    func mergedDenialKeepsForegroundAskable() async throws {
        let tools = Tools()
        let approver = Approver(.denied, .allowed)
        let chain = gated(tools, approver, ConversationApprovals(), PermissionState(), scene: wechat)
        await #expect(throws: GateDenied.self) { try await chain.execute(enterFront) }
        #expect(try await chain.execute(tabFront).ok)
        #expect(approver.asked.count == 2 && tools.ran == ["press_key"])
    }

    @Test("含前台的合并卡不给「始终允许」:两类各自给得起也不给,清单不动")
    func mergedForegroundOffersNoAlways() async throws {
        let approver = Approver(.always)
        let permissions = PermissionState()
        let terminal = GateScene(bundleID: "com.apple.Terminal", appName: "终端", appPID: 1)
        _ = try await gated(Tools(), approver, ConversationApprovals(), permissions, scene: terminal).execute(enterFront)
        #expect(approver.asked.first?.alwaysScope == nil)
        #expect(permissions.alwaysRules.isEmpty)
    }

    @Test("等卡期间换了对话:旧任务的同意记在旧的那份、下次不再问,新对话里没有;新对话的同意它也用不到")
    func conversationSwitchedWhileWaiting() async throws {
        let tools = Tools()
        let book = ConversationBook()
        let old = book.current
        old.remember([GateClass(key: "k", scope: "s")], allowed: true)
        let approver = Approver(.session, onAsk: { book.startConversation() })
        let chain = gated(tools, approver, old, PermissionState(), scene: wechat)
        #expect(try await chain.execute(tabFront).ok)
        #expect(old.entries.map(\.key) == ["foreground"]) // 换对话时清空过,之后记的是这一次的
        #expect(book.current.entries.isEmpty)
        #expect(try await chain.execute(tabFront).ok)
        #expect(approver.asked.count == 1 && tools.ran == ["press_key", "press_key"])
        book.current.remember([GateClass(key: "other", scope: "s")], allowed: true)
        #expect(old.decision(for: "other") == nil)
    }
}
