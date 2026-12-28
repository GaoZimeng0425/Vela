import Foundation
import Testing
@testable import AgentCore

/// 审批规则链的几条承诺(ADR-0025 第 9 节):记什么、对哪场对话、放行后执行前再看一眼
@Suite("审批规则链", .timeLimit(.minutes(1)))
struct ApprovalChainTests {
    final class Tools: ToolExecuting, @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        let specs: [ToolSpec] = []
        func execute(_ call: ToolCall) async -> ToolResult {
            lock.withLock { items.append(call.name) }
            return .success("ok")
        }

        var ran: [String] { lock.withLock { items } }
    }

    /// 按顺序回答;问完了的按拒绝
    final class Approver: Approving, @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [Approval]
        private var requests: [ApprovalRequest] = []
        private let onAsk: @Sendable () -> Void

        init(_ answers: Approval..., onAsk: @escaping @Sendable () -> Void = {}) {
            self.answers = answers
            self.onAsk = onAsk
        }

        func approve(_ request: ApprovalRequest) async -> Approval {
            onAsk()
            return lock.withLock {
                requests.append(request)
                return answers.isEmpty ? .denied : answers.removeFirst()
            }
        }

        var asked: [ApprovalRequest] { lock.withLock { requests } }
    }

    final class Screen: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String
        init(_ label: String) { value = label }
        var label: String {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    final class Begun: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func note() { lock.withLock { n += 1 } }
        var count: Int { lock.withLock { n } }
    }

    private let click = ToolCall(name: "click", args: ["ref": "e1"])
    private let front = ToolCall(name: "press_key", args: ["key": "tab", "foreground": "true"])

    private func scene(_ screen: Screen, bundleID: String = "com.apple.Notes") -> @Sendable (ToolCall) async -> GateScene {
        { _ in
            GateScene(bundleID: bundleID, appName: "备忘录", appPID: 1, controls: {
                [GateControl(role: "AXButton", label: screen.label, pressable: true)]
            })
        }
    }

    private func gated(_ tools: Tools, _ approver: Approver, screen: Screen = Screen("删除"),
                       conversation: ConversationApprovals = ConversationApprovals(),
                       permissions: PermissionState? = nil, foreground: ForegroundUse? = nil) -> GatedExecutor {
        GatedExecutor(inner: tools, chain: .unsandboxed(), approver: approver, scene: scene(screen),
                      conversation: conversation, permissions: permissions, foreground: foreground)
    }

    @Test("超时、停止、撤下都不记成拒绝:下一次照样问", arguments: [Approval.expired, .withdrawn])
    func notRemembered(answer: Approval) async throws {
        let tools = Tools()
        let approver = Approver(answer, .allowed)
        let conversation = ConversationApprovals()
        let chain = gated(tools, approver, conversation: conversation)
        _ = try? await chain.execute(front)
        #expect(conversation.entries.isEmpty)
        #expect(try await chain.execute(front).ok)
        #expect(approver.asked.count == 2)
    }

    @Test("前台被拒记住:任务不中止,下一次不弹卡")
    func foregroundDenialRemembered() async throws {
        let tools = Tools()
        let approver = Approver(.denied)
        let chain = gated(tools, approver)
        #expect(try await chain.execute(front).effect == .refused)
        #expect(try await chain.execute(front).effect == .refused)
        #expect(approver.asked.count == 1 && tools.ran.isEmpty)
    }

    @Test("换了对话:旧那份清空、照样能记,两边互不相见;下级沿用上级那份;查不到来源的是空的")
    func conversations() {
        let book = ConversationBook()
        let old = book.current
        old.remember([GateClass(key: "k", scope: "s")], allowed: true)
        book.bind("child", to: old)
        #expect(book.approvals(for: "child") === old)
        book.startConversation()
        #expect(book.approvals(for: "child").decision(for: "k") == nil)
        old.remember([GateClass(key: "k2", scope: "s")], allowed: true)
        #expect(book.approvals(for: "child").decision(for: "k2") == true)
        #expect(book.current.decision(for: "k2") == nil)
        #expect(book.current !== old && book.current.entries.isEmpty)
        let unknown = book.approvals(for: "webhook")
        #expect(unknown !== book.current && unknown.entries.isEmpty)
    }

    @Test("高危放行后控件变了:不执行、不再弹卡;没变就执行", arguments: [false, true])
    func recheck(changes: Bool) async throws {
        let tools = Tools()
        let screen = Screen("删除")
        let approver = Approver(.allowed, onAsk: { if changes { screen.label = "付款" } })
        let result = try await gated(tools, approver, screen: screen).execute(click)
        #expect(approver.asked.count == 1)
        #expect(tools.ran == (changes ? [] : ["click"]))
        #expect(changes ? result.detail == GatedExecutor.changedSinceAsked : result.ok)
    }

    @Test("高危卡没有「始终允许」,控件名带换行也只占一行")
    func dangerCard() async throws {
        let approver = Approver(.allowed)
        _ = try? await gated(Tools(), approver, screen: Screen("删除"), permissions: PermissionState()).execute(click)
        let card = try #require(approver.asked.first)
        #expect(card.alwaysScope == nil && !card.onceAlsoRemembers)
        #expect(!card.reason.contains("\n") && card.reason.contains("删除"))
    }

    /// 手机通知上的「允许」看不到范围说明:合卡时「前台记到这场对话」要靠问话第一行说出来
    @Test("前台和别的事合在一张卡上:问话第一行带「同意后这场对话里不再问」")
    func combinedCardSaysForegroundIsRemembered() {
        let card = GateChain.card([
            GateAsk(ruleID: "a", kind: GateClass(key: "a", scope: "用前台"),
                    question: "要用前台操作「访达」吗?会占用你的键盘鼠标,同意后这场对话里不再问", refusal: "拒"),
            GateAsk(ruleID: "b", kind: GateClass(key: "b", scope: "删除"), question: "要删除吗?"),
        ])
        #expect(card.alwaysScope == nil && card.onceAlsoRemembers)
        #expect(card.reason.split(separator: "\n").first?.contains("同意后这场对话里不再问") == true)
    }

    @Test("聊天软件回车问,Shift+回车不问")
    func chatEnter() {
        let wechat = GateScene(bundleID: "com.tencent.xinWeChat", appName: "微信")
        let chain = GateChain(rules: [DangerRule()])
        let enter = Verdict(chain, ToolCall(name: "press_key", args: ["key": "enter"]), wechat)
        let shifted = Verdict(chain, ToolCall(name: "press_key", args: ["key": "shift+enter"]), wechat)
        #expect(enter != .pass && shifted == .pass)
    }

    @Test("用过前台只报一次;没要过前台、被拒的不报")
    func foregroundUse() async throws {
        let begun = Begun()
        let use = ForegroundUse(onBegin: { begun.note() })
        let chain = gated(Tools(), Approver(.allowed), foreground: use)
        _ = try await chain.execute(front)
        _ = try await chain.execute(front)
        #expect(begun.count == 1)
        #expect(use.end() == ForegroundUse.Ended(apps: ["备忘录"], used: true))
        #expect(use.end() == nil)

        let none = ForegroundUse(onBegin: {})
        _ = try await gated(Tools(), Approver(.denied), foreground: none).execute(front)
        #expect(none.end() == nil)
    }

    @Test("改造前记的门控记录照读")
    func oldRecords() throws {
        let old = #"{"callID":"c","tool":"run_script","ruleID":"run-script:ls","reason":"r","outcome":"approved","waitMs":3}"#
        let decision = try JSONDecoder().decode(GateDecision.self, from: Data(old.utf8))
        #expect(decision.outcome == .approved && decision.session == nil && decision.always == nil)
    }
}
