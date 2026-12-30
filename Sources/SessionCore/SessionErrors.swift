import Foundation

// 校验失败的错误分类:对应 DSH core/session/src/{index,surface,validation}.ts 里
// 各种 throw new Error(...) 与 fork-error.ts 的 SessionForkError。
// DSH 用同一个 Error 构造函数按消息文本分类;这里按文本的分类收成 enum 的 case,
// 消息文本与 DSH 逐字对齐,便于以后对照。错误都在事件入日志之前抛出,日志不变。

/// 追加、构造(种子)与读取校验失败时抛的错。每条规矩一个 case;`description` 是给人看的完整消息。
public enum SessionError: Error, Sendable, CustomStringConvertible {
    /// 载荷不能无损转 JSON(DSH:`carries non-JSON-serializable data`)。
    /// 强类型载荷里只剩两处可能:非有限的 Double、JSONValue 里带非有限数或负零。
    case notSerializableData(String)
    /// 事件载荷违反 payload 级规矩(DSH surface.ts 的 validateSessionEventData 与
    /// validation.ts 的 assertMessageEventShape)。
    case invalidPayload(String)
    /// 类型目录之外又没标 `ignorable` 的事件,拒绝重建(DSH docs/subsystems/session.zh.md:273-283)。
    case unknownEventType(String)
    /// 信封字段非法(seq、time、ignorable 等)。
    case invalidEnvelope(String)
    /// seq 不连续(DSH session-store/surface.ts:194-196)。
    case notContiguous(expected: Int, found: Int)
    /// surface 合同违例(标记形状、资格、替换定位、sourceEventSeqs、system 头保护等)。
    case surfaceContract(String)
    /// 一个追加还在发布期又被重入(DSH session-store/index.ts:469-471)。
    case reentrantAppend(sessionId: String)
    /// 存储门禁:store 持有的日志在创建播报完成前/移除后不接受写入(DSH session-store/index.ts:461-473)。
    case storeGate(String)
    /// 消息投影的定义被移除或替换后,缓存的消息不能再读(DSH session-store/surface.ts:432-445)。
    case projectionMissing(String)

    public var description: String {
        switch self {
        case .notSerializableData(let m): return m
        case .invalidPayload(let m): return m
        case .unknownEventType(let m): return m
        case .invalidEnvelope(let m): return m
        case .notContiguous(let expected, let found):
            return "session event seq \(found) is not contiguous; expected \(expected)"
        case .surfaceContract(let m): return m
        case .reentrantAppend(let id):
            return "session \"\(id)\" append cannot reenter while another append is being published"
        case .storeGate(let m): return m
        case .projectionMissing(let m): return m
        }
    }
}

/// 分叉被拒的typed错误:对应 DSH core/session/src/fork-error.ts。
/// code 的四个取值与 DSH 的字符串逐字相同。
public struct SessionForkError: Error, Sendable, CustomStringConvertible {
    /// 与 DSH `SessionForkErrorCode` 逐字相同的四个取值。
    public enum Code: String, Sendable {
        case sessionNotFound = "SESSION_NOT_FOUND"
        case sessionNotLive = "SESSION_NOT_LIVE"
        case sessionAlreadyExists = "SESSION_ALREADY_EXISTS"
        case invalidBoundary = "INVALID_BOUNDARY"
    }

    public let code: Code
    public let message: String

    public init(_ message: String, code: Code) {
        self.code = code
        self.message = message
    }

    public var description: String { message }
}
