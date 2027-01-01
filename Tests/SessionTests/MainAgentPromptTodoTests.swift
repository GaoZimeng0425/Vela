import Testing
@testable import Session

/// 待办进系统提示词与工具名单(ADR-0052;ADR-0065 加看板的列):开头那句工具清单、分流规则、只读规划档也照给的名单
@Suite("MainAgentPromptTodo", .timeLimit(.minutes(5)))
struct MainAgentPromptTodoTests {
    private static let todoTools = [MainAgentToolName.todoAdd, MainAgentToolName.todoList,
                                    MainAgentToolName.todoUpdate, MainAgentToolName.todoRemove, MainAgentToolName.todoColumns]

    @Test("开头那句工具清单带上待办的五个")
    func promptListsTools() {
        for name in Self.todoTools {
            #expect(MainAgentPrompt.text.contains(name))
        }
    }

    @Test("分流规则写进提示词:要办的事用待办,偏好才记笔记,分不清问一句;列怎么改也写了一句")
    func routingRule() {
        #expect(MainAgentPrompt.text.contains("要办的事用待办"))
        #expect(MainAgentPrompt.text.contains("带不带时间都算"))
        #expect(MainAgentPrompt.text.contains("分不清是要办的事还是偏好,问一句"))
        #expect(MainAgentPrompt.text.contains(TodoPanelDraft.addColumn)) // 面板「添加一列…」填进输入框的引子,提示词里写着名字在冒号后面
    }

    @Test("五个名字在只读规划档也照给的那份名单里")
    func namesInAll() {
        for name in Self.todoTools {
            #expect(MainAgentToolName.all.contains(name))
        }
    }
}
