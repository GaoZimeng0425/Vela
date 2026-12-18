import Foundation

// 轮与步的边界投影:对应 DSH core/agent/src/projection.ts 的 turnBoundaryProjectionDefinition
// (projection.ts:1-56)。只在主机内、不出视图:`lastTurn` 给重启续轮号(下一轮 = lastTurn + 1,
// loop-index.ts:567),`openTurnStartSeq` 非空表示有一轮开着,`lastStepBoundary` 是最后一次步的
// 开或关。键名、stateVersion、状态字段逐字照 DSH——投影缓存的行按这个键存。

/// 一步的边界标记:那条 `step/start` 或 `step/end` 的序号(DSH `TurnBoundaryProjection.lastStepBoundary`)。
public struct StepBoundaryMark: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Equatable, Codable {
        case start
        case end
    }

    public var kind: Kind
    public var seq: Int

    public init(kind: Kind, seq: Int) {
        self.kind = kind
        self.seq = seq
    }
}

/// 轮界投影的状态(DSH `TurnBoundaryProjection`,core/agent/src/types.ts)。
public struct TurnBoundaryState: Sendable, Equatable, Codable {
    /// 开着的那一轮的 `turn/start` 序号;没有开着的轮是 nil。
    public var openTurnStartSeq: Int?
    /// 最后一条 `step/start` 的序号;一步没开过是 nil。
    public var lastStepStartSeq: Int?
    /// 最后一次步的边界:开或关,带那条事件的序号。
    public var lastStepBoundary: StepBoundaryMark?
    /// 最后一轮的轮号;空日志是 0。
    public var lastTurn: Int

    public init(openTurnStartSeq: Int? = nil,
                lastStepStartSeq: Int? = nil,
                lastStepBoundary: StepBoundaryMark? = nil,
                lastTurn: Int = 0) {
        self.openTurnStartSeq = openTurnStartSeq
        self.lastStepStartSeq = lastStepStartSeq
        self.lastStepBoundary = lastStepBoundary
        self.lastTurn = lastTurn
    }
}

public struct TurnBoundaryProjection: SessionProjectionDefinition {
    public static let key = "turnBoundary"
    public static let stateVersion = 2
    public typealias State = TurnBoundaryState

    public init() {}

    public static func initialState(header: SessionHeader, inheritedEventCount: SessionLogOffset) -> TurnBoundaryState {
        TurnBoundaryState()
    }

    /// 折算照 projection.ts:35-54:`turn/start` 记开着的轮与轮号,`turn/end` 清开着的轮,
    /// `step/start` 与 `step/end` 各记一次步的边界;别的事件原样返回传入的状态(零工作)。
    public func apply(_ state: TurnBoundaryState, event: SessionEvent) throws -> TurnBoundaryState {
        switch event.data {
        case .turnStart(let data):
            var next = state
            next.openTurnStartSeq = event.seq.value
            next.lastTurn = data.turn
            return next
        case .turnEnd:
            var next = state
            next.openTurnStartSeq = nil
            return next
        case .stepStart:
            var next = state
            next.lastStepStartSeq = event.seq.value
            next.lastStepBoundary = StepBoundaryMark(kind: .start, seq: event.seq.value)
            return next
        case .stepEnd:
            var next = state
            next.lastStepBoundary = StepBoundaryMark(kind: .end, seq: event.seq.value)
            return next
        default:
            return state
        }
    }
}
