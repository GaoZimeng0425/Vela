import Foundation
import Testing
@testable import AgentCore

/// 绕路与快捷键(ADR-0025 第 9 节):同意一类不带出另一类,换个写法、换个按键照样问
@Suite("审批:绕路与快捷键", .timeLimit(.minutes(5)))
struct ApprovalSurfaceTests {
    typealias Tools = ApprovalChainTests.Tools
    typealias Approver = ApprovalChainTests.Approver

    private let notes = GateScene(bundleID: "com.apple.Notes", appName: "备忘录", appPID: 1)

    private func gated(_ tools: Tools, _ approver: Approver, scene: GateScene? = nil,
                       permissions: PermissionState? = nil) -> GatedExecutor {
        let scene = scene ?? notes
        return GatedExecutor(inner: tools, chain: .unsandboxed(), approver: approver, scene: { _ in scene },
                             permissions: permissions)
    }

    private func script(_ command: String) -> ToolCall { ToolCall(name: "run_script", args: ["command": command]) }

    private let onlyData = "osascript -e 'tell application \"Notes\" to get name of notes'"
    private let keystroke = "osascript -e 'tell application \"System Events\" to keystroke \"a\"'"

    @Test("同意过普通命令:osascript 与不带 -g 的 open 仍问")
    func plainConsentDoesNotCoverScriptsOrOpen() async throws {
        let tools = Tools()
        let approver = Approver(.always, .allowed, .allowed)
        let chain = gated(tools, approver, permissions: PermissionState())
        _ = try await chain.execute(script("ls"))
        _ = try await chain.execute(script("ls -la"))
        #expect(approver.asked.count == 1) // 同一类不再问
        _ = try await chain.execute(script(onlyData))
        _ = try await chain.execute(script("open notes.txt")) // `open -a` 另算看不清,这里只看前台
        #expect(approver.asked.count == 3)
        #expect(approver.asked[1].alwaysScope == "能操作别的应用的脚本")
        #expect(approver.asked[2].reason.contains("前台") && approver.asked[2].onceAlsoRemembers)
        _ = try await chain.execute(script("open -g notes.txt"))
        #expect(approver.asked.count == 3 && tools.ran.count == 5)
    }

    @Test("前台被拒后:界面脚本与 open 一起拦下,不弹卡")
    func foregroundDenialBlocksScripts() async throws {
        let tools = Tools()
        let approver = Approver(.denied)
        let chain = gated(tools, approver)
        _ = try await chain.execute(ToolCall(name: "press_key", args: ["key": "tab", "foreground": "true"]))
        #expect(try await chain.execute(script(keystroke)).effect == .refused)
        #expect(try await chain.execute(script("open -a Safari")).effect == .refused)
        #expect(approver.asked.count == 1 && tools.ran.isEmpty)
    }

    @Test("终端里打危险命令:打字那一步就问,普通的字不问")
    func dangerousTypingAsks() async throws {
        let tools = Tools()
        let approver = Approver(.denied)
        let chain = gated(tools, approver, scene: GateScene(bundleID: "com.apple.Terminal", appName: "终端"))
        _ = try await chain.execute(ToolCall(name: "type_text", args: ["text": "echo hi"]))
        #expect(approver.asked.isEmpty)
        await #expect(throws: GateDenied.self) {
            try await chain.execute(ToolCall(name: "type_text", args: ["text": "rm -rf build"]))
        }
        #expect(approver.asked.first?.reason.contains("rm -rf build") == true && tools.ran == ["type_text"])
    }

    @Test("访达与邮件的快捷键、聊天软件里打换行:问,卡上写做什么", arguments: [
        ("com.apple.finder", "访达", "press_key", "cmd+delete", "删除"),
        ("com.apple.finder", "访达", "press_key", "cmd+shift+delete", "删除"),
        ("com.apple.finder", "访达", "press_key", "cmd+alt+delete", "删除"),
        ("com.apple.mail", "邮件", "press_key", "cmd+shift+d", "发消息"),
        ("com.tencent.xinWeChat", "微信", "type_text", "好\n", "发消息"),
    ])
    func dangerShortcuts(bundleID: String, app: String, tool: String, value: String, verb: String) async throws {
        let tools = Tools()
        let approver = Approver(.denied)
        let chain = gated(tools, approver, scene: GateScene(bundleID: bundleID, appName: app))
        let call = ToolCall(name: tool, args: [tool == "press_key" ? "key" : "text": value])
        await #expect(throws: GateDenied.self) { try await chain.execute(call) }
        let card = try #require(approver.asked.first)
        #expect(card.reason.contains(app) && card.reason.contains(verb) && card.alwaysScope == nil)
        #expect(tools.ran.isEmpty)
    }

    @Test("同样的键在别的应用里不问;聊天软件 Shift+回车不问", arguments: [
        ("com.apple.Notes", "cmd+delete"), ("com.apple.Notes", "cmd+shift+d"), ("com.tencent.xinWeChat", "shift+enter"),
    ])
    func harmlessShortcuts(bundleID: String, key: String) async throws {
        let tools = Tools()
        let approver = Approver()
        let chain = gated(tools, approver, scene: GateScene(bundleID: bundleID, appName: "应用"))
        #expect(try await chain.execute(ToolCall(name: "press_key", args: ["key": key])).ok)
        #expect(approver.asked.isEmpty && tools.ran == ["press_key"])
    }

    @Test("清单里有「退出应用」也放不过 ⇧⌘Q:照样问注销", arguments: ["cmd+shift+q", "cmd+shift+alt+q"])
    func oldQuitKeyDoesNotCoverLogout(key: String) async throws {
        let tools = Tools()
        let approver = Approver(.denied)
        let chain = gated(tools, approver, permissions: PermissionState(alwaysRules: ["quit"]))
        #expect(try await chain.execute(ToolCall(name: "press_key", args: ["key": "cmd+q"])).ok)
        #expect(approver.asked.isEmpty)
        await #expect(throws: GateDenied.self) {
            try await chain.execute(ToolCall(name: "press_key", args: ["key": key]))
        }
        #expect(approver.asked.first?.reason.contains("注销") == true && tools.ran == ["press_key"])
    }
}
