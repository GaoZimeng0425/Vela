import CoreGraphics
import Foundation
import Testing
import AgentCore
import ScreenContext
@testable import ComputerUse
@testable import Tools

/// 票 C(旧账批)Tools 侧:帧龄标注 / 显示器越界拒收 / 坐标属主定向。
/// 串行 + class:ScreenGeometry 是进程级注入,测试完在 deinit 里还原。
@Suite("帧契约与属主", .serialized)
final class FrameContractToolTests {
    // MARK: - C2 帧龄标注

    @Test("look 帧龄:新鲜不打扰;超 5s 明说坐标仅参考")
    func lookAgeNote() {
        #expect(LookTool.ageNote(0) == "")
        #expect(LookTool.ageNote(4.9) == "")
        let note = LookTool.ageNote(8)
        #expect(note.contains("8 秒前"))
        #expect(note.contains("仅供参照"))
    }

    // MARK: - 假件

    final class RecordingPoster: EventSynthesizing, @unchecked Sendable {
        private let lock = NSLock()
        var targetedOK = true
        private(set) var targetedPIDs: [pid_t] = []
        var canPostEvents: Bool { true }
        var secureInputActive: Bool { false }
        func pressKeyChord(_ key: String) async -> Bool { true }
        func click(x: Double, y: Double, button: String, clickCount: Int) async -> Bool { true }
        func moveMouse(x: Double, y: Double) async -> Bool { true }
        func scroll(dyLines: Double) async -> Bool { true }
        func targetedClick(pid: pid_t, x: Double, y: Double, button: String, clickCount: Int) async -> Bool {
            lock.withLock { targetedPIDs.append(pid) }
            return targetedOK
        }
    }

    private func coordinateCall(x: Double, y: Double) -> ToolCall {
        ToolCall(name: "click", args: ["x": String(x), "y": String(y)])
    }

    deinit {
        ScreenGeometry.setDisplayUnion(ScreenGeometry.liveUnion)
    }

    // MARK: - C3 显示器越界拒收

    @Test("click/scroll 越出显示器并集 → rejected 且零投递;界内照常定向")
    func outOfBoundsRejected() async {
        ScreenGeometry.setDisplayUnion { CGRect(x: 0, y: 0, width: 1000, height: 800) }
        let poster = RecordingPoster()
        let tool = ClickTool(poster: poster, elements: EmptyElementTable(),
                             frontmostPID: { 4242 }, pointOwnerPID: { _ in nil })

        let far = await tool.execute(coordinateCall(x: 2000, y: 100))
        #expect(far.effect == .rejected)
        #expect(far.detail.contains("范围之外"))
        let nearMiss = await tool.execute(coordinateCall(x: 999.5, y: 800.5))
        #expect(nearMiss.effect == .rejected)
        #expect(poster.targetedPIDs.isEmpty)  // 越界的连定向档都不进

        let scrollTool = ScrollTool(poster: poster, elements: EmptyElementTable())
        let scrollFar = await scrollTool.execute(ToolCall(name: "scroll", args: ["dy": "-3", "x": "3000", "y": "100"]))
        #expect(scrollFar.effect == .rejected)
        #expect(scrollFar.detail.contains("范围之外"))

        // 小矩形注入到此为止:缩小与其他并行套件的竞态窗口(评审 P2-4)
        ScreenGeometry.setDisplayUnion { .infinite }
        let inside = await tool.execute(coordinateCall(x: 500, y: 400))
        #expect(inside.effect == .delivered)
        #expect(poster.targetedPIDs == [4242])
    }

    @Test("读不到显示器信息 → fail-open 不拦(返回 infinite)")
    func geometryFailOpen() async {
        ScreenGeometry.setDisplayUnion { .infinite }
        let poster = RecordingPoster()
        let tool = ClickTool(poster: poster, elements: EmptyElementTable(),
                             frontmostPID: { 4242 }, pointOwnerPID: { _ in nil })
        let result = await tool.execute(coordinateCall(x: 99_999, y: 99_999))
        #expect(result.effect == .delivered)  // 拦不住不等于全拦死
    }

    // MARK: - C4 属主优先定向

    @Test("定向目标优先取坐标属主(截图里可能是非前台窗口);属主解析不出回退前台")
    func ownerFirstTargeting() async {
        ScreenGeometry.setDisplayUnion { .infinite }
        let poster = RecordingPoster()
        let tool = ClickTool(
            poster: poster, elements: EmptyElementTable(),
            frontmostPID: { 4242 },
            pointOwnerPID: { point in point.x > 100 ? 555 : nil })

        _ = await tool.execute(coordinateCall(x: 500, y: 100))
        #expect(poster.targetedPIDs == [555])      // 属主在前

        _ = await tool.execute(coordinateCall(x: 50, y: 100))
        #expect(poster.targetedPIDs == [555, 4242])  // 解析不出 → 前台回退
    }
}
