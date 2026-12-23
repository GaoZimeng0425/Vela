import AgentCore
import AppKit
import ScreenCaptureKit
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 对话窗口上屏留影:玻璃离屏画出来是黑的,看不出效果,得真的开窗。背后垫一扇自己的底窗(白 / 黑),只截本进程自己的窗口,
/// 走系统给本进程自截的入口(`SCShareableContent.currentProcess`),不要录屏权限。
/// 平时不跑:给了环境变量 VELA_CHAT_SHOTS(存图的目录)才开窗,窗口在屏幕右下角闪几秒、不抢焦点
@MainActor
@Suite("对话窗口上屏留影", .enabled(if: ProcessInfo.processInfo.environment["VELA_CHAT_SHOTS"] != nil), .serialized,
       .timeLimit(.minutes(2)))
struct ChatWindowSnapshotTests {
    enum Scene: String, CaseIterable { case draft, empty, command, permission, smallCommand, smallPermission }

    /// 审批卡盖着输入卡片:短命令、40 行的命令、两件一起等、窗口缩到最小
    enum ApprovalScene: String, CaseIterable { case approvalShort, approvalLong, approvalTwo, approvalSmall }

    private static let normal = NSSize(width: 440, height: 580)
    private static let smallest = NSSize(width: 360, height: 360)

    @Test("留影", arguments: ["white", "black"], Scene.allCases)
    func shoot(behind: String, scene: Scene) async throws {
        let small = scene == .smallCommand || scene == .smallPermission
        try await stage(behind: behind, name: scene.rawValue, size: small ? Self.smallest : Self.normal,
                        draft: scene == .empty ? "" : "周报先别发,等我看完第二条") { controller in
            switch scene {
            case .command, .smallCommand:
                let probe = NSTextView()
                probe.string = "/"
                probe.setSelectedRange(NSRange(location: 1, length: 0))
                controller.composerMenu.textChanged(in: probe)
            case .permission, .smallPermission:
                controller.composerMenu.openPermissionMenu?()
            case .draft, .empty:
                break
            }
        }
    }

    @Test("审批卡留影", arguments: ["white", "black"], ApprovalScene.allCases)
    func shootApproval(behind: String, scene: ApprovalScene) async throws {
        let approvals = TaskCardApprover()
        var asking: [Task<Approval, Never>] = []
        defer { asking.forEach { $0.cancel() } }
        func ask(_ taskID: String, _ reason: String, scope: String?) async {
            let count = approvals.pending.count
            let rule = scope.map { AlwaysRule(key: "run-script:k", scope: $0) }
            asking.append(Task { await approvals.approver(for: taskID).approve(reason: reason, alwaysRule: rule) })
            _ = await TestWaits.untilOnMain { approvals.pending.count > count }
        }
        try await stage(behind: behind, name: scene.rawValue, size: scene == .approvalSmall ? Self.smallest : Self.normal,
                        draft: "周报先别发,等我看完第二条", approvals: approvals) { _ in
            let long = (1...40).map { "mv ~/Downloads/截图-\($0).png ~/Pictures/十一月/" }.joined(separator: "\n")
            switch scene {
            case .approvalShort:
                await ask("t1", "执行命令?\ngit status -s", scope: "命令头「git status」")
            case .approvalLong, .approvalSmall:
                await ask("t1", "执行命令?\n" + long, scope: "命令头「mv」")
            case .approvalTwo:
                await ask(AgentProfile.mainID, "调用 MCP 工具「pulse / create_note」?同一件任务里这个工具只问一次\n参数:{\"title\":\"周报\"}", scope: nil)
                await ask("t1", "执行命令?\ngit status -s", scope: "命令头「git status」")
            }
        }
    }

    /// 搭好台子:一段对话、背后垫一扇底窗、列表停在中段;`act` 摆出要拍的样子,等画好了拍下来
    private func stage(behind: String, name: String, size: NSSize, draft: String, approvals: TaskCardApprover? = nil,
                       act: @MainActor (ChatWindowController) async throws -> Void) async throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["VELA_CHAT_SHOTS"]))
        let feed = try ChatWindowFixture.conversation(rounds: 16)
        feed.updateTask(.init(taskID: "t1", kind: "desktop", instruction: "把下载目录里上个月的截图按日期分进文件夹,重名的先别动", stage: .awaitingApproval))
        let actions = ChatTaskActions(approvals: approvals, stop: nil, stepDetail: { _, _ in nil })
        try await ChatWindowFixture.withWindow(feed: feed, size: size, permissions: PermissionOptions(state: PermissionState()),
                                               taskActions: actions) { controller, window in
            let screen = try #require(NSScreen.main)
            let area = NSRect(x: screen.visibleFrame.maxX - size.width - 80, y: screen.visibleFrame.minY + 10,
                              width: size.width + 60, height: size.height + 60)
            let back = NSWindow(contentRect: area, styleMask: [.borderless], backing: .buffered, defer: false)
            back.isReleasedWhenClosed = false
            back.backgroundColor = behind == "white" ? .white : .black
            defer { back.close() }
            window.setFrameOrigin(NSPoint(x: area.minX + 30, y: area.minY + 30))
            back.orderFrontRegardless()
            window.orderFrontRegardless()
            controller.input.draft = draft
            // 列表停在中段:顶栏与输入卡片底下都压着消息
            _ = await TestWaits.untilOnMain { self.list(in: window).map { $0.contentView.bounds.minY > 100 } ?? false }
            await scrollUp(try #require(list(in: window)))
            try await act(controller)
            defer { controller.composerMenu.close() }
            try await Task.sleep(for: .seconds(1)) // 玻璃与过渡画好:窗口服务那一侧没有信号可等
            let tag = ProcessInfo.processInfo.environment["VELA_CHAT_SHOTS_TAG"] ?? "now"
            try await capture([back, window], area: area, on: screen,
                              to: directory.appendingPathComponent("\(tag)-\(name)-\(behind).png"))
        }
    }

    /// 往上滚两百来点。滚轮事件直接交给列表(不发给系统),按「用户自己滚的」算,列表不会又跟回底
    private func scrollUp(_ list: NSScrollView) async {
        let start = list.contentView.bounds.minY
        _ = await TestWaits.untilOnMain(every: .milliseconds(16)) {
            guard list.contentView.bounds.minY > start - 230 else { return true }
            if let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 30, wheel2: 0, wheel3: 0),
               let event = NSEvent(cgEvent: wheel) {
                list.scrollWheel(with: event)
            }
            return false
        }
    }

    private func list(in window: NSWindow) -> NSScrollView? {
        ChatWindowFixture.scrollViews(in: window).max { $0.frame.height < $1.frame.height }?.view
    }

    private func capture(_ windows: [NSWindow], area: NSRect, on screen: NSScreen, to file: URL) async throws {
        let content = try await SCShareableContent.currentProcess
        let ids = Set(windows.map { CGWindowID($0.windowNumber) })
        let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        let display = try #require(content.displays.first { $0.displayID == displayID })
        let filter = SCContentFilter(display: display, including: content.windows.filter { ids.contains($0.windowID) })
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: area.minX - screen.frame.minX, y: screen.frame.maxY - area.maxY,
                                   width: area.width, height: area.height)
        config.width = Int(area.width * 2)
        config.height = Int(area.height * 2)
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png.write(to: file)
        #expect(content.windows.filter { ids.contains($0.windowID) }.count == windows.count)
    }
}
