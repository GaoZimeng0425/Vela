import EventCore
import Session
import SessionCore

/// 谁派了谁、还在路上的是什么(ADR-0044)。只在内存里:重启后在途的任务一律补失败,家谱不用接回来
struct WorkerDelegations {
    /// 子任务 → 派活方;主 Agent 派的不记
    var parents: [String: String] = [:]
    var children: [String: [String]] = [:]
    /// 派活事件发出了、还没送到干活 Agent 节点的
    var unarrived: Set<String> = []
    var unarrivedKinds: [String: String] = [:]
    /// 派活方捎给下级、还没送到的话(下级做完了的,送到了才会再开一轮)
    var noticesInTransit: [String: Int] = [:]
    /// 别的任务(同级、隔代、下级)捎给它、还没送到的话:只在停止时算数
    var peerNoticesInTransit: [String: Int] = [:]
    /// 发给某个派活方、还没送到的结果与「没送到」
    var resultsInTransit: [String: Int] = [:]
    /// 问插件问出去、还没回话的动作号(ADR-0045):回来之前不交结果
    var questions: [String: Set<String>] = [:]
    /// 交给派活方、它可能还没读到的结果(消息 id → 原事件):它收场了就把没读的往上交
    var delivered: [String: [String: (event: SourceEvent, emit: EmitHandle)]] = [:]
    /// 每件任务这一轮身上的停止记号;开新一轮时整条丢掉,不用到处记着清
    var marks: [String: RoundMarks] = [:]
    /// 每件任务发过几次一模一样的派活、捎话(按整件任务累计)
    var repeats: [String: [String: Int]] = [:]
    /// 每条链(根事件序号)派了几件
    var chains: [Int: Int] = [:]
    /// 停止事件序号 → 它让下面停了几件;回「没送到」时带上(停止当场没赶上、收尾时才回的也照样带)
    var stoppedBelow: [Int: Int] = [:]

    mutating func adopt(_ child: String, kind: String, by parent: String) {
        parents[child] = parent
        children[parent, default: []].append(child)
        unarrived.insert(child)
        unarrivedKinds[child] = kind
    }

    mutating func disown(_ child: String) {
        unarrived.remove(child)
        unarrivedKinds[child] = nil
        if let parent = parents.removeValue(forKey: child) { children[parent]?.removeAll { $0 == child } }
    }

    /// 沿派活链最上面那件(主 Agent 派的)
    func topmost(of taskID: String) -> String {
        var current = taskID
        while let next = parents[current] { current = next }
        return current
    }

    func isDescendant(_ taskID: String, of ancestor: String) -> Bool {
        var current = parents[taskID]
        while let next = current {
            if next == ancestor { return true }
            current = parents[next]
        }
        return false
    }
}

/// 一件任务这一轮身上的停止记号
struct RoundMarks {
    /// 直接派活方自己停的:那份「已停止」不用再告诉它
    var stoppedByParent = false
    /// 随上级连带停的、当时还没收场:它的结果不叫醒任何人
    var cascaded = false
    /// 随整棵一起停过:发给它的结果不再往上交
    var cascadeStopped = false
    /// 派活事件还没送到就被停了:值 = 是不是用户在卡上点的
    var stoppedBeforeArrival: Bool?
}

/// 结果事件写给哪件任务。`to` / `toKind` 是程序写的编号;读不出就当没写,归主 Agent——不能两边都不认
struct ResultAddress: Equatable {
    let taskID: String
    let kind: String

    init?(_ body: JSON) {
        guard case .object(let object) = body, case .string(let taskID)? = object["to"], case .string(let kind)? = object["toKind"],
              TaskDispatchReceipt.isWellFormedTaskID(taskID), TaskDispatchReceipt.isWellFormedTaskID(kind) else { return nil }
        self.taskID = taskID
        self.kind = kind
    }
}

/// 说完了、派出去的还没回来:让出并发位和屏幕,会话留着,结果到了接着这一轮
struct SuspendedTask {
    let task: WorkerTask
    let dispatch: EmitHandle
    /// 它最后一次交回的结果:下级全都无声收场时就交这一份
    let result: WorkerTaskResult
}

extension WorkerTask {
    /// 同一轮接着做:任务号、轮次不变,打开原来那场会话
    func continuing(in sessionID: String?) -> WorkerTask {
        WorkerTask(taskID: taskID, kind: kind, instruction: instruction, material: material,
                   triggerSeq: triggerSeq, rootSeq: rootSeq, round: round, resumes: sessionID, folder: folder)
    }
}
