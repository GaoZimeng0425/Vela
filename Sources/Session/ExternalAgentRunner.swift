import ACPClient
import AgentCore
import Foundation
import SessionCore

/// 外部编码 agent 的运行器(ADR-0072):一次 run 起一个子进程、经 Agent Client Protocol 跑一轮,记进 Vela 自己的会话。
/// 循环、模型、工具都是它的;任务池、任务卡、放行、捎话与停止是 Vela 的
@MainActor
public final class ExternalAgentRunner: WorkerRunning {
    /// 可执行文件的完整路径与给它的环境变量;找不到为 nil
    public typealias Locate = @Sendable (_ command: String) async -> (path: String, environment: [String: String])?

    public let profile: AgentProfile
    private let command: ExternalAgentCommand
    private let approvals: TaskCardApprover
    private let permissions: PermissionState
    private let sessions: AgentSessions
    private let version: String
    private let locate: Locate
    private var open: [String: ExternalAgentRun] = [:]

    public init(profile: AgentProfile, command: ExternalAgentCommand, approvals: TaskCardApprover, permissions: PermissionState,
                sessions: AgentSessions, version: String, locate: @escaping Locate) {
        self.profile = profile
        self.command = command
        self.approvals = approvals
        self.permissions = permissions
        self.sessions = sessions
        self.version = version
        self.locate = locate
    }

    public var conversations: ConversationBook { permissions.conversations }

    public func steer(taskID: String, _ message: UserMessage) -> Bool { open[taskID]?.steer(message) ?? false }

    public func canResume(_ sessionID: String, taskID: String) async -> Bool {
        await sessions.canReopen(sessionID, taskID: taskID)
    }

    public func run(_ task: WorkerTask, notices: [UserMessage],
                    progress: @escaping @MainActor (WorkerTaskProgress) -> Void) async -> WorkerTaskResult {
        let session: SessionLog
        do {
            session = try await sessions.openTask(task, profile: profile.id, model: profile.id)
        } catch {
            DebugLog.write("任务 \(task.taskID) 第 \(task.round) 轮的会话开不了:\(error)")
            let detail = task.resumes == nil ? "没能新建这次运行的会话" : "原来的会话打不开:\(error)"
            return WorkerTaskResult(outcome: .failed(.error, detail: detail), journalID: task.resumes,
                                    noticesRead: 0, noticesUnread: notices.count)
        }
        let run = ExternalAgentRun(task: task, agent: command.name, session: session, sessions: sessions, approvals: approvals,
                                   permissions: permissions, progress: progress)
        open[task.taskID] = run
        defer { open[task.taskID] = nil }
        progress(.started(journalID: session.id))
        let outcome = await run.drive(notices: notices) { [self] folder in try await launch(in: folder) }
        let result = WorkerTaskResult(outcome: outcome, journalID: session.id, noticesRead: run.noticesRead,
                                      noticesUnread: run.queue.count, unread: run.queue)
        AgentSessions.note(.taskRunEnd, WorkerAgentRunner.runEnd(result, unread: run.queue), in: session)
        await sessions.retire(session)
        return result
    }

    private func launch(in folder: URL) async throws -> (launch: ACPLaunch, version: String) {
        guard let found = await locate(command.command) else {
            throw ACPError("没找到 \(command.command),装好再试:\(command.install)")
        }
        return (ACPLaunch(command: found.path, arguments: command.arguments, environment: found.environment, folder: folder), version)
    }

    /// 派活时写的目录 → 真实路径;写得不对为 nil
    public nonisolated static func folder(_ text: String) -> URL? {
        let path = (text as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        return URL(fileURLWithPath: SandboxFolders.canonicalPath(of: path), isDirectory: true)
    }
}
