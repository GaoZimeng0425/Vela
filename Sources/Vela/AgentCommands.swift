import Foundation
import RemoteBridge
import Session
import StatusSurface

/// 停止与 Esc(ADR-0024 4.4):Esc / 点按热键停止、Esc 什么时候占着,菜单「重新开始对话」与对话窗口的 /compact(在跑时都要先停)。
/// 对话窗口发文字在入口那边(`InputEntries.sendTyped`)。
/// 只碰会话协调器(收音)与主 Agent;在跑的任务不受影响(停任务在任务卡上)。
@MainActor
final class AgentCommands {
    private let coordinator: SessionCoordinator
    private let main: MainAgentRunner
    private let status: any StatusPresenting
    /// 占用 / 释放 Esc(组装根接 `SessionEscape.setActive`)
    private let setEscape: @MainActor (Bool) -> Void
    /// 停止之后等多久还没收尾就先放掉 Esc
    private let stuckTimeout: Duration
    /// 额外的占用条件(组装根接:对话窗口的指点胶囊开着,ADR-0049 第二轮真机反馈);
    /// 开关各叫一声 `refreshEscape`(胶囊那头经 `onCapsuleChanged` 来)
    var extraEscClaim: (@MainActor () -> Bool)?
    /// Esc 按下的接管(组装根接,与上面的条件同源):返回 true = 这一按已经被接管
    /// (对话窗口的胶囊开着 → 关胶囊回到对话窗口),不再往下走。
    /// 只有全局 Esc 这一条路问它(带副作用:关胶囊、回窗口);停止钮、手机 Stop、Agent 键点按
    /// 走 `interruptAll`,不经这里——点按 = 停,用户要的是停 Agent,不能被劫持成关胶囊
    var escapeIntercept: (@MainActor () -> Bool)?
    /// 对话窗口在不在最前(组装根接线;没接按在);变了要叫 `refreshEscape`
    var isChatInFront: @MainActor () -> Bool = { true }

    init(coordinator: SessionCoordinator, main: MainAgentRunner, status: any StatusPresenting,
         setEscape: @escaping @MainActor (Bool) -> Void, stuckTimeout: Duration = .seconds(2)) {
        self.coordinator = coordinator
        self.main = main
        self.status = status
        self.setEscape = setEscape
        self.stuckTimeout = stuckTimeout
        // 手动压缩只由这里发起,忙闲由这里接:不经组装根
        main.onCompactingChanged = { [weak self] _ in self?.refreshEscape() }
        main.onTurnSpeaksChanged = { [weak self] in self?.refreshEscape() }
    }

    /// Esc 占着的条件:有收音会话在进行,或主 Agent 这一轮在回应用户的话,或手动压缩在进行(用户在等它,Esc 取消),
    /// 或对话窗口的指点胶囊开着(那一按 = 关胶囊回到对话窗口,见 `escapeIntercept`)。
    /// 任务结果、Webhook、定时开的转述轮不占——用户没在等它,Esc 留给前台应用
    /// 打字、手机起的那一轮与手动压缩,只在对话窗口在最前时占:人在别的应用里,那边按的 Esc 不是要停它。语音那一轮没有窗口可看,照占
    var claimsEscape: Bool {
        coordinator.isActive || (main.isAnsweringPerson && (main.turnSpeaks || isChatInFront()))
            || (main.isCompacting && isChatInFront()) || (extraEscClaim?() ?? false)
    }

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
        let compactingAtInterrupt = main.isCompacting
        coordinator.interrupt()
        main.stop()
        Task { @MainActor [weak self, stuckTimeout] in
            try? await Task.sleep(for: stuckTimeout)
            guard let self else { return }
            // 手动压缩取消后还没收尾(摘要请求不响应取消)同样算卡住
            let mainStuck = (main.isRunning && main.startedRunCount == runsAtInterrupt) || (compactingAtInterrupt && main.isCompacting)
            if coordinator.isStuck(since: sessionsAtInterrupt) || mainStuck { setEscape(false) }
        }
    }

    /// 全局 Esc 按下走这里(只有这一条路;停止钮、手机 Stop、Agent 键点按照常 `interruptAll`,不经这里):
    /// 胶囊开着 → 已被接管(`escapeIntercept` 关胶囊回窗口),不打断;装填着指点工具 → 先卸下、不打断
    /// (ADR-0019「Esc → 卸下」);都不占 → 打断(ADR-0024 4.4)
    func escapePressed(unloadArmed: @MainActor () -> Bool) {
        guard escapeIntercept?() != true else { return }
        guard unloadArmed() != true else { return }
        interruptAll()
    }

    /// 菜单「重新开始对话」(4.3 第 7 条):主 Agent 的账归档、另起一本;在跑时不做,提示先停止
    func startOver() async {
        switch await main.startOver() {
        case .done:
            break // 消息列表里已有「已重新开始」的提示,浮窗不再闪一下
        case .busy:
            status.show(.error("正在进行中:先按 Esc 停下来,再重新开始"))
        case .notSaved:
            status.show(.error("没能写入会话记录,没有重新开始"))
        }
    }

    /// 对话窗口 /compact:把当前这场对话手动压一次(ADR-0033 第 11.3 节:事件追加进日志,不再有「没存下」这一分支,
    /// 写不进盘按出错提示);在跑时不做,提示先停止。成功与没东西可压是一句告知(念出式样、随后淡出),其余按错误提示。
    /// 三句告知的文案与手机回复共用(RemoteCompactText),一句话只写一处
    func compact() async {
        switch await main.compact() {
        case .done:
            notify(RemoteCompactText.done)
        case .nothingToCompact:
            notify(RemoteCompactText.nothingToCompact)
        case .busy:
            status.show(.error("正在进行中:先按 Esc 停下来,再压缩"))
        case .failed(let why):
            status.show(.error("没能压缩:\(why)"))
        case .cancelled:
            notify(RemoteCompactText.cancelled)
        }
    }

    /// /resume 的候选:能切回的旧对话(后台读盘)
    func resumableConversations() async -> [ResumableConversation] {
        await main.resumableConversations()
    }

    /// /resume 选中一条(ADR-0032):切回那段旧对话;在跑时不做,提示先停止。切回成功的提示在对话列表里(「已切回 … 的对话」)
    func resume(_ id: String) async {
        switch await main.resume(id) {
        case .done:
            break
        case .busy:
            status.show(.error("正在进行中,稍后再试"))
        case .notFound:
            status.show(.error("找不到这段旧对话"))
        case .notSaved:
            status.show(.error("没能写入会话记录,没有切回"))
        }
    }

    /// 「从这里另开一条对话」(ADR-0059 第四批):在那一轮之后分叉出一场新的并切过去。成了、没写进盘的提示都在对话列表里;
    /// 在跑时不做,提示先停止
    func fork(afterReply seq: Int) async {
        switch await main.forkDialogue(afterReply: seq) {
        case .done, .notSaved:
            break
        case .busy:
            status.show(.error("正在进行中,稍后再试"))
        case .notFound:
            status.show(.error("找不到这一轮,没有另开"))
        }
    }

    /// 一句告知:显示后转 idle,淡出期间保留文案
    private func notify(_ text: String) {
        status.show(.speaking(text: text))
        status.show(.idle)
    }
}
