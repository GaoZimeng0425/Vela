import Testing
@testable import Session

@Suite("干活 Agent 的提示词跟着工具目录走")
struct WorkerPromptTests {
    @Test("没有看图工具时不提它们;有就原样")
    func visionLines() {
        #expect(WorkerPrompts.fitting(WorkerPrompts.desktop, toolNames: ["click", "look", "read_image"]) == WorkerPrompts.desktop)
        let blind = WorkerPrompts.fitting(WorkerPrompts.desktop, toolNames: ["click"])
        #expect(!blind.contains("look") && !blind.contains("read_image"))
        #expect(blind.contains("先用 find_control 按文字搜。") && blind.contains("查应用 list_apps"))
    }
}
