import CoreGraphics
import Foundation
import Testing
import AgentCore
import ScreenContext
@testable import ComputerUse
@testable import CommonTools

/// 按序返回预设读数的计数器(竞争检测测试用)。
final class SeqCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var readings: [Int64]
    private var index = 0
    init(_ readings: [Int64]) { self.readings = readings }
    func reset(_ new: [Int64]) { lock.withLock { readings = new; index = 0 } }
    func callAsFunction() -> Int64 {
        lock.withLock {
            let value = readings[min(index, readings.count - 1)]
            index += 1
            return value
        }
    }
}

/// 票 A-3 输入安全批:定向投递阶梯、Secure Input 守卫、物理输入竞争警示。
/// 计数器/显示器并集经工具参数注入,不碰进程级状态(并行安全)。
@Suite("输入安全", .timeLimit(.minutes(1)))
struct InputSafetyTests {
    // MARK: - 假件

    final class RecordingPoster: EventSynthesizing, @unchecked Sendable {
        private let lock = NSLock()
        var canPost = true
        var secureActive = false
        var targetedOK = true
        private(set) var globalClicks: [(x: Double, y: Double, count: Int)] = []
        private(set) var targetedPIDs: [pid_t] = []
        private(set) var targetedPoints: [(x: Double, y: Double, button: String, count: Int)] = []

        var canPostEvents: Bool { canPost }
        var secureInputActive: Bool { secureActive }

        func pressKeyChord(_ key: String) async -> Bool { true }
        func click(x: Double, y: Double, button: String, clickCount: Int) async -> Bool {
            lock.withLock { globalClicks.append((x, y, clickCount)) }
            return true
        }
        func moveMouse(x: Double, y: Double) async -> Bool { true }
        func scroll(dyLines: Double) async -> Bool { true }
        func targetedClick(pid: pid_t, x: Double, y: Double, button: String, clickCount: Int) async -> Bool {
            lock.withLock {
                targetedPIDs.append(pid)
                targetedPoints.append((x, y, button, clickCount))
            }
            return targetedOK
        }
    }

    private func clickTool(poster: RecordingPoster, frontmost: pid_t?,
                           physical: @escaping @Sendable () -> Int64 = { 0 },
                           screens: @escaping @Sendable () -> CGRect = { .infinite }) -> ClickTool {
        // 属主解析注入 nil:测试里别真查屏幕窗口(结果随桌面状态漂移),走前台回退路径;
        // physical 默认静音竞争检测,screens 默认 fail-open 不拦坐标
        ClickTool(poster: poster, elements: EmptyElementTable(), frontmostPID: { frontmost },
                  pointOwnerPID: { _ in nil }, screens: screens, physical: physical)
    }

    private static let coordArgs: [String: String] = ["x": "100", "y": "200"]

    // MARK: - 定向投递阶梯

    @Test("坐标默认走定向投递:不动鼠标,带 move_cursor 升级指引,效果=delivered")
    func coordinateDefaultsToTargeted() async {
        let poster = RecordingPoster()
        let result = await clickTool(poster: poster, frontmost: 4242).execute(
            ToolCall(name: "click", args: Self.coordArgs))

        #expect(poster.targetedPIDs == [4242])
        #expect(poster.targetedPoints.count == 1)
        #expect(poster.targetedPoints.first?.x == 100 && poster.targetedPoints.first?.y == 200)
        #expect(poster.targetedPoints.first?.button == "left" && poster.targetedPoints.first?.count == 1)
        #expect(poster.globalClicks.isEmpty)
        #expect(result.effect == .delivered)
        #expect(result.detail.contains("定向投递未动鼠标"))
        #expect(result.detail.contains("move_cursor"))
    }

    @Test("move_cursor=true 显式走物理点击(旧行为);无前台 pid / 定向构造失败也回落物理")
    func physicalPaths() async {
        // 显式 move_cursor
        let poster = RecordingPoster()
        _ = await clickTool(poster: poster, frontmost: 4242).execute(
            ToolCall(name: "click", args: Self.coordArgs.merging(["move_cursor": "true"]) { a, _ in a }))
        #expect(poster.targetedPIDs.isEmpty)
        #expect(poster.globalClicks.count == 1)

        // 无前台 pid → 回落物理
        let noFront = RecordingPoster()
        _ = await clickTool(poster: noFront, frontmost: nil).execute(
            ToolCall(name: "click", args: Self.coordArgs))
        #expect(noFront.targetedPIDs.isEmpty)
        #expect(noFront.globalClicks.count == 1)

        // 定向投递失败(构造/预检)→ 回落物理(未投递,安全)
        let targetedFails = RecordingPoster()
        targetedFails.targetedOK = false
        let result = await clickTool(poster: targetedFails, frontmost: 4242).execute(
            ToolCall(name: "click", args: Self.coordArgs))
        #expect(targetedFails.targetedPIDs == [4242])
        #expect(targetedFails.globalClicks.count == 1)
        #expect(result.effect == .delivered)
    }

    // MARK: - Secure Input 守卫

    @Test("Secure Input 开启:press_key 与键盘打字诚实拒绝,不发事件")
    func secureInputGuards() async {
        let poster = RecordingPoster()
        poster.secureActive = true

        let key = await PressKeyTool(poster: poster).execute(
            ToolCall(name: "press_key", args: ["key": "enter"]))
        #expect(key.effect == .rejected)
        #expect(key.detail.contains("安全输入"))

        let typing = await RealKeyboardTyping(poster: poster).type("你好")
        #expect(typing.effect == .rejected)
        #expect(typing.detail.contains("安全输入"))
    }

    // MARK: - 物理输入竞争警示

    @Test("动作期间真人鼠标输入(计数增量 > 自报事件数)→ detail 追加警示;无异动不打扰")
    func physicalInputWarning() async {
        // 按序返回 [before, after]:after - before - 3(自报:move+down+up)= 7 次真人输入 → 警示
        let seq = SeqCounter([0, 10])
        let poster = RecordingPoster()
        let warned = await clickTool(poster: poster, frontmost: nil, physical: { seq() }).execute(  // 走物理路径
            ToolCall(name: "click", args: Self.coordArgs))
        #expect(warned.detail.contains("检测到你的鼠标活动"))

        // 静音:计数无增量 → 无警示
        seq.reset([7, 7])
        let quiet = await clickTool(poster: poster, frontmost: nil, physical: { seq() }).execute(
            ToolCall(name: "click", args: Self.coordArgs))
        #expect(!quiet.detail.contains("检测到你的鼠标活动"))
    }
}
