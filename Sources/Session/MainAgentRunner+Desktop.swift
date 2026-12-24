import AgentCore
import Foundation
import SessionCore

/// 主 Agent 动手的那一半:每一轮与屏幕的关系、动作目标、后台命令、执行器链——与干活 Agent 一次运行用的是同一套
/// (`DesktopAccess.swift`),这里只是按「一轮」接上
extension MainAgentRunner {
    func beginScreen(for profile: AgentProfile) async -> ScreenSession {
        let screen = ScreenSession(holder: .init(id: profile.id, label: "主 Agent"), occupancy: desktop.occupancy,
                                   observation: profile.observesScreen, context: desktop.context)
        turnScreen = screen
        await screen.begin(claiming: profile.usesScreen)
        return screen
    }

    /// 这一轮结束(正常、出错、被停都走到):占着的屏幕放掉
    func endScreen(_ screen: ScreenSession) {
        screen.end()
        turnScreen = nil
    }

    func sensors(for profile: AgentProfile, screen: ScreenSession) -> (any Sensing)? {
        guard profile.observesScreen != .never else { return nil }
        return desktop.sensors.map { OnDemandSensor(inner: $0, screen: screen) }
    }

    /// 在这一轮的任务局部值里跑:动作目标、后台命令(这一轮结束就终止)
    func scoped(_ profile: AgentProfile, _ body: () async throws -> LoopOutcome) async throws -> LoopOutcome {
        let result: Result<LoopOutcome, any Error> = await withRunScope(
            observesScreen: profile.observesScreen != .never, backgroundScripts: backgroundScripts) {
                do {
                    return .success(try await body())
                } catch {
                    return .failure(error)
                }
            }
        return try result.get()
    }

    /// 放行挂在主 Agent 名下,裁决记进这场对话。对话窗口上的权限档(ADR-0025、ADR-0037 第 6 条):只读规划是收紧,
    /// 哪种来源开的轮都算;自动放行与「始终允许」是放宽,只给开头全是用户的话的轮。一句用户的话都没有的轮
    /// (任务结果、Webhook、定时)不弹卡:等放行最长半小时,这期间用户说的话读不到、屏幕也占着,要放行的当场拒掉
    func executorChain(for profile: AgentProfile, tools: any ToolExecuting, screen: ScreenSession, session: SessionLog,
                       authority: TurnAuthority) -> any ToolExecuting {
        agentExecutorChain(tools: tools, desktop: desktop, screen: screen, observesScreen: profile.observesScreen != .never,
                           gate: authority == .background ? NoApprovalWaitGate(inner: gate) : gate,
                           approver: approvals?.approver(for: profile.id) ?? DenyApproval(),
                           planning: permissions, permissions: authority == .person ? permissions : nil, session: session)
    }
}

/// 这一轮开头的输入是谁的:决定权限档放不放宽、要放行的动作等不等人
enum TurnAuthority: Equatable {
    /// 全是用户的话
    case person
    /// 用户的话与事件掺在一起:照样弹卡问,但事件借不到放宽的档
    case mixed
    /// 一句用户的话都没有
    case background

    /// 认不出有哪些输入的按最严的算
    init(_ sources: [ChatFeed.Source]) {
        if !sources.isEmpty, sources.allSatisfy(\.isPerson) {
            self = .person
        } else {
            self = sources.contains(where: \.isPerson) ? .mixed : .background
        }
    }
}

/// 没有用户的话的轮用的规则表:要放行的改成当场拒掉,以失败结果回喂(不弹卡、这一轮照常往下走)
struct NoApprovalWaitGate: GateKeeping {
    let inner: any GateKeeping

    static let refusal = "这一轮不是用户当面要的,没有执行;要放行的动作派给干活 Agent 做。"

    func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict {
        let verdict = inner.verdict(for: call, frontmostBundleID: frontmostBundleID)
        if case .confirm = verdict { return .reject(reason: Self.refusal) }
        return verdict
    }
}
