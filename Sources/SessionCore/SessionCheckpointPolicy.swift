import Foundation

// 检查点策略:对应 DSH session-checkpoint-policy/src/index.ts。三个语义检查点,每个都是一次
// 经 store 的 flush(session/flush 会排空活跃缓冲再落盘,persistence.zh.md:60-66);flush 排不
// 出去就地抛错,调用方不得往下走(fail-closed,index.ts:57-59)。
// 循环本身(轮次、步的推进)是切换阶段的事,这里只提供三个入口:
// - 模型请求发给适配器之前(index.ts:64-68):已记录的完整请求前缀先持久,检查点被拒就不派发;
// - 顶层工具执行之前(index.ts:70-75):嵌套的工具派发复用外层已落盘的调用,不重复检查点;
// - 下一次请求边界(index.ts:77-82):把上一步提交的那批落盘。第一步那一次是故意的空操作
//   (彼时还没有请求头之类要落的东西),只管输入那部分。

/// 三个 durability 检查点的入口,全部接在同一个 store 的 flush 上。
public struct SessionCheckpointPolicy: Sendable {
    private let store: SessionStore

    public init(store: SessionStore) {
        self.store = store
    }

    /// 模型请求发给适配器之前排空。检查点失败就抛错:下游适配器绝不能被调用。
    public func beforeModelRequest(_ session: SessionLog) async throws {
        try await store.flush(session)
    }

    /// 顶层工具执行之前排空。检查点失败就抛错:工具本体绝不能被调用。
    public func beforeTopLevelToolExecution(_ session: SessionLog) async throws {
        try await store.flush(session)
    }

    /// 下一次请求边界:把上一步提交的全部事件落盘。检查点失败就抛错,本步不得开始。
    public func atNextRequestBoundary(_ session: SessionLog) async throws {
        try await store.flush(session)
    }
}
