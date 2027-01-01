import AgentCore
import AppKit
import SwiftUI
import Testing
import TestWaits
@testable import Session
@testable import StatusSurface
@testable import Vela

/// 设置「界面预览」页:在用的组件都在、点了没有真实效果、页首能换外观、看不见时停下动画。
/// 看与点都照读屏和鼠标的样子来(ChatWindowApprovalProbe 里的那几个道具),窗口全透明地排在最后面
@MainActor
@Suite("Preview 界面预览页", .serialized, .windowTurn, .timeLimit(.minutes(5)))
struct PreviewSettingsTests {
    static let sections = ["听写中", "思考中", "待放行", "几件一起等放行", "等你选", "播报中", "出错",
                           "消息气泡", "消息里的附件", "工具步骤", "工具组", "工具卡", "任务卡", "审批卡", "问卡", "输入框", "命令弹窗", "权限档下拉单",
                           "任务小窗", "对话小卡", "指点工具栏",
                           "插件页·空的", "插件页·仓库与状态", "插件页·窄", "插件弹窗·头一次打开", "插件弹窗·平时", "添加仓库弹窗"]

    /// 里面有按钮、能点的行的那几节
    static let sectionsWithButtons = ["待放行", "等你选", "工具组", "工具卡", "任务卡", "审批卡", "输入框", "命令弹窗", "权限档下拉单", "任务小窗", "指点工具栏"]

    /// 遮挡状态由测试说了算的窗
    private final class StagedWindow: NSWindow {
        var isSeen = false {
            didSet { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self) }
        }

        override var occlusionState: NSWindow.OcclusionState { isSeen ? .visible : [] }
    }

    /// 开一扇装着整页的窗(高到不用滚),等样例的放行都挂上
    private func withPage(height: CGFloat = 10400, _ body: @MainActor (StagedWindow, PreviewSamples) async throws -> Void) async throws {
        _ = NSApplication.shared
        let samples = PreviewSamples()
        let window = StagedWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: PreviewSettingsPage(samples: samples))
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.close() }
        try await ChatWindowApprovalProbe.reading {
            #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) {
                window.contentView?.layoutSubtreeIfNeeded()
                return samples.approvals.waitingCount == 2
            })
            try await body(window, samples)
        }
    }

    private func sampleFrames(in window: NSWindow) -> [(title: String, frame: CGRect)] {
        ChatWindowApprovalProbe.items(in: window).compactMap { item in
            item.text.hasSuffix("的样例") ? (String(item.text.dropLast(3)), item.frame) : nil
        }
    }

    @Test("在用的组件每种一份;读屏只念是什么,念不到里面的按钮")
    func showsEveryComponentOnce() async throws {
        try await withPage { window, _ in
            #expect(sampleFrames(in: window).map(\.title) == Self.sections)
            let texts = ChatWindowApprovalProbe.items(in: window).map(\.text)
            for button in ["放行", "拒绝", "始终允许", "发送", "权限档", "给 Vela 发消息"] { #expect(!texts.contains(button), "\(button)") }
        }
    }

    @Test("样例不触发读屏播报:待放行、出错都摆在页上,一句也不念;同一个记录器听得到真的播报")
    func samplesAreNotAnnounced() async throws {
        @MainActor final class Heard { var lines: [String] = [] }
        let heard = Heard()
        try await ScreenReader.$post.withValue({ text, _ in heard.lines.append(text) }) {
            try await withPage { window, _ in
                window.isSeen = true
                window.contentView?.layoutSubtreeIfNeeded()
                #expect(Set(sampleFrames(in: window).map(\.title)).isSuperset(of: ["待放行", "几件一起等放行", "出错", "审批卡"]))
                #expect(heard.lines.isEmpty)
                ScreenReader.announce("出错:断了")
                #expect(heard.lines == ["出错:断了"])
            }
        }
    }

    @Test("把样例从头到尾点一遍、按一遍回车空格 Esc:不放行、不发送、不收音、不改设置、不抢焦点")
    func clicksHaveNoEffect() async throws {
        try await withPage { window, samples in
            let draft = samples.input.draft
            var pinToggles = 0 // 数变了几次:点到偶数次会拨回原样,只看结果看不出来
            let watch = samples.taskPanel.objectWillChange.sink { _ in pinToggles += 1 }
            defer { watch.cancel() }
            // 审批卡刚挂上的那一小段本来就不接点击:等它过了再点,不然点不出问题
            let settled = ContinuousClock.now + ApprovalCoverTiming.clickGrace * 3
            #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) {
                window.contentView?.layoutSubtreeIfNeeded() // 排过版卡才真的挂上,那一小段从那时算起
                return ContinuousClock.now >= settled
            })
            var clicks = 0
            for section in Self.sectionsWithButtons {
                // 每节开点前重新取位置:前面的样例真被点开了,后面的会往下挪
                window.contentView?.layoutSubtreeIfNeeded()
                let frame = try #require(sampleFrames(in: window).first { $0.title == section }).frame
                // 步子比最小的按钮(20 点)小一点,一个都漏不掉;每行让一次主线程,别的测试也要用
                for y in stride(from: frame.minY + 24, to: frame.maxY - 20, by: 19) {
                    await Task.yield()
                    for x in stride(from: frame.minX + 30, to: frame.maxX - 26, by: 26) {
                        ChatWindowApprovalProbe.click(.init(text: "", frame: CGRect(x: x, y: y, width: 0, height: 0), isEnabled: true), in: window)
                        clicks += 1
                    }
                }
            }
            #expect(clicks > 1000)
            for (code, characters) in [(UInt16(36), "\r"), (49, " "), (53, "\u{1B}")] {
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                          context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                                          isARepeat: false, keyCode: code))
                #expect(!window.performKeyEquivalent(with: event), "键 \(code) 被样例截走了")
            }
            window.contentView?.layoutSubtreeIfNeeded()
            #expect(samples.approvals.waitingCount == 2)
            #expect(samples.voice.phase == .idle)
            #expect(samples.permissions.mode == .standard)
            #expect(samples.input.draft == draft)
            #expect(pinToggles == 0)
            #expect(samples.pointing.loaded == .selector) // 样例装填的是选择器(2026-12-29 起替换图钉,ADR-0050)
            #expect(samples.commandMenu.state.isOpen)
            #expect(!(window.firstResponder is NSTextView))
        }
    }

    @Test("样例接的设置只读不写:真被拨动了也不进用户的设置")
    func samplesNeverWriteDefaults() {
        let before = UserDefaults.standard.object(forKey: TaskPanelSettings.pinnedKey) as? Bool
        PreviewSamples().taskPanel.togglePin()
        #expect(UserDefaults.standard.object(forKey: TaskPanelSettings.pinnedKey) as? Bool == before)
    }

    @Test("样例对话里消息带时间;工具步骤的三种结局都有,写的是动作名,不是工具的内部名")
    func conversationCoversToolOutcomes() {
        let conversation = PreviewSamples().conversation
        #expect(conversation.map { $0.time != nil } == [true, false, false, false, true])
        let kinds = conversation.map(\.kind)
        #expect(kinds.count == 5)
        guard case .user(_, .voice)? = kinds.first, case .assistant? = kinds.last else { return #expect(Bool(false), "\(kinds)") }
        let steps = kinds.compactMap(ActivityText.init(tool:))
        #expect(steps.map(\.phase) == [.done, .failed, .running])
        #expect(steps.map(\.action) == ["已翻记录", "停止任务失败", "正在改记忆"])
        #expect(steps.allSatisfy { !$0.spoken(expanded: nil).contains("_") })
        #expect(PreviewSamples.runningTask.steps.allSatisfy { ToolActivity.action(of: $0.tool) != ToolActivity.otherAction })
    }

    @Test("任务小窗的样例与真的一样:每一步都点得开,不是停用的灰字(真任务一开工就有会话记录)")
    func taskWindowStepsLookLive() async throws {
        _ = NSApplication.shared
        let (samples, task) = (PreviewSamples(), PreviewSamples.runningTask)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TaskFloatingWindow(title: "样例", hint: nil, settings: samples.taskPanel, feed: samples.tasks,
                                                                        taskID: task.taskID, actions: samples.taskActions) { _ in })
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.close() }
        await ChatWindowApprovalProbe.reading {
            for step in task.steps {
                let line = ActivityText(step: step)
                #expect(await TestWaits.untilOnMain {
                    window.contentView?.layoutSubtreeIfNeeded()
                    return ChatWindowApprovalProbe.items(in: window).contains { $0.text == line.spoken(expanded: false) && $0.isEnabled }
                }, "\(line.action) \(line.detail)")
            }
        }
    }

    @Test("页首能换外观:默认跟随系统,选深色、浅色时样例跟着变,窗口本身不变")
    func switchesAppearance() async throws {
        try await withPage(height: 700) { window, _ in
            window.appearance = NSAppearance(named: .aqua)
            let picker = try #require(segmentedControl(in: window.contentView))
            #expect((0..<picker.segmentCount).map { picker.label(forSegment: $0) } == ["跟随系统", "浅色", "深色"])
            #expect(picker.selectedSegment == 0)
            let content = try #require(window.contentView)
            let first = try #require(sampleFrames(in: window).first).frame
            let corner = CGRect(x: first.minX + 12, y: first.midY - 10, width: 24, height: 20) // 底板的左边,没有浮窗压着
            @MainActor func ground() throws -> Double { try OffscreenInk(content, in: corner).background.luminance }
            @MainActor func select(_ index: Int) {
                picker.selectedSegment = index
                picker.sendAction(picker.action, to: picker.target)
            }
            #expect(try ground() > 0.4)
            select(2)
            #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) { (try? ground()).map { $0 < 0.1 } == true })
            #expect(window.effectiveAppearance.name == .aqua)
            select(1)
            #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) { (try? ground()).map { $0 > 0.4 } == true })
        }
    }

    private func segmentedControl(in view: NSView?) -> NSSegmentedControl? {
        guard let view else { return nil }
        return view as? NSSegmentedControl ?? view.subviews.lazy.compactMap { segmentedControl(in: $0) }.first
    }

    @Test("窗口被完全盖住、关掉时循环动画停下,露出来接着动;切走这一页样例全部放掉")
    func stopsWhenOutOfSight() async throws {
        weak var released: PreviewSamples?
        try await withPage(height: 700) { window, samples in
            released = samples
            #expect(!samples.isOnScreen)
            window.isSeen = true
            #expect(samples.isOnScreen)
            window.isSeen = false
            #expect(!samples.isOnScreen)
            window.contentView = NSView() // 切到别的页:这一页的视图整棵撤掉
        }
        #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) { released == nil })
    }
}
