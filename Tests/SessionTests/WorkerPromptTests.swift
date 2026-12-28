import Testing
@testable import Session

@Suite("干活 Agent 的提示词跟着工具目录走")
struct WorkerPromptTests {
    @Test("没有看图工具时不提它们;有就原样")
    func visionLines() {
        let everything = ["click", "look", "read_image", "web_search", "web_fetch"]
        #expect(WorkerPrompts.fitting(WorkerPrompts.desktop, toolNames: everything) == WorkerPrompts.desktop)
        let blind = WorkerPrompts.fitting(WorkerPrompts.desktop, toolNames: ["click"])
        #expect(!blind.contains("look") && !blind.contains("read_image"))
        #expect(blind.contains("先用 find_control 按文字搜。") && blind.contains("查应用 list_apps"))
    }

    @Test("联网的两条各跟着自己的工具走")
    func webLines() {
        let searching = WorkerPrompts.fitting(WorkerPrompts.desktop, toolNames: ["web_search"])
        #expect(searching.contains("web_search") && !searching.contains("web_fetch"))
        let offline = WorkerPrompts.fitting(WorkerPrompts.desktop, toolNames: ["click"])
        #expect(!offline.contains("web_search") && !offline.contains("web_fetch"))
    }
}
