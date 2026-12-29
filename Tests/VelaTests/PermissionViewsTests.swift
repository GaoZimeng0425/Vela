import AgentCore
import AppKit
import SwiftUI
import Testing
import TestWaits
import Transcriber
@testable import Session
@testable import Vela

/// 新界面件的冒烟测试(ADR-0025):真 SwiftUI 布局一遍,不崩、量得出尺寸,该随内容变化的地方确实变了。
/// 不比具体像素(字体与系统版本会变),只比「有没有」「谁比谁大」。
@MainActor
@Suite("权限档界面", .windowTurn, .timeLimit(.minutes(3)))
struct PermissionViewsTests {
    /// 真布局一遍,返回理想尺寸。给了 `width` 就按这个宽度摆(自己会撑满的视图要用它),否则量自然尺寸
    private func size<V: View>(_ view: V, width: CGFloat? = nil) -> CGSize {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark).frame(width: width))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    @Test("对话窗口输入框下方的权限档菜单:三档都画得出来,档名长的更宽")
    func menuRendersAllModes() {
        var widths: [PermissionMode: CGFloat] = [:]
        for mode in PermissionMode.allCases {
            let state = PermissionState()
            state.setMode(mode)
            let options = PermissionOptions(state: state) // 建的时候就读到这一档
            let size = size(PermissionOptionsMenu(options: options, isOpen: .constant(false))) // 自然尺寸:不套固定宽度的框
            #expect(size.height > 8, "\(mode.rawValue):\(size)")
            widths[mode] = size.width
        }
        #expect(widths[.standard, default: 0] > 20)
        #expect(widths[.autoApprove, default: 0] > widths[.standard, default: 0])
        #expect(widths[.readOnly, default: 0] > widths[.standard, default: 0])
    }

    @Test("任务面板里任务卡的放行条:40 行的命令封顶在块里滚,和 20 行一样高")
    func approvalBarCapsLongCommand() async {
        func height(lines: Int) async -> CGFloat {
            let approvals = TaskCardApprover()
            let command = (1...lines).map { "echo 第 \($0) 行" }.joined(separator: "\n")
            let asking = Task { await approvals.approver(for: "t-1").approve(reason: "执行命令?\n\(command)", alwaysRule: nil) }
            guard await TestWaits.first(of: approvals.$pending, where: { !$0.isEmpty }, within: ChatWindowApprovalProbe.patience) != nil else { return 0 }
            let feed = ChatFeed()
            feed.updateTask(.init(taskID: "t-1", kind: "desktop", instruction: "整理下载目录", stage: .awaitingApproval))
            let actions = ChatTaskActions(approvals: approvals, stop: nil, stepDetail: { _, _ in nil })
            let height = size(TaskCardRow(taskID: "t-1", entry: feed.tasks["t-1"], actions: actions), width: 384).height
            _ = approvals.answer(requestID: approvals.pending[0].requestID, decision: .denied, from: .mac)
            _ = await asking.value
            return height
        }
        let two = await height(lines: 2)
        let twenty = await height(lines: 20)
        let forty = await height(lines: 40)
        #expect(twenty > two + 100)
        #expect(forty == twenty)
    }

    @Test("输入卡片那一排的控件等高:权限档选择器、话筒与发送的组合按钮、审批卡上的语音按钮")
    func composerControlsShareHeight() {
        let options = PermissionOptions(state: PermissionState())
        let coordinator = SessionCoordinator(dictation: AgentAssemblyTests.HoldingDictation(),
                                             agent: AgentAssemblyTests.HoldingDictation())
        let voice = ChatVoiceInput(transcriber: AgentAssemblyTests.Transcriber(""), coordinator: coordinator,
                                   onText: { _ in }, onError: { _ in })
        // 选择器开着、发送按钮点不了时也是这个高
        let select = size(PermissionOptionsMenu(options: options, isOpen: .constant(false))).height
        let selectOpen = size(PermissionOptionsMenu(options: options, isOpen: .constant(true))).height
        let mic = size(VoiceInputButton(voice: voice)).height
        let send = size(ComposerVoiceSendButton(voice: voice, canSend: true, sendHint: "发送") {}).height
        let sendDisabled = size(ComposerVoiceSendButton(voice: voice, canSend: false, sendHint: "发送") {}).height
        // 录音中:组合按钮换成整粒的停止按钮,审批卡上是圆的一粒,高都不变(DESIGN.md「录音时的光」)
        let recording = SampleVoiceInput(phase: .recording)
        let micRecording = size(VoiceInputButton(voice: recording)).height
        let sendRecording = size(ComposerVoiceSendButton(voice: recording, canSend: true, sendHint: "发送") {}).height
        for height in [select, selectOpen, mic, micRecording, send, sendDisabled, sendRecording] {
            #expect(height == ChatStyle.controlHeight, "\(height)")
        }
    }

    @Test("对话窗口输入框下方的权限档菜单:换了档,胶囊上的档名跟着换")
    func menuFollowsModeChanges() async throws {
        let state = PermissionState()
        let options = PermissionOptions(state: state)
        let signal = ChangeSignal()
        signal.watch(options.$mode)
        let standard = size(PermissionOptionsMenu(options: options, isOpen: .constant(false))).width
        options.select(.autoApprove)
        try await signal.until { options.mode == .autoApprove }
        let auto = size(PermissionOptionsMenu(options: options, isOpen: .constant(false))).width
        #expect(auto > standard)
    }

    @Test("任务卡上的审批条:能「始终允许」的规则多一行范围说明和第三个按钮,卡片更高")
    func approvalBarGrowsWithAlwaysOption() async throws {
        let approvals = TaskCardApprover()
        let signal = ChangeSignal()
        signal.watch(approvals.$pending)
        let actions = ChatTaskActions(approvals: approvals, stop: nil, stepDetail: { _, _ in nil })

        func measure(alwaysRule: AlwaysRule?) async throws -> CGFloat {
            let waiting = Task { await approvals.approver(for: "t1").approve(reason: "执行命令?\ngit status -s", alwaysRule: alwaysRule) }
            try await signal.until { approvals.pending.count == 1 }
            let height = size(TaskCardRow(taskID: "t1", entry: nil, actions: actions), width: 400).height
            answerApproval(approvals, taskID: "t1", approved: false)
            #expect(await TestWaits.value(waiting, within: ChatWindowApprovalProbe.patience) == .denied)
            return height
        }

        let plain = try await measure(alwaysRule: nil)
        let withAlways = try await measure(alwaysRule: AlwaysRule(key: "script", scope: "普通命令"))
        #expect(plain > 20)
        #expect(withAlways > plain)
    }

    @Test("任务卡上的审批条:长命令完整折行显示,不被截成两行")
    func approvalBarShowsWholeCommand() async throws {
        let approvals = TaskCardApprover()
        let signal = ChangeSignal()
        signal.watch(approvals.$pending)
        let actions = ChatTaskActions(approvals: approvals, stop: nil, stepDetail: { _, _ in nil })

        // 按对话窗口里的实宽量:窗口 440,消息列表两侧各留 18
        func height(reason: String) async throws -> CGFloat {
            let waiting = Task { await approvals.approver(for: "t1").approve(reason: reason, alwaysRule: nil) }
            try await signal.until { approvals.pending.count == 1 }
            let height = size(TaskCardRow(taskID: "t1", entry: nil, actions: actions), width: 404).height
            answerApproval(approvals, taskID: "t1", approved: false)
            #expect(await TestWaits.value(waiting, within: ChatWindowApprovalProbe.patience) == .denied)
            return height
        }

        let short = try await height(reason: "执行命令?\ngit status -s")
        let long = try await height(reason: "执行命令?\n" + String(repeating: "find ~/Downloads -type f ", count: 10))
        // 长命令在这个宽度下折成五行,比一行多出四行;截成两行的话两者一样高
        #expect(long > short + 40)
    }

    @Test("任务卡上的审批条:范围说明整句显示,不挤在按钮旁边截成两行")
    func approvalBarShowsWholeScope() async throws {
        let approvals = TaskCardApprover()
        let signal = ChangeSignal()
        signal.watch(approvals.$pending)
        let actions = ChatTaskActions(approvals: approvals, stop: nil, stepDetail: { _, _ in nil })
        let reason = "执行命令?\ngit status -s"

        func height(scope: String) async throws -> CGFloat {
            let rule = AlwaysRule(key: "script", scope: scope)
            let waiting = Task { await approvals.approver(for: "t1").approve(reason: reason, alwaysRule: rule) }
            try await signal.until { approvals.pending.count == 1 }
            let height = size(TaskCardRow(taskID: "t1", entry: nil, actions: actions), width: 404).height
            answerApproval(approvals, taskID: "t1", approved: false)
            #expect(await TestWaits.value(waiting, within: ChatWindowApprovalProbe.patience) == .denied)
            return height
        }

        // 长范围取规则表允许的最长一档(对象名上限 80 字):在卡上折成三行,比一行多出两行
        let short = try await height(scope: "普通命令")
        let long = try await height(scope: "快捷指令「" + String(repeating: "每天早上整理下载目录并归档", count: 6) + "」")
        #expect(long > short + 15)
    }
}

/// 按任务号找到挂着的请求、按编号答(ADR-0036 第 3.5 节;这件任务没挂着就什么都不做)
@MainActor
private func answerApproval(_ approvals: TaskCardApprover, taskID: String, approved: Bool) {
    guard let card = approvals.pending.first(where: { $0.taskID == taskID }) else { return }
    approvals.answer(requestID: card.requestID, decision: approved ? .allowed : .denied, from: .mac)
}
