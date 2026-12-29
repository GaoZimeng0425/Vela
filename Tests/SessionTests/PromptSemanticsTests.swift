import Testing
@testable import Session

/// 票 B7:提示词必须与实现同真。ref 编号是跨快照稳定、绝不复用(AXSnapshot.RefAllocator),
/// 提示词曾谎称「编号每轮重排」——诱导模型每轮重找元素、不敢跨轮复用 ref,
/// 白白丢掉稳定编号这个比 cua snapshot_id 还强的设计优势。
@Suite("提示词语义与实现一致", .timeLimit(.minutes(1)))
struct PromptSemanticsTests {
    @Test("ref 稳定语义:不再宣称每轮重排,教模型跨轮复用、元素消失会报错")
    @MainActor
    func refStabilityTruth() {
        #expect(!WorkerPrompts.desktop.contains("编号每轮重排"))
        #expect(WorkerPrompts.desktop.contains("编号跨轮稳定"))
        #expect(WorkerPrompts.desktop.contains("报错"))
    }

    @Test("票 D1:提示词教模型「截断先搜后看图」(find_control 先于 look)")
    @MainActor
    func findControlGuidance() {
        #expect(WorkerPrompts.desktop.contains("find_control"))
        #expect(WorkerPrompts.desktop.contains("先用 find_control"))
    }

    @Test("应用级的指向(ADR-0050 选择器):两段提示词都教模型先 open_app 切过去再找")
    @MainActor
    func appLevelPointingGuidance() {
        #expect(MainAgentPrompt.text.contains("先 open_app 切到它再找元素"))
        #expect(WorkerPrompts.desktop.contains("先 open_app 切到它再找"))
    }
}
