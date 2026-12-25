import AgentCore
import Foundation
import SessionCore

/// 主 Agent 动手的那一半:每一轮与屏幕的关系、动作目标、后台命令、执行器链——与干活 Agent 一次运行用的是同一套
/// (`DesktopAccess.swift`),这里只是按「一轮」接上
extension MainAgentRunner {
    func beginScreen(for profile: AgentProfile) async -> ScreenSession {
        let screen = ScreenSession(holder: .init(id: profile.id, label: ForegroundEvent.mainAgent), occupancy: desktop.occupancy,
                                   observation: profile.observesScreen, context: desktop.context,
                                   onForeground: desktop.onForeground)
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

    /// 放行挂在主 Agent 名下,裁决记进这场对话。权限档与「始终允许」清单跟着 Agent 走,哪种来源开的轮都一样算
    /// (ADR-0025、ADR-0037 第 6 条;2026-12-24 用户定)
    func executorChain(for profile: AgentProfile, tools: any ToolExecuting, screen: ScreenSession,
                       session: SessionLog) -> any ToolExecuting {
        let approver = approvals?.approver(for: profile.id, yields: { [weak self] in self?.hasUnreadUserWords ?? false })
        return agentExecutorChain(tools: tools, desktop: desktop, screen: screen, observesScreen: profile.observesScreen != .never,
                                  approver: approver ?? DenyApproval(), permissions: permissions,
                                  conversation: permissions?.conversations.current ?? ConversationApprovals(), session: session)
    }
}
