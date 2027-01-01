import Foundation
import Testing
@testable import Session
@testable import Vela

/// 连着的工具调用合组(ADR-0021 第 9 条,照 ZCode):不分类别,文字、任务卡、提示行断组;没闭合时组头写最近一步,闭合后写统计
@MainActor
@Suite("对话里的工具组", .timeLimit(.minutes(5)))
struct ChatToolGroupsTests {
    private func message(_ id: Int, _ kind: ChatFeed.Kind) -> ChatFeed.Message { .init(id: id, kind: kind, mark: nil) }

    private func tool(_ id: Int, _ name: String = MainAgentTools.searchToolName, _ summary: String = "查一查",
                      _ status: ChatFeed.ToolStatus = .ok("")) -> ChatFeed.Message {
        message(id, .tool(callID: "c\(id)", name: name, summary: summary, status: status))
    }

    private let mcp = "mcp__pulse__create_note"

    @Test("连着的工具不分类别并成一组,认不出类别的(MCP)也进组;只有一行不成组,中间的文字断组")
    func consecutiveToolsFormGroups() {
        let lookUp = tool(1), note = tool(2, MainAgentTools.memoryToolName), other = tool(3, mcp), text = message(4, .assistant("想一下"))
        #expect(ChatToolGroups.items(in: [lookUp, note, other]) == [
            .group(messages: [lookUp, note, other], categories: [.lookUp, .note, .other], closed: true),
        ])
        #expect(ChatToolGroups.items(in: [lookUp]) == [.row(lookUp)])
        #expect(ChatToolGroups.items(in: [lookUp, other, text, tool(5)]) == [
            .group(messages: [lookUp, other], categories: [.lookUp, .other], closed: true), .row(text), .row(tool(5)),
        ])
    }

    @Test("闭没闭合看后面还有没有别的内容:在跑的轮里末尾那组没闭合,前面被文字断开的那组已经闭合;跑完都闭合")
    func onlyTheTrailingGroupIsOpen() throws {
        let messages = [message(1, .user("问", .text)), tool(2), tool(3, mcp), message(4, .assistant("再看看")), tool(5), tool(6)]
        func closedFlags(isRunning: Bool, _ messages: [ChatFeed.Message]) -> [Bool] {
            ChatTurns.blocks(messages: messages, isRunning: isRunning).flatMap { block -> [Bool] in
                guard case .turn(let turn) = block else { return [] }
                return turn.items.enumerated().flatMap { index, item -> [Bool] in
                    guard case .history(let segment) = item else { return [] }
                    return ChatToolGroups.items(in: segment, openEnd: turn.isOpenEnd(at: index)).compactMap {
                        if case .group(_, _, let closed) = $0 { closed } else { nil }
                    }
                }
            }
        }
        #expect(closedFlags(isRunning: true, messages) == [true, false])
        // 后面来了提示行、任务卡、插进来的话:都算有别的内容了
        #expect(closedFlags(isRunning: true, messages + [message(7, .notice("已压缩"))]) == [true, true])
        #expect(closedFlags(isRunning: true, messages + [message(7, .task(taskID: "t"))]) == [true, true])
        #expect(closedFlags(isRunning: true, messages + [message(7, .user("插一句", .text))]) == [true, true])
        #expect(closedFlags(isRunning: false, messages) == [true, true])
        // 插进来的话还在排队、末尾那一步还在跑:那一组没完,组头照旧写当前这一步;这一步走完才换成统计
        let live = [message(1, .user("问", .text)), tool(2), tool(3, mcp, "周报", .running)]
        let pending = ChatFeed.Message(id: 8, kind: .user("插一句", .text), mark: .pending)
        #expect(closedFlags(isRunning: true, live + [pending]) == [false])
        #expect(closedFlags(isRunning: true, [live[0], live[1], tool(3, mcp, "周报"), pending]) == [true])
        // 已经不在跑的轮(中断后读回来的)里剩着「在跑」的行:照旧算闭合
        #expect(closedFlags(isRunning: false, live) == [true])
    }

    @Test("没闭合的组头写最近一步:在跑的那一步优先,没有在跑的就是末尾那一步;闭合后写统计。手机的组头仍是「动作 说明」的旧写法")
    func headerFollowsLatestStep() {
        let first = tool(1, MainAgentTools.searchToolName, "上周的会"), second = tool(2, mcp, "周报")
        let categories = [ChatToolCategory.lookUp, .other]
        #expect(ChatToolGroups.header(of: [first, second], categories: categories, closed: false) == "调用工具 周报")
        let live = tool(1, MainAgentTools.searchToolName, "上周的会", .running)
        #expect(ChatToolGroups.header(of: [live, second], categories: categories, closed: false) == "翻记录 上周的会")
        #expect(ChatToolGroups.latest(in: [live, second]) == live && ChatToolGroups.latest(in: [first, second]) == second)
        #expect(ChatToolGroups.header(of: [first, second], categories: categories, closed: true) == "已查阅 1 项,已调用工具 1 次")
        #expect(ChatToolGroups.header(of: [first, tool(2, "load_skill", "")], categories: categories, closed: false) == "读技能")
    }

    @Test("归类:跑命令与操作电脑算「执行」,只看不动算「查阅」,派活、记下照旧,认不出的算「调用工具」")
    func categories() {
        for tool in ["run_script", "wait_script", "stop_script", "run_shortcut", "open_app", "quit_app", "click", "type_text", "press_key", "scroll"] {
            #expect(ChatToolCategory.of(toolName: tool) == .run, "\(tool)")
        }
        for tool in ["look", "read_image", "list_apps", "find_control", "search_history", "load_skill"] {
            #expect(ChatToolCategory.of(toolName: tool) == .lookUp, "\(tool)")
        }
        #expect(ChatToolCategory.of(toolName: "dispatch_task") == .task && ChatToolCategory.of(toolName: "stop_task") == .task)
        #expect(ChatToolCategory.of(toolName: "save_note") == .note && ChatToolCategory.of(toolName: mcp) == .other)
    }

    @Test("统计:没跑就被拦下的不算进「已执行」,另写几条未执行;执行失败的跑过,算;还在跑的不写「已」")
    func statsLeaveOutBlockedSteps() {
        func step(_ tool: String, _ note: String = "", _ state: ChatFeed.TaskEntry.Step.State = .ok) -> ActivityText {
            ActivityText(step: .init(tool: tool, note: note, callID: "c", detail: "x", state: state))
        }
        let runs = (1...9).map { _ in step("run_script", "退出码 0") }
        let failed = step("run_script", "退出码 1:没有权限", .failed), blocked = step("run_script", "未执行:命令太长", .failed)
        #expect(ActivityStats(runs + [failed, blocked], running: false).text == "已执行 10 命令,1 条未执行")
        #expect(ActivityStats(runs + [step("run_script", "", .running)], running: true).text == "执行 10 命令")
        #expect(ActivityStats([step("look"), step("find_control"), step("click"), step("look")], running: false).text == "已查阅 3 项,已执行 1 命令")
        #expect(ActivityStats([blocked, blocked], running: false).text == "2 条未执行")
        #expect(ActivityStats([step("look"), step("click")], running: false).symbol == "terminal")
    }

    @Test("统计的措辞与图标:图标取组里排在前面的那一类(任务 > 记下 > 执行 > 查阅 > 其他)")
    func summaryText() {
        #expect(ChatToolCategory.summary(of: [.lookUp, .lookUp, .lookUp]) == "已查阅 3 项")
        #expect(ChatToolCategory.summary(of: [.note, .task, .note, .other]) == "已操作任务 1 次,已记下 2 条,已调用工具 1 次")
        #expect(ChatToolCategory.symbol(for: [.lookUp, .note]) == "square.and.pencil")
        #expect(ChatToolCategory.symbol(for: [.other, .lookUp, .task]) == "checklist")
        #expect(ChatToolCategory.symbol(for: [.other, .lookUp]) == "magnifyingglass")
        #expect(ChatToolCategory.leadingCategory(for: [.other]) == .other)
    }
}
