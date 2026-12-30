import Foundation
import Session
import TaskBoard

/// 一条待办与一件任务的交接(ADR-0056 第 9 条),由程序记在待办条目上,不靠模型转述。
/// 结局为空 = 还在办;完成的那条待办由协调器勾掉(`completedAt` 取卡上的结束时刻),失败与停止的标「没办成」。
/// 任务结束后可以再交,新关联整条替换旧的
struct TodoHandoff: Codable, Equatable, Sendable {
    var taskID: String
    var dispatchedAt: Date
    /// 结局(completed / failed / stopped);空 = 还在办
    var outcome: Outcome?
    /// 结局记下的时刻(取卡上的 `endedAt`;重放幂等)
    var settledAt: Date?

    enum Outcome: String, Codable, Sendable {
        case completed
        case failed
        case stopped

        /// 看板的列 → 结局;没结束的列不算
        init?(_ column: TaskColumn) {
            switch column {
            case .completed: self = .completed
            case .failed: self = .failed
            case .stopped: self = .stopped
            case .dispatched, .running, .awaitingApproval: return nil
            }
        }

        /// 「没办成」:失败与停止(停止也算没办成——任务是用户亲手停的,待办还开着只会让人白等)
        var isUnfinished: Bool { self != .completed }
    }

    /// 开着交接:有交接、结局为空(ADR-0056 第 12 条;「看板上那件没结束」由查的一方对着看板判)
    var isOpen: Bool { outcome == nil }
}

/// 「交给 Vela」的那句固定话(ADR-0056 第 8 条)与它的认法(第 9 条的句式兜底):
/// 面板代用户把它打进对话,主 Agent 当用户的话开一轮;模型忘了带 `todo_id` 时,dispatch 执行靠这句把编号补上。
/// 兜底只补编号不造编号:句式认不出就不记关联,任务照派
enum TodoHandoffSentence {
    /// 面板代说的那一句:「把待办 t5 交给 Vela 办:买牛奶」
    static func render(number: Int, title: String) -> String {
        "把待办 t\(number) 交给 Vela 办:\(title)"
    }

    /// 从一句话里认出编号:整句就是这个句式才认(面板发出的、或用户自己照着打的);认不出 nil
    static func number(in text: String) -> Int? {
        let head = "把待办 t"
        let tail = " 交给 Vela 办:"
        guard text.hasPrefix(head), let tailRange = text.range(of: tail) else { return nil }
        let digits = text[head.endIndex..<tailRange.lowerBound]
        guard !digits.isEmpty, digits.allSatisfy(\.isWholeNumber), let number = Int(digits), number > 0 else { return nil }
        let title = text[tailRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        return number
    }
}

/// 待办交接的协调器(ADR-0056 第 10、11 条):看板的卡完成 / 失败 / 停止 → 对得上号的待办由程序勾掉或标「没办成」,
/// 不经模型(结果那一轮没有用户的话,`todo_update` 会被来源判定回绝,所以自动勾必须在程序里)。
/// 照 `MemoryArchiver.follow(board)` 的做法:先订阅、再把已结束的卡扫一遍(启动重放),之后卡一结束当场结。
/// 只认卡上的 `todoNumber` 对得上待办**现在**的 `handoff.taskID`:旧任务、重派后的旧号不碰;
/// 条目已勾掉或已标过结局的跳过(先读后写),所以重放与重复通知都不产生副作用。
/// 收尾在对话里说一声(组装根接 `feed.addNotice`,一行、不多开一轮)
final class TodoHandoffCoordinator: Sendable {
    let store: any TodoStoring
    private let board: TaskLedger
    private let say: @Sendable (String) -> Void

    init(store: any TodoStoring, board: TaskLedger, say: @escaping @Sendable (String) -> Void) {
        self.store = store
        self.board = board
        self.say = say
    }

    /// 跟上看板;返回的观察 `cancel()` 即停
    func follow() -> CardObservation {
        let observation = board.observeCards { [self] card in settle(card) }
        for card in board.allCards where card.column.isFinished { settle(card) }
        return observation
    }

    /// 一张已结束的卡 → 结清它名下的待办。时刻取卡上的 `endedAt`(重放幂等);删除的那条不在账里,静默跳过
    /// (删是用户自己干的,对话里不再说;撤销放回时由 `settleAfterRestore` 补一次)
    func settle(_ card: TaskCard) {
        guard card.column.isFinished, card.todoNumber != nil,
              let outcome = TodoHandoff.Outcome(card.column) else { return }
        // 先读后写:要动的先挑出来;写的那一步对得上号才落(手动先勾的、已结过局的不动,第 10、11 条)
        let targets = store.read().items.filter { $0.handoff?.taskID == card.taskID && $0.handoff?.isOpen == true && !$0.isDone }
        guard !targets.isEmpty else { return }
        let ended = card.endedAt.map(Date.init(timeIntervalSince1970:)) ?? Date()
        do {
            _ = try store.modify { book in
                for target in targets {
                    guard let index = book.items.firstIndex(where: { $0.id == target.id }),
                          book.items[index].handoff?.taskID == card.taskID, book.items[index].handoff?.isOpen == true,
                          !book.items[index].isDone else { continue }
                    book.items[index].handoff?.outcome = outcome
                    book.items[index].handoff?.settledAt = ended
                    if outcome == .completed { book.items[index].completedAt = ended }
                }
            }
        } catch {
            DebugLog.write("待办交接没记上(卡 \(card.taskID)):\(error)") // 账没动,也不说「已勾掉」
            return
        }
        // 只对实际结清的念(评审建议 7):写完后重读,结局与时刻对上的才是这次动的
        let settled = store.read().items.filter {
            $0.handoff?.taskID == card.taskID && $0.handoff?.outcome == outcome && $0.handoff?.settledAt == ended
        }
        settled.forEach { say(Self.announcement(number: $0.number, title: $0.title, taskID: card.taskID, outcome: outcome)) }
    }

    /// 撤销放回之后的补收尾(第 7、11 条):放回的那条若有交接、看板上那件已结束,补一次勾掉或标「没办成」(规则同 `settle`)
    func settleAfterRestore(itemID: Int) {
        guard let item = store.read().items.first(where: { $0.id == itemID }),
              let taskID = item.handoff?.taskID,
              let card = board.card(taskID: taskID), card.column.isFinished else { return }
        settle(card)
    }

    /// 对话里那一句(第 10 条):完成与没办成各一个说法,两行各说各的事(任务结果那行照旧由主 Agent 转述)
    static func announcement(number: String, title: String, taskID: String, outcome: TodoHandoff.Outcome) -> String {
        switch outcome {
        case .completed:
            "待办 \(number)「\(title)」已随任务 \(taskID) 完成勾掉"
        case .failed, .stopped:
            "任务 \(taskID) 没办成,待办 \(number) 已标「没办成」"
        }
    }
}
