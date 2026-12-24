import AgentCore
import Foundation
import Testing
@testable import Session
@testable import Vela

/// 卡上写的家谱那几句(ADR-0044)
@MainActor
@Suite("卡上的家谱", .timeLimit(.minutes(1)))
struct TaskKinshipTests {
    private typealias Entry = ChatFeed.TaskEntry

    private func entry(_ id: String, _ instruction: String, _ stage: Entry.Stage = .running, by: String? = nil,
                       at: TimeInterval = 0, waiting: Bool = false) -> Entry {
        let steps = waiting ? [Entry.Step(tool: ToolActivity.waitStep, note: "在等 2 件", detail: "2 件")] : []
        return Entry(taskID: id, kind: "desktop", instruction: instruction, stage: stage, steps: steps, dispatchedAt: at, dispatchedBy: by)
    }

    private func kinship(_ id: String, _ entries: [Entry], longChainAt: Int? = nil) -> TaskKinship {
        TaskKinship(id, in: TaskLineage(Dictionary(uniqueKeysWithValues: entries.map { ($0.taskID, $0) })), longChainAt: longChainAt)
    }

    private var family: [Entry] {
        [entry("p", "整理季度报告。下周要用", waiting: true), entry("c1", "查三家竞品的定价", by: "p", at: 1),
         entry("c2", "整理销售表", by: "p", at: 2), entry("c3", "画图", .completed, by: "p", at: 3)]
    }

    @Test("下级写由谁派出;在等的数没结束的直接下级,最多写两个名字;停止说明带件数")
    func waitingParent() {
        #expect(kinship("c1", family).dispatcherLine == "由「整理季度报告」派出")
        let parent = kinship("p", family)
        #expect(parent.waitingLine == "在等 2 件:查三家竞品的定价、整理销售表")
        #expect(parent.stopHint == "停止这件任务和它派出的 2 件" && parent.leftover == nil)
        #expect(parent.sectionTitle == "它派出的 3 件" && parent.listed.map(\.stage) == [.running, .running, .completed])
        #expect(parent.spoken == ["在等 2 件"])
        let back = [family[0]] + family.dropFirst().map { entry($0.taskID, $0.instruction, .completed, by: "p") }
        #expect(kinship("p", back).waitingLine == "等的都回来了,接着做")
    }

    @Test("自己结束了、整棵里还有没做完的:中间那件做完了也数得到孙辈")
    func leftover() {
        let tree = [entry("p", "整理", .completed), entry("m", "中间", .completed, by: "p", at: 1), entry("g", "孙", by: "m", at: 2),
                    entry("h", "又一件", by: "p", at: 3), entry("i", "第三件", by: "p", at: 4)]
        let top = kinship("p", tree)
        #expect(top.leftover?.line == "它派出的还有 3 件没做完:孙、又一件…")
        #expect(top.stopLeftoverTitle == "停掉这 3 件" && top.waitingLine == nil)
        #expect(kinship("m", tree).leftover?.count == "它派出的还有 1 件没做完")
        #expect(kinship("g", tree).leftover == nil && kinship("g", tree).stopHint == "停止这件任务")
    }

    @Test("名字:第一句、去掉换行与控制字符、限长")
    func names() {
        #expect(TaskKinship.name(entry("a", "查定价\t和\u{1B}版本\u{202E}号。第二句\n第三行")) == "查定价 和 版本号")
        let long = TaskKinship.name(entry("a", String(repeating: "长", count: 300)))
        #expect(long.count == TaskKinship.nameLimit && long.hasSuffix("…"))
        #expect(TaskKinship.name(entry("a", "\u{07}")) == "desktop")
    }

    @Test("名字:看不见的字符去掉,叠很多附加符号的限住,超长说明只看前 500 字")
    func hostileNames() {
        #expect(TaskKinship.name(entry("a", "查\u{200B}定\u{E0041}价\u{E000}\u{3164}")) == "查定价")
        #expect(TaskKinship.name(entry("a", "e\u{301}tude")) == "e\u{301}tude")
        let stacked = TaskKinship.name(entry("a", "a" + String(repeating: "\u{301}", count: 400) + "b"))
        #expect(stacked.unicodeScalars.count <= 6 && stacked.hasSuffix("b"))
        let huge = entry("a", String(repeating: "长", count: 100_000))
        #expect(TaskKinship.fullName(huge).count == 500 && TaskKinship.name(huge).count == TaskKinship.nameLimit)
        let clock = ContinuousClock()
        let spent = clock.measure { for _ in 0..<100 { _ = TaskKinship.name(huge) } }
        print("十万字说明取 100 次名字:\(spent)")
        #expect(spent < .seconds(1))
    }

    @Test("名字:表情合字与波斯文的连接符留着,连着的限个数;只剩看不见的写类型")
    func joiners() {
        #expect(TaskKinship.name(entry("a", "给👨\u{200D}👩\u{200D}👧订票")) == "给👨\u{200D}👩\u{200D}👧订票")
        #expect(TaskKinship.name(entry("a", "می\u{200C}روم")) == "می\u{200C}روم")
        let stacked = TaskKinship.name(entry("a", "a" + String(repeating: "\u{200D}\u{200C}", count: 200) + "b"))
        #expect(stacked.unicodeScalars.count == 6 && stacked.hasSuffix("b"))
        #expect(TaskKinship.name(entry("a", "\u{200D}\u{200D}")) == "desktop")
    }

    @Test("展开那一节最多 8 件;接连派出满提醒线的最上面那件写件数,做完了的不写")
    func manyChildren() {
        let many = [entry("p", "整理", .completed)] + (1...23).map { entry("c\($0)", "第 \($0) 件", by: "p", at: Double($0)) }
        let top = kinship("p", many)
        #expect(top.listed.count == 8 && top.moreLine == "还有 15 件" && top.listed.first?.id == "c1")
        #expect(top.longChainLine == "已派出 23 件")
        #expect(kinship("c1", many, longChainAt: 1).longChainLine == nil)
        let done = many.map { entry($0.taskID, $0.instruction, .completed, by: $0.dispatchedBy) }
        #expect(kinship("p", done).longChainLine == nil && kinship("p", done).leftover == nil)
    }
}
