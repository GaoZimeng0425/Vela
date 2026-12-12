import Foundation

/// 收件口里的一条输入(ADR-0024 4.4):`id` 是事件 id——进格时的旁注与被读走后的条目按它对上;
/// `text` 是被读走时入账成 user 条目的原文(已渲染好,与开场那句同一种写法)。
public struct InboxMessage: Sendable, Equatable, Codable {
    public let id: String
    public let text: String

    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }
}

/// 收件口的两格(ADR-0023 第 9 节第 3 条的命名):`steer` 插队、`followUp` 排队。
public enum InboxSlot: String, Sendable, Equatable, Codable {
    case steer
    case followUp = "follow-up"
}

/// 一次运行的收件口(ADR-0024 4.4):运行中来的新输入不打断,进这里等着被读。
///
/// - 插队格:用户的话;下一个步边界由循环一次全收(`AgentLoop` 调 `takeSteer`)。
/// - 排队格:其余输入;这一轮做完由运行器取一条开一轮(`takeNextTurn`)。
/// - 两格都先来后到。收件口关上之后(运行收尾或被手动停止)不再收,`steer` / `followUp` 返回 false,
///   调用方据此直接开新的运行(「agent 空闲时来的输入不进格」)。
///
/// 生产者(主线程上的输入入口)与消费者(循环所在的任务)不同线程,所以用锁;锁只出现在同步方法里。
public final class AgentInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = true
    private var steerSlot: [InboxMessage] = []
    private var followUpSlot: [InboxMessage] = []

    public init() {}

    /// 插队:放进插队格;收件口已关返回 false(没收下)。
    @discardableResult
    public func steer(_ message: InboxMessage) -> Bool {
        lock.withLock {
            guard isOpen else { return false }
            steerSlot.append(message)
            return true
        }
    }

    /// 排队:放进排队格;收件口已关返回 false(没收下)。
    @discardableResult
    public func followUp(_ message: InboxMessage) -> Bool {
        lock.withLock {
            guard isOpen else { return false }
            followUpSlot.append(message)
            return true
        }
    }

    /// 插队格里还有没读的话(循环判断一轮是否结束用)。
    public var hasSteer: Bool {
        lock.withLock { !steerSlot.isEmpty }
    }

    /// 两格里还没读的全部输入(先插队后排队,各自先来后到)。
    public var pending: [InboxMessage] {
        lock.withLock { steerSlot + followUpSlot }
    }

    /// 步边界:把插队格攒下的几句一次全收(按先后),格子清空。
    public func takeSteer() -> [InboxMessage] {
        lock.withLock {
            defer { steerSlot.removeAll() }
            return steerSlot
        }
    }

    /// 一轮结束后取下一轮的输入:排队格有就取一条(一条开一轮;插队格里的话留给那一轮的第一个步边界);
    /// 排队格空而插队格有(一轮刚结束时才到的插话)就整批取走;两格都空则关上收件口、返回 nil——
    /// 判空与关上在同一把锁里,之后来的输入一定被拒,由调用方开新的运行,不会落进没人读的格子。
    public func takeNextTurn() -> [InboxMessage]? {
        lock.withLock {
            if !followUpSlot.isEmpty { return [followUpSlot.removeFirst()] }
            if !steerSlot.isEmpty {
                defer { steerSlot.removeAll() }
                return steerSlot
            }
            isOpen = false
            return nil
        }
    }

    /// 到步数上限(ADR-0024 4.4 第 8 条):两格不清,插队格里没读的话挪到排队格末尾,之后各开一轮。
    public func moveSteerToFollowUp() {
        lock.withLock {
            followUpSlot += steerSlot
            steerSlot.removeAll()
        }
    }

    /// 关上收件口,不再收新输入;格里已有的不动(被取消时先关,收尾时再 `stop` 清掉)。
    public func close() {
        lock.withLock { isOpen = false }
    }

    /// 手动停止(ADR-0024 4.4 第 6 条):关上并清空两格,交回作废的输入(先插队后排队)。
    public func stop() -> [InboxMessage] {
        lock.withLock {
            isOpen = false
            defer {
                steerSlot.removeAll()
                followUpSlot.removeAll()
            }
            return steerSlot + followUpSlot
        }
    }
}

/// 步边界上的压缩检查口(ADR-0024 4.4 第 2 条、4.8 第 3 条):循环本身不懂压缩,
/// 同 `Sensing`、`ToolExecuting` 一样由外部注入。返回要追加进账的条目(压缩只追加,不删不改);
/// 不需要压缩时返回空。本步只留口,实现随压缩那一步接上。
public protocol Compacting: Sendable {
    func compact(_ conversation: Conversation) async -> [ConversationItem]
}

/// 不压缩(默认):检查口什么都不追加。
public struct NoCompaction: Compacting {
    public init() {}
    public func compact(_ conversation: Conversation) async -> [ConversationItem] { [] }
}
