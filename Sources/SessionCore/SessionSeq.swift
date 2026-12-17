import Foundation

// 序号与偏移量:对应 DSH core/session/src/types.ts:32-60。
// DSH 用品牌数字(number brand)只加编译期标记,运行时校验放在 SessionSeq()/SessionLogOffset()
// 两个构造函数里:只接纳非负安全整数,拒绝负数与负零。Swift 的 Int 在 64 位平台上就是
// 安全整数,所以这里保留同样的非负校验,构造失败抛错;序列化成一个普通数字,线上形状不变。

/// 会话事件在日志里的序号:一条已存在事件的位置(DSH `SessionSeq`)。
/// 日志第 n 条事件的 seq 是 n;`seq` 等于日志长度是全系统依赖的连续性契约。
public struct SessionSeq: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    /// 底层整数。算术会得到普通 Int,要当序号用必须经构造函数重新接纳(DSH 同规矩)。
    public let value: Int

    /// 非负才接纳;负数与负零一律抛错。
    public init(_ value: Int) throws {
        guard value >= 0 else {
            throw SessionError.invalidEnvelope("SessionSeq must be a non-negative integer, got \(value)")
        }
        self.value = value
    }

    /// 模块内的免校验构造:只用于值域由构造保证的地方(日志长度、切片边界)。
    init(unvalidated value: Int) {
        self.value = value
    }

    public static func < (lhs: SessionSeq, rhs: SessionSeq) -> Bool { lhs.value < rhs.value }

    public var description: String { "\(value)" }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(Int.self)
        guard raw >= 0 else {
            throw DecodingError.dataCorruptedError(in: try decoder.singleValueContainer(),
                                                   debugDescription: "SessionSeq must be a non-negative integer, got \(raw)")
        }
        self.value = raw
    }

    /// 编成裸数字(DSH 的线上形状:seq、headerSeq、sourceEventSeqs 都是 number)。
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

/// 日志的缺口、前缀长度或读取偏移,可以等于事件总数(DSH `SessionLogOffset`)。
/// 比如 `inheritedEventCount`(分叉继承的前缀长度)用这个类型:它不是某条事件的序号。
public struct SessionLogOffset: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    public let value: Int

    /// 非负才接纳;负数与负零一律抛错。
    public init(_ value: Int) throws {
        guard value >= 0 else {
            throw SessionError.invalidEnvelope("SessionLogOffset must be a non-negative integer, got \(value)")
        }
        self.value = value
    }

    /// 模块内的免校验构造:只用于值域由构造保证的地方(日志长度、切片边界)。
    init(unvalidated value: Int) {
        self.value = value
    }

    public static func < (lhs: SessionLogOffset, rhs: SessionLogOffset) -> Bool { lhs.value < rhs.value }

    public var description: String { "\(value)" }

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(Int.self)
        guard raw >= 0 else {
            throw DecodingError.dataCorruptedError(in: try decoder.singleValueContainer(),
                                                   debugDescription: "SessionLogOffset must be a non-negative integer, got \(raw)")
        }
        self.value = raw
    }

    /// 编成裸数字,与 SessionSeq 同一形状。
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

/// 会话的身份。DSH 是品牌字符串(`SessionId`),只加编译期标记不改形状;Swift 里收成类型别名,
/// 落盘与比较都是普通字符串。Vela 的会话 id 沿用 `yyyyMMdd-HHmmss-6 位十六进制`(ADR-0033 5.4)。
public typealias SessionId = String

/// 一条消息的稳定身份(DSH `MessageId`,品牌字符串)。跨每一种表示保持不变。
public typealias MessageId = String

/// 一次工具调用的身份(DSH `ToolCallId`,品牌字符串)。`tool/call` 与 `tool/result` 靠它配对。
public typealias ToolCallId = String
