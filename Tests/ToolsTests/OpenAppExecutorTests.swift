import Foundation
import Testing
@testable import Tools

/// @Sendable 闭包里记录调用的收件箱(Swift 6 不许闭包捕获 var)。
private final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ item: String) { lock.withLock { items.append(item) } }
    var all: [String] { lock.withLock { items } }
    var count: Int { lock.withLock { items.count } }
    var isEmpty: Bool { lock.withLock { items.isEmpty } }
}

@Suite("OpenAppExecutor")
struct OpenAppExecutorTests {
    @Test("合法动作:调用 opener 并成功")
    func executes() async {
        let opened = Inbox()
        let executor = OpenAppExecutor { name in
            opened.append(name)
            return true
        }
        let result = await executor.execute(AgentAction(tool: "open_app", args: ["name": " 微信 "]))
        #expect(result.ok)
        #expect(opened.all == ["微信"])  // 名字 trim 后传入
    }

    @Test("opener 失败 = 找不到应用")
    func launchFailure() async {
        let executor = OpenAppExecutor { _ in false }
        let result = await executor.execute(AgentAction(tool: "open_app", args: ["name": "不存在的东西"]))
        #expect(!result.ok)
        #expect(result.detail.contains("找不到"))
    }

    @Test("防御:目录外工具/空名/路径分隔符一律拒绝且不碰 opener")
    func rejects() async {
        let touched = Inbox()
        let executor = OpenAppExecutor { _ in
            touched.append("x")
            return true
        }
        let bad: [AgentAction] = [
            AgentAction(tool: "rm_rf", args: ["name": "x"]),          // 幻觉工具
            AgentAction(tool: "open_app", args: [:]),                  // 缺参
            AgentAction(tool: "open_app", args: ["name": "  "]),       // 空白名
            AgentAction(tool: "open_app", args: ["name": "/bin/sh"]),  // 路径分隔符
        ]
        for action in bad {
            let result = await executor.execute(action)
            #expect(!result.ok)
        }
        #expect(touched.isEmpty)
    }

    @Test("目录单一事实源:known 与 description 一致")
    func catalogConsistency() {
        #expect(ToolCatalog.known.contains("open_app"))
        #expect(ToolCatalog.description.contains("open_app"))
    }

    @Test("应用名解析:本地化显示名/文件名,大小写不敏感")
    func resolvesLocalizedNames() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vela-apps-\(UUID().uuidString)")
        let wechat = root.appendingPathComponent("WeChat.app")
        try FileManager.default.createDirectory(
            at: wechat.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>\
        <key>CFBundleName</key><string>WeChat</string></dict></plist>
        """
        try plist.write(to: wechat.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
        // 中文名走 zh_CN.lproj/InfoPlist.strings(与系统 App 同构)
        let lproj = wechat.appendingPathComponent("Contents/Resources/zh_CN.lproj")
        try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
        let strings = """
        <?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>\
        <key>CFBundleDisplayName</key><string>微信</string></dict></plist>
        """
        try strings.write(to: lproj.appendingPathComponent("InfoPlist.strings"), atomically: true, encoding: .utf8)

        #expect(OpenAppExecutor.resolveAppPath(named: "微信", roots: [root])?.hasSuffix("/WeChat.app") == true)
        #expect(OpenAppExecutor.resolveAppPath(named: "wechat", roots: [root])?.hasSuffix("/WeChat.app") == true)  // 文件名大小写不敏感
        #expect(OpenAppExecutor.resolveAppPath(named: "不存在", roots: [root]) == nil)
    }
}
