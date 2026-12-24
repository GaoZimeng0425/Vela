import Session
import TaskBoard

/// 给旧任务的步骤补内容。2026-12-23 以前的进度事件只记了工具名与「退出码 0」,没有说明;会话记录里有当时的真实命令。
/// 卡露出来时才去读,后台读、一份一份来;同一份会话记录只读一次并留着(读不出也算读过,不重试)。
/// 只在显示时补:不回写事件库,不改会话记录。Mac 的卡(`TaskFeedBridge`)与手机的卡(`PhoneTaskSource`)用同一份
@MainActor
final class TaskStepBackfill {
    /// 一份会话记录里每次调用补什么(调用 id →)
    typealias Fills = [String: TaskStepFill]

    /// 读一份会话记录(`AgentSessions.taskStepFills`),在后台跑;读不出为空
    private let read: @Sendable (String) async -> Fills
    /// 读过的,按会话记录 id
    private var fills: [String: Fills] = [:]
    private var asked: Set<String> = []
    private var queue: [String] = []
    private var reading: Task<Void, Never>?

    /// 补好了一份(会话记录 id)
    var onFilled: (@MainActor (String) -> Void)?
    /// 排着的都读完了。手机一变就要对一遍全部的卡,攒到这时候说一次
    var onDrained: (@MainActor () -> Void)?

    init(read: @escaping @Sendable (String) async -> Fills) {
        self.read = read
    }

    isolated deinit { reading?.cancel() }

    /// 这张卡要用:有步骤没说明、又找得到会话记录的,排上去读
    func request(_ card: TaskCard) {
        guard let journalID = card.journalID, card.steps.contains(where: Self.lacksDetail), asked.insert(journalID).inserted else { return }
        queue.append(journalID)
        guard reading == nil else { return }
        reading = Task { [weak self, read] in
            while let next = self?.next() {
                let found = await read(next)
                self?.finish(next, found)
            }
        }
    }

    /// 这张卡补得上什么;还没读、读不出、不用补的为空
    func fills(for card: TaskCard) -> Fills { card.journalID.flatMap { fills[$0] } ?? [:] }

    /// 早先的进度:没有说明,有调用 id 可查
    nonisolated static func lacksDetail(_ step: TaskStep) -> Bool { step.callID != nil && (step.detail ?? "").isEmpty }

    private func next() -> String? {
        guard !queue.isEmpty else {
            reading = nil
            onDrained?()
            return nil
        }
        return queue.removeFirst()
    }

    private func finish(_ journalID: String, _ found: Fills) {
        fills[journalID] = found
        if !found.isEmpty { onFilled?(journalID) }
    }
}
