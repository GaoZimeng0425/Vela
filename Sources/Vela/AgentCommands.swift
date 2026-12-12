import Foundation
import Session
import StatusSurface

/// 用户对 Agent 的几个操作(ADR-0024 4.4):Esc / 点按热键停止、菜单「重新开始对话」、对话窗口发文字,以及 Esc 什么时候占着。
/// 只碰会话协调器(收音)与主 Agent;在跑的任务不受影响(停任务在任务卡上)。
@MainActor
final class AgentCommands {
    private let coordinator: SessionCoordinator
    private let main: MainAgentRunner
    private let status: any StatusPresenting
    private let feed: ChatFeed
    private let entries: InputEntries
    /// 占用 / 释放 Esc(组装根接 `SessionEscape.setActive`)
    private let setEscape: @MainActor (Bool) -> Void
    /// 把焦点还给原来在用的应用;返回前台是否已不是 Vela
    private let returnFocus: @MainActor () async -> Bool
    /// 停止之后等多久还没收尾就先放掉 Esc
    private let stuckTimeout: Duration

    init(coordinator: SessionCoordinator, main: MainAgentRunner, status: any StatusPresenting, feed: ChatFeed,
         entries: InputEntries, setEscape: @escaping @MainActor (Bool) -> Void,
         returnFocus: @escaping @MainActor () async -> Bool, stuckTimeout: Duration = .seconds(2)) {
        self.coordinator = coordinator
        self.main = main
        self.status = status
        self.feed = feed
        self.entries = entries
        self.setEscape = setEscape
        self.returnFocus = returnFocus
        self.stuckTimeout = stuckTimeout
    }

    /// Esc 占着的条件:有收音会话在进行,或主 Agent 这一轮在回应用户的话。
    /// 任务结果、Webhook、定时开的转述轮不占——用户没在等它,Esc 留给前台应用
    var claimsEscape: Bool { coordinator.isActive || main.isAnsweringPerson }

    /// 忙闲一变就重算一次 Esc 占不占
    func refreshEscape() {
        setEscape(claimsEscape)
    }

    /// Esc / 点按热键:收音中的会话作废,主 Agent 停当前这一轮、清空两格;不碰任务。
    /// 兜底:过了 `stuckTimeout` 同一场收音还没收尾,或主 Agent 停了之后同一次运行还在跑(某步不响应取消),
    /// 先释放 Esc,不让它在全系统失灵
    func interruptAll() {
        let sessionsAtInterrupt = coordinator.sessionCount
        let runsAtInterrupt = main.startedRunCount
        coordinator.interrupt()
        main.stop()
        Task { @MainActor [weak self, stuckTimeout] in
            try? await Task.sleep(for: stuckTimeout)
            guard let self else { return }
            let mainStuck = main.isRunning && main.startedRunCount == runsAtInterrupt
            if coordinator.isStuck(since: sessionsAtInterrupt) || mainStuck { setEscape(false) }
        }
    }

    /// 菜单「重新开始对话」(4.3 第 7 条):主 Agent 的账归档、另起一本;在跑时不做,提示先停止
    func startOver() async {
        switch await main.startOver() {
        case .done:
            break  // 消息列表里已有「已重新开始」的提示,浮窗不再闪一下
        case .busy:
            status.show(.error("正在进行中:先按 Esc 停下来,再重新开始"))
        case .notSaved:
            status.show(.error("没能写入会话记录,没有重新开始"))
        }
    }

    /// 对话窗口发来的文字(4.4 / 4.10 第 2 条):轮到它时先把焦点还给原来在用的应用(Agent 的点击、按键发往前台,
    /// 窗口占着前台会落进窗口自己),再作为一条 input.typed 事件交给主 Agent——在跑就插队,否则开一轮。
    /// 切焦点排在入口的同一条队尾上,连发几句不会乱序。切不回去(原应用已退、系统不批准)照发,只提示。
    func sendTyped(_ text: String) {
        let shown = text.count > 20 ? String(text.prefix(20)) + "…" : text  // 提示里只引开头
        entries.typed(text) { [weak self] in
            guard let self, !(await returnFocus()) else { return }
            feed.addNotice("没能切回原来的应用:「\(shown)」照常发出,前台仍是对话窗口")
        }
    }
}
