import AgentCore
import AppKit
import SessionCore
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 对话窗口上屏留影(见 WindowSnapshot;给了 VELA_CHAT_SHOTS 才跑):输入卡片、两种下拉单、审批卡
@MainActor
@Suite("对话窗口上屏留影", .enabled(if: WindowSnapshot.directory != nil), .serialized, .windowTurn, .timeLimit(.minutes(3)))
struct ChatWindowSnapshotTests {
    enum Scene: String, CaseIterable { case draft, empty, command, permission, smallCommand, smallPermission }

    /// 审批卡盖着输入卡片:短命令、40 行的命令、两件一起等、正在录音、窗口缩到最小
    enum ApprovalScene: String, CaseIterable { case approvalShort, approvalLong, approvalTwo, approvalRecording, approvalSmall }

    private static let normal = NSSize(width: 440, height: 580)
    private static let smallest = NSSize(width: 360, height: 360)
    private static let draft = "周报先别发,等我看完第二条"
    private static let longCommand = (1...40).map { "mv ~/Downloads/截图-\($0).png ~/Pictures/十一月/" }.joined(separator: "\n")

    @Test("留影", arguments: ["white", "black"], Scene.allCases)
    func shoot(behind: String, scene: Scene) async throws {
        let small = scene == .smallCommand || scene == .smallPermission
        try await stage(behind: behind, name: scene.rawValue, size: small ? Self.smallest : Self.normal,
                        draft: scene == .empty ? "" : Self.draft) { controller, _ in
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
        let voice = ChatWindowFixture.makeVoice()
        try await approvalStage(behind: behind, name: scene.rawValue, size: scene == .approvalSmall ? Self.smallest : Self.normal,
                                voice: voice) { ask, _ in
            switch scene {
            case .approvalShort:
                await ask("t1", "执行命令?\ngit status -s", "普通命令")
            case .approvalLong, .approvalSmall:
                await ask("t1", "执行命令?\n" + Self.longCommand, "普通命令")
            case .approvalTwo:
                await ask(AgentProfile.mainID, "调用 MCP 工具「pulse / create_note」?同一件任务里高危,每次都问\n参数:{\"title\":\"周报\"}", nil)
                await ask("t1", "执行命令?\ngit status -s", "普通命令")
            case .approvalRecording:
                voice.toggle()
                await ask("t1", "执行命令?\ngit status -s", "普通命令")
            }
        }
        if voice.phase == .recording { voice.toggle() }
    }

    /// 列表停在上面,输入卡片上方浮着「回到最新」:深浅两种外观
    @Test("回到最新留影", arguments: ["white", "black"], [true, false])
    func shootLatest(behind: String, dark: Bool) async throws {
        try await stage(behind: behind, name: "latest", size: Self.normal, draft: Self.draft, dark: dark) { _, _ in }
    }

    /// 顶栏的容量条与底排:平时有字、平时没字、录音中、模型的下拉单,深浅两种外观;另加最窄与宽的各一张
    enum ComposerScene: String, CaseIterable { case typed, blank, recording, menu }

    @Test("顶栏与底排留影", arguments: ComposerScene.allCases, [true, false])
    func shootComposer(scene: ComposerScene, dark: Bool) async throws {
        try await composerShot(scene, dark: dark, size: Self.normal, name: scene.rawValue)
    }

    @Test("最窄与宽的窗口留影", arguments: [360, 756] as [CGFloat])
    func shootComposerWidths(width: CGFloat) async throws {
        try await composerShot(.typed, dark: true, size: NSSize(width: width, height: 580), name: "\(Int(width))")
    }

    private func composerShot(_ scene: ComposerScene, dark: Bool, size: NSSize, name: String) async throws {
        // 有字的那张占用约 20%,没字的那张约 2%
        let used = scene == .blank ? 24_000 : 200_000
        let usage = SessionCore.TokenUsage(inputTokens: used, outputTokens: 500, cacheReadTokens: used * 22 / 25)
        let info = ComposerModelInfo()
        info.update(ChatWindowComposerRowTests.config)
        let voice = ChatWindowFixture.makeVoice()
        try await stage(behind: dark ? "black" : "white", name: "composer-\(name)", size: size,
                        draft: scene == .blank ? "" : Self.draft, voice: voice, dark: dark, usage: usage, modelInfo: info) { _, window in
            switch scene {
            case .typed, .blank: break
            case .recording: voice.toggle()
            case .menu:
                try await ChatWindowApprovalProbe.reading {
                    ChatWindowApprovalProbe.click(try #require(ChatWindowApprovalProbe.items(in: window).first { $0.text == "模型" }), in: window)
                }
            }
        }
        if voice.phase == .recording { voice.toggle() }
    }

    /// 最小的窗口里卡长到顶,卡头与问的话正好压在顶栏过渡的位置上;同一张卡在高窗口里离过渡远远的,拿它当完整的比
    @Test("审批卡长到窗口顶:压在顶栏过渡的位置上,卡里的字不糊、不淡", arguments: ["white", "black"])
    func cardAtTheTopStaysSharp(behind: String) async throws {
        let atTop = try await cardText(behind: behind, name: "approvalTop", size: Self.smallest)
        let below = try await cardText(behind: behind, name: "approvalTopInTallWindow", size: NSSize(width: 360, height: 700))
        #expect(atTop.top < 30 && below.top > 120, "\(atTop) \(below)") // 过渡占窗口顶上 0–90
        #expect(abs(atTop.steepness - below.steepness) < 0.05, "\(atTop) \(below)")
        #expect(abs(atTop.brightest - below.brightest) < 0.03, "\(atTop) \(below)")
    }

    /// 卡头与问的话那几行字。`top`:最上面一行离窗口顶多远;`steepness`:笔画的边有多陡(左右相邻两个像素最大的亮度差,
    /// 占这一行最亮与最暗之差的几成,各行取平均)——糊了就变缓,与卡底透上来的明暗无关;`brightest`:字有多白
    private struct CardText {
        let top: CGFloat
        let steepness: Double
        let brightest: Double
    }

    private func cardText(behind: String, name: String, size: NSSize) async throws -> CardText {
        var blockTop: CGFloat = 0
        let picture = try await approvalStage(behind: behind, name: name, size: size) { ask, window in
            await ask("t1", "调用 MCP 工具「company-knowledge-base / create_or_update_page」?同一件任务里高危,每次都问\n参数:" + Self.longCommand,
                      "MCP 工具「company-knowledge-base / create_or_update_page」")
            #expect(await TestWaits.untilOnMain {
                let list = self.list(in: window)
                let block = ChatWindowFixture.scrollViews(in: window).first { $0.view !== list && !($0.view.documentView is NSTextView) }
                blockTop = block?.frame.minY ?? 0
                return blockTop > 0
            })
        }
        // 命令块往上:问的话三行,再往上是卡头。卡头左边的徽标有自己的底色,从它右边起量
        let top = blockTop - 80
        let rows = try stride(from: top, to: blockTop - 6, by: 0.5).map { try WindowSnapshot.light(of: picture, row: $0, columns: 90..<330) }
        let steepness: [Double] = rows.compactMap { light in
            guard let low = light.min(), let high = light.max(), high - low > 0.3 else { return nil } // 两行字之间的空当
            return (zip(light, light.dropFirst()).map { abs($0 - $1) }.max() ?? 0) / (high - low)
        }
        #expect(steepness.count > 60)
        return CardText(top: top, steepness: steepness.reduce(0, +) / Double(max(1, steepness.count)), brightest: rows.joined().max() ?? 0)
    }

    // MARK: - 台子

    /// 搭好台子,`act` 里用给的那个函数问放行(任务号、理由、「始终允许」的范围),等它挂出来
    @discardableResult
    private func approvalStage(behind: String, name: String, size: NSSize, voice: ChatVoiceInput? = nil,
                               act: @MainActor ((String, String, String?) async -> Void, NSWindow) async throws -> Void) async throws -> NSBitmapImageRep {
        let approvals = TaskCardApprover()
        var asking: [Task<Approval, Never>] = []
        defer { asking.forEach { $0.cancel() } }
        return try await stage(behind: behind, name: name, size: size, draft: Self.draft, approvals: approvals, voice: voice) { _, window in
            try await act({ taskID, reason, scope in
                let count = approvals.pending.count
                let rule = scope.map { AlwaysRule(key: "script", scope: $0) }
                asking.append(Task { await approvals.approver(for: taskID).approve(reason: reason, alwaysRule: rule) })
                _ = await TestWaits.untilOnMain { approvals.pending.count > count }
            }, window)
        }
    }

    /// 搭好台子:一段对话,列表停在中段(顶栏与输入卡片底下都压着消息);`act` 摆出要拍的样子,画好了拍下来
    @discardableResult
    private func stage(behind: String, name: String, size: NSSize, draft: String, approvals: TaskCardApprover? = nil, voice: ChatVoiceInput? = nil,
                       dark: Bool = true, usage: SessionCore.TokenUsage? = nil, modelInfo: ComposerModelInfo? = nil,
                       act: @MainActor (ChatWindowController, NSWindow) async throws -> Void) async throws -> NSBitmapImageRep {
        let feed = try ChatWindowFixture.conversation(rounds: 16, usage: usage)
        feed.updateTask(.init(taskID: "t1", kind: "desktop", instruction: "把下载目录里上个月的截图按日期分进文件夹,重名的先别动", stage: .awaitingApproval))
        let actions = ChatTaskActions(approvals: approvals, stop: nil, stepDetail: { _, _ in nil })
        return try await ChatWindowFixture.withWindow(feed: feed, size: size, permissions: PermissionOptions(state: PermissionState()), voice: voice,
                                                      taskActions: actions, modelInfo: modelInfo) { controller, window in
            defer { controller.composerMenu.close() }
            return try await WindowSnapshot.shoot(window, behind: behind, as: name, dark: dark) {
                controller.input.draft = draft
                let list = try #require(list(in: window))
                // 等它先停到底,再过了窗口刚摆好的那一会儿(那时列表动了不算用户翻的,又会跟回底)
                let quiet = ContinuousClock.now + ChatScrollFollow.settlingAfter * 2
                _ = await TestWaits.untilOnMain {
                    let seen = list.contentView.bounds
                    return ContinuousClock.now > quiet && seen.minY > 100
                        && seen.maxY >= (list.documentView?.frame.height ?? 0) + list.contentInsets.bottom - 1
                }
                await WindowSnapshot.wheel(list, upTo: list.contentView.bounds.minY - 230)
                try await act(controller, window)
            }
        }
    }

    private func list(in window: NSWindow) -> NSScrollView? {
        ChatWindowFixture.scrollViews(in: window).max { $0.frame.height < $1.frame.height }?.view
    }
}
