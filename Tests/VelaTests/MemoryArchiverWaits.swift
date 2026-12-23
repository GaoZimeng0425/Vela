import Testing
import TestWaits
@testable import Vela

extension MemoryArchiver {
    /// 等归档队列把调这里之前排进去的写都做完:在那条串行队列上排一个空的,等它轮到。
    /// 队列卡住时到上限记一条失败(落在调用处)、接着往下走。
    /// 不用 `queue.sync {}`:它同步阻塞,不响应取消,队列一卡合并门禁就挂住(ADR-0034 第 9 节)
    func waitUntilDrained(within limit: Duration = TestWaits.standardLimit, sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await TestWaits.bounded(within: limit, sourceLocation: sourceLocation) { [queue] in
            await withCheckedContinuation { turn in queue.async { turn.resume() } }
        }
    }
}
