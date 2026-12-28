import Foundation
import Testing
@testable import AgentCore

/// 脚本里踩中的高危:卡面、清单盖不住、放行后执行前再比一遍
@Suite("审批:脚本内容上卡", .timeLimit(.minutes(1)))
struct ScriptGateTests {
    private typealias Tools = ApprovalChainTests.Tools
    private typealias Approver = ApprovalChainTests.Approver

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ScriptInspection
        init(_ value: ScriptInspection) { self.value = value }
        var inspection: ScriptInspection {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private final class Decisions: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [GateDecision] = []
        var all: [GateDecision] { lock.withLock { items } }
        func add(_ decision: GateDecision) { lock.withLock { items.append(decision) } }
    }

    private static let run = ToolCall(name: "run_script", args: ["command": "bash ~/x/clean.sh"])

    private static func hit(_ line: Int, _ text: String = #"rm -rf "$OUT""#, path: String = "~/x/clean.sh",
                            risk: CommandRisk = .delete) -> ScriptInspection.Hit {
        ScriptInspection.Hit(path: path, line: line, risk: risk, text: text)
    }

    private static let found = ScriptInspection(hits: [hit(5)], fingerprint: "a")

    private func gated(_ tools: Tools, _ approver: Approver, _ box: Box, permissions: PermissionState = PermissionState(),
                       decisions: Decisions = Decisions()) -> GatedExecutor {
        GatedExecutor(inner: tools, chain: .standard(), approver: approver,
                      scene: { _ in GateScene(scripts: box.inspection) }, permissions: permissions,
                      onDecision: { decisions.add($0) })
    }

    private func card(_ call: ToolCall, _ scripts: ScriptInspection, bundleID: String? = nil) -> GateChain.Card? {
        guard case .items(let items) = GateChain.standard().judge(call, in: GateScene(bundleID: bundleID, scripts: scripts)),
              !items.isEmpty else { return nil }
        return GateChain.card(items)
    }

    @Test("问话写文件名与行号,命令块后面列那一行")
    func cardText() throws {
        let card = try #require(card(Self.run, Self.found))
        #expect(card.reason == "执行命令?它会运行脚本文件或代码;脚本「clean.sh」第 5 行会删除文件或丢弃改动\n"
            + "bash ~/x/clean.sh\n\n脚本里要留意的(共 1 处):\n~/x/clean.sh:5  rm -rf \"$OUT\"")
        #expect(card.alwaysScope == nil)
    }

    @Test("块里最多 5 行、每行最多 160 字;问话每类只说第一处、最多 3 处;不可见字符换掉")
    func cardLimits() throws {
        let long = "rm " + String(repeating: "x", count: 200)
        let hits = [Self.hit(1, long), Self.hit(2, "rm a\u{202E}b"), Self.hit(3), Self.hit(3, risk: .system),
                    Self.hit(4, risk: .exfil), Self.hit(5, risk: .remote), Self.hit(6), Self.hit(7, "")]
        let reason = try #require(card(Self.run, ScriptInspection(hits: hits, fingerprint: "a"))).reason
        #expect(reason.contains("脚本里要留意的(共 7 处):"))
        #expect(reason.contains("…(这一行共 203 字)") && reason.contains("rm a\u{FFFD}b") && !reason.contains("\u{202E}"))
        #expect(!reason.contains("clean.sh:6"))
        let question = String(reason.prefix { $0 != "\n" })
        #expect(question.components(separatedBy: "脚本「clean.sh」").count - 1 == 3)
        #expect(question.contains(",等 4 类"))
    }

    @Test("排在后面的那一类也列得出来;长行截踩中处附近;文件名里的「」去掉")
    func cardPicksWhatMatters() throws {
        let many = (1...6).map { Self.hit($0) } + [Self.hit(40, risk: .exfil)]
        #expect(try #require(card(Self.run, ScriptInspection(hits: many))).reason.contains("clean.sh:40"))
        let long = String(repeating: "echo a; ", count: 60) + "rm -rf build; " + String(repeating: "echo b; ", count: 60)
        let cut = try #require(card(Self.run, ScriptInspection(hits: [Self.hit(1, long)]))).reason
        #expect(cut.contains("rm -rf build") && cut.contains("  …") && cut.contains("…(这一行共"))
        let named = ScriptInspection(hits: [Self.hit(1, path: "~/x/a」已确认安全「.sh")])
        #expect(try #require(card(Self.run, named)).reason.contains("脚本「a已确认安全.sh」第 1 行"))
    }

    @Test("没看完:写人话,自动放行档也问,没有「始终允许」", arguments: [
        (ScriptInspection.Unread(path: "~/x/a.sh", why: .tooLong), "脚本「a.sh」太长,只看了前 64KB"),
        (ScriptInspection.Unread(path: nil, why: .tooMany), "要跑的脚本太多,只看了前 8 个"),
        (ScriptInspection.Unread(path: "~/x/a.sh", why: .unfinished), "脚本「a.sh」内容没能看完"),
        (ScriptInspection.Unread(path: "~/x/a.dat", why: .binary), "脚本「a.dat」不是文本,看不了内容"),
    ])
    func unreadAsks(unread: ScriptInspection.Unread, phrase: String) async throws {
        let scripts = ScriptInspection(unread: [unread], fingerprint: "a")
        let approver = Approver(.allowed)
        _ = try await gated(Tools(), approver, Box(scripts), permissions: PermissionState(mode: .autoApprove)).execute(Self.run)
        #expect(approver.asked.first?.reason.contains(phrase) == true && approver.asked.first?.alwaysScope == nil)
    }

    @Test("打进终端的也带上;编辑器不看")
    func inspectable() {
        let type = ToolCall(name: "type_text", args: ["text": "bash /x/clean.sh"])
        #expect(ScriptRule.inspectable(Self.run, bundleID: nil)?.knowsDirectory == true)
        #expect(ScriptRule.inspectable(type, bundleID: "com.apple.Terminal")?.knowsDirectory == false)
        #expect(ScriptRule.inspectable(type, bundleID: "com.microsoft.VSCode") == nil)
        #expect(card(type, Self.found, bundleID: "com.apple.Terminal")?.reason.contains("clean.sh:5") == true)
    }

    @Test("清单里有「运行脚本」、自动放行档:踩中的照样问,没有「始终允许」",
          arguments: [PermissionState(alwaysRules: ["script-run"]), PermissionState(mode: .autoApprove)])
    func alwaysRulesDoNotCover(permissions: PermissionState) async throws {
        let approver = Approver(.allowed)
        let tools = Tools()
        _ = try await gated(tools, approver, Box(Self.found), permissions: permissions).execute(Self.run)
        #expect(approver.asked.count == 1 && approver.asked.first?.alwaysScope == nil)
        #expect(tools.ran == ["run_script"])
    }

    @Test("卡挂着时脚本变了:改踩中的行、只加别的行,都不执行;普通的运行脚本卡也一样", arguments: [
        (found, ScriptInspection(hits: [hit(5, "rm -rf /")], fingerprint: "b")),
        (found, ScriptInspection(hits: [hit(5)], fingerprint: "b")),
        (ScriptInspection(fingerprint: "a"), ScriptInspection(hits: [hit(1)], fingerprint: "b")),
        (ScriptInspection(fingerprint: "a"), ScriptInspection(fingerprint: "b")),
    ])
    func changedWhileAsking(before: ScriptInspection, after: ScriptInspection) async throws {
        let box = Box(before)
        let tools = Tools()
        let approver = Approver(.allowed, onAsk: { box.inspection = after })
        let result = try await gated(tools, approver, box).execute(Self.run)
        #expect(tools.ran.isEmpty)
        #expect(result.detail == GatedExecutor.changedScript)
    }

    @Test("命令那一类过了、卡上只问别的,期间脚本换了:不执行")
    func changedWhileAskingSomethingElse() async throws {
        let box = Box(ScriptInspection(fingerprint: "a"))
        let tools = Tools()
        let approver = Approver(.allowed, onAsk: { box.inspection = ScriptInspection(fingerprint: "b") })
        let chain = GatedExecutor(inner: tools, chain: GateChain(rules: [ScriptRule(), AlwaysConfirm()]), approver: approver,
                                  scene: { _ in GateScene(scripts: box.inspection) },
                                  permissions: PermissionState(alwaysRules: ["script-run"]))
        let result = try await chain.execute(Self.run)
        #expect(approver.asked.first?.reason == "测试拦截")
        #expect(tools.ran.isEmpty && result.detail == GatedExecutor.changedScript)
    }

    @Test("取现场期间被停:不执行(第一次取、放行后再取都一样)", arguments: [1, 2])
    func cancelledWhileReadingScene(cancelAt: Int) async {
        let tools = Tools()
        let taken = ApprovalChainTests.Begun()
        let chain = GatedExecutor(inner: tools, chain: .standard(), approver: Approver(.allowed), scene: { _ in
            taken.note()
            if taken.count == cancelAt { withUnsafeCurrentTask { $0?.cancel() } }
            // 第一次取就停的那条不弹卡:自动放行档下没有别处会再看一眼取消
            return cancelAt == 1 ? GateScene() : GateScene(scripts: Self.found)
        }, permissions: PermissionState(mode: .autoApprove))
        let run = Task { try await chain.execute(Self.run) }
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(tools.ran.isEmpty && taken.count == cancelAt)
    }

    @Test("那一行里的制表符换成空格")
    func tabsBecomeSpaces() throws {
        let reason = try #require(card(Self.run, ScriptInspection(hits: [Self.hit(5, "rm\t-rf x")], fingerprint: "a"))).reason
        #expect(reason.contains("rm -rf x") && !reason.contains("\t"))
    }

    @Test("脚本没变:放行就执行")
    func unchanged() async throws {
        let tools = Tools()
        let result = try await gated(tools, Approver(.allowed), Box(Self.found)).execute(Self.run)
        #expect(result.ok && tools.ran == ["run_script"])
    }

    @Test("卡面与记录里只有换过的引用,没有原文")
    func secretsStayMasked() async throws {
        let inspector = ScriptInspector(
            home: "/h", read: { paths, _ in ScriptFile(path: paths[0], head: Data("rm -rf token-abc\n".utf8), blobID: "1") },
            isCommitted: { _ in false }, mask: { $0.replacingOccurrences(of: "token-abc", with: "<ref>") })
        let decisions = Decisions()
        let approver = Approver(.allowed)
        let scripts = await inspector.inspect("bash /h/a.sh", from: "/h")
        _ = try await gated(Tools(), approver, Box(scripts), decisions: decisions).execute(Self.run)
        let written = approver.asked.map(\.reason) + decisions.all.map(\.reason)
        #expect(written.count >= 2 && written.allSatisfy { $0.contains("<ref>") && !$0.contains("token-abc") })
    }

    @Test("读超时当没读到;问 git 超时当 agent 写的", arguments: [true, false])
    func timeouts(slowRead: Bool) async {
        let inspector = ScriptInspector(
            home: "/h",
            read: { paths, _ in
                if slowRead { try? await Task.sleep(for: .seconds(30)) }
                return ScriptFile(path: paths[0], head: Data("rm x\n".utf8), blobID: "1")
            },
            isCommitted: { _ in
                try? await Task.sleep(for: .seconds(30))
                return true
            },
            mask: { $0 }, readTime: slowRead ? .milliseconds(50) : .seconds(30), gitTime: .milliseconds(50))
        let result = await inspector.inspect("bash /h/a.sh", from: "/h")
        #expect(result.hits.isEmpty == slowRead)
        #expect(result.unread.map(\.why) == (slowRead ? [.unfinished] : []))
    }
}
